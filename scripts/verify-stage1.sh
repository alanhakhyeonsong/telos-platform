#!/usr/bin/env bash
# 1단계 완료 기준 검증 (design.md §7.1, docs/profiles/local-k3d.md "1단계 검증", docs/profiles/nhncloud.md).
#   - 두 클러스터의 API·자격 증명 분리
#   - CLUSTER_ID 가 인벤토리와 같다
#   - 실행 중인 클러스터가 정의와 같다 (local: k3s 고정 버전, 그 밖: 노드 버전 하나. 두 클러스터 주소 대역 분리)
#   - 시험 Pod 가 의도한 노드에만 배치된다 (mgmt)
#   - NetworkPolicy 가 실제로 집행된다 (두 클러스터)
#   - 기본 StorageClass 로 PVC 를 쓰고 읽는다 (두 클러스터)
#
# 각 클러스터에 telos-verify 네임스페이스를 만들고 끝나면 지운다. 그 밖의 리소스는 바꾸지 않는다.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[[ "$TELOS_PROFILE" != "local" ]] || require_cmd k3d "brew install k3d"
require_cmd yq  "brew install yq"
require_cmd curl ""
guard_kubeconfig

readonly NS="telos-verify"
readonly TEST_IMAGE="busybox:1.37@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec"
readonly POD_TIMEOUT_SEC=180       # 첫 실행은 이미지 pull 시간이 들어간다
readonly UNSCHEDULABLE_WAIT_SEC=30
readonly HTTP_PORT=8080

passed=0
failed=0
pass() { log "PASS $*"; passed=$((passed + 1)); }
fail() { log "FAIL $*"; failed=$((failed + 1)); }

for cluster in "${TELOS_CLUSTERS[@]}"; do
  cluster_exists "$cluster" || die "클러스터 $cluster 가 없거나 API 가 응답하지 않습니다. local 은 make up, 그 밖의 프로필은 make tf-apply 를 먼저 실행하세요."
done

workdir="$(mktemp -d "$TELOS_STATE_DIR/verify.XXXXXX")"   # 클라이언트 키를 잠시 둔다 (0700)
cleanup() {
  rm -rf "$workdir"
  for cluster in "${TELOS_CLUSTERS[@]}"; do
    kctl "$(ctx_of "$cluster")" delete namespace "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
}
trap cleanup EXIT

# ---------------------------------------------------------------- 공통 함수

# Pod 하나를 만든다. extra 는 spec 아래 2칸 들여쓴 YAML (nodeSelector 등), script 는 한 줄 셸 명령.
apply_pod() {
  local ctx="$1" name="$2" label="$3" extra="$4" script="$5"
  kctl "$ctx" -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${name}
  labels:
    telos.io/verify: "${label}"
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 0
  automountServiceAccountToken: false
${extra}
  containers:
    - name: main
      image: ${TEST_IMAGE}
      command: ["sh", "-c"]
      args:
        - |
          ${script}
EOF
}

# Pod 가 Succeeded / Failed 가 될 때까지 기다려 phase 를 출력한다. 시간 초과면 Timeout(<phase>).
pod_final_phase() {
  local ctx="$1" name="$2" deadline phase
  deadline=$((SECONDS + POD_TIMEOUT_SEC))
  while (( SECONDS < deadline )); do
    phase="$(kctl "$ctx" -n "$NS" get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    case "$phase" in
      Succeeded|Failed) echo "$phase"; return 0 ;;
    esac
    sleep 2
  done
  echo "Timeout(${phase:-none})"
}

# 조회 실패는 빈 값으로 돌려 각 시험이 FAIL 로 판정하게 한다 (set -e 로 요약 없이 끝나지 않게)
pod_field() { kctl "$1" -n "$NS" get pod "$2" -o jsonpath="$3" 2>/dev/null || true; }

reset_namespace() {
  local ctx="$1"
  kctl "$ctx" delete namespace "$NS" --ignore-not-found --wait=true --timeout=120s >/dev/null
  kctl "$ctx" create namespace "$NS" >/dev/null
}

# ---------------------------------------------------------------- 1. 자격 증명 분리

# 컨텍스트의 API 주소, CA, 관리자 클라이언트 인증서를 파일로 꺼낸다.
export_credentials() {
  local cluster="$1" ctx dir="$workdir/$1"
  ctx="$(ctx_of "$cluster")"
  mkdir -p "$dir"
  local view=(kubectl --kubeconfig "$KUBECONFIG" config view --raw --minify --context "$ctx")
  "${view[@]}" -o jsonpath='{.clusters[0].cluster.server}' > "$dir/server"
  "${view[@]}" -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > "$dir/ca.crt"
  "${view[@]}" -o jsonpath='{.users[0].user.client-certificate-data}' | base64 -d > "$dir/client.crt"
  (umask 077; "${view[@]}" -o jsonpath='{.users[0].user.client-key-data}' | base64 -d > "$dir/client.key")
}

# cred 클러스터의 클라이언트 인증서로 api 클러스터의 /api 를 부른다. HTTP 상태 코드를 출력한다.
http_status_with() {
  local cred="$workdir/$1" api="$workdir/$2"
  curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
    --cacert "$api/ca.crt" --cert "$cred/client.crt" --key "$cred/client.key" \
    "$(cat "$api/server")/api" || true      # 실패해도 -w 가 000 을 출력한다
}

verify_credentials() {
  log "== 1. API·자격 증명 분리"
  local cluster other code
  for cluster in "${TELOS_CLUSTERS[@]}"; do export_credentials "$cluster"; done

  local m="$workdir/$TELOS_MGMT_ID" a="$workdir/$TELOS_TARGET_ID"
  if [[ "$(cat "$m/server")" != "$(cat "$a/server")" ]] && ! cmp -s "$m/ca.crt" "$a/ca.crt"; then
    pass "API 주소와 CA 가 서로 다르다"
  else
    fail "$TELOS_MGMT_ID / $TELOS_TARGET_ID 의 API 주소 또는 CA 가 같다"
  fi

  for cluster in "${TELOS_CLUSTERS[@]}"; do
    for other in "${TELOS_CLUSTERS[@]}"; do
      code="$(http_status_with "$cluster" "$other")"
      if [[ "$cluster" == "$other" ]]; then
        if [[ "$code" == "200" ]]; then
          pass "$cluster 자격 → $other API: 200"
        else
          fail "$cluster 자격 → $other API: $code (기대 200)"
        fi
      else
        if [[ "$code" == "401" ]]; then
          pass "$cluster 자격 → $other API: 401 거부"
        else
          fail "$cluster 자격 → $other API: $code (기대 401)"
        fi
      fi
    done
  done
}

# ---------------------------------------------------------------- 2. CLUSTER_ID

verify_cluster_id() {
  log "== 2. CLUSTER_ID"
  local cluster expected actual
  for cluster in "${TELOS_CLUSTERS[@]}"; do
    expected="$(inventory_field "$cluster" id)"
    actual="$(kctl "$(ctx_of "$cluster")" -n kube-system get configmap "$TELOS_IDENTITY_CM" \
      -o jsonpath='{.data.cluster-id}' --ignore-not-found)"
    if [[ -n "$expected" && "$actual" == "$expected" ]]; then
      pass "$(ctx_of "$cluster") CLUSTER_ID=$actual (인벤토리와 같음)"
    else
      fail "$(ctx_of "$cluster") CLUSTER_ID='${actual}' 인벤토리='${expected}'"
    fi
  done
}

# ---------------------------------------------------------------- 2-1. 정의 파일과 실행 중 클러스터 일치

# 클러스터의 Pod 대역과 Service 대역(kube-dns) 앞 두 옥텟.
# Pod 대역은 노드 podCIDR(k3s flannel)이고, 비어 있으면 Calico IPPool(NKS) 을 본다
pod_prefix() {
  local cidrs
  cidrs="$(kctl "$1" get nodes -o jsonpath='{.items[*].spec.podCIDR}' 2>/dev/null || true)"
  [[ -n "${cidrs// /}" ]] || cidrs="$(kctl "$1" get ippools.crd.projectcalico.org -o jsonpath='{.items[*].spec.cidr}' 2>/dev/null || true)"
  echo "$cidrs" | tr ' ' '\n' | grep -v '^$' | cut -d. -f1-2 | sort -u || true
}
svc_prefix() { kctl "$1" -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}' 2>/dev/null | cut -d. -f1-2 || true; }

verify_definition_applied() {
  log "== 2-1. 정의 파일과 실행 중 클러스터 일치"
  local cluster ctx pinned versions
  for cluster in "${TELOS_CLUSTERS[@]}"; do
    ctx="$(ctx_of "$cluster")"
    versions="$(kctl "$ctx" get nodes -o jsonpath='{.items[*].status.nodeInfo.kubeletVersion}' | tr ' ' '\n' | sort -u | tr '\n' ' ')"
    if [[ "$TELOS_PROFILE" != "local" ]]; then
      # 관리형 클러스터는 버전을 Terraform(kube_tag)이 정하고 업그레이드는 콘솔·API 가 한다. 노드가 한 버전인지 본다
      if [[ -n "$versions" && "$versions" != *" "*" "* ]]; then
        pass "$ctx 모든 노드 ${versions% } (한 버전)"
      else
        fail "$ctx 노드 버전이 섞임 또는 조회 실패: '${versions}'"
      fi
      continue
    fi
    pinned="$(pinned_k3s_version "$cluster" || true)"
    if [[ -n "$pinned" && "$versions" == "$pinned " ]]; then
      pass "$ctx 모든 노드 $pinned (정의 파일 고정값)"
    else
      fail "$ctx 노드 버전 '${versions}' 고정값 '${pinned}'. 정의를 바꿨다면 make down 후 다시 만든다"
    fi
  done

  local mp ap ms as
  mp="$(pod_prefix "$TELOS_CTX_MGMT")"; ap="$(pod_prefix "$TELOS_CTX_ALPHA")"
  ms="$(svc_prefix "$TELOS_CTX_MGMT")"; as="$(svc_prefix "$TELOS_CTX_ALPHA")"
  if [[ -n "$mp" && -n "$ap" && -n "$ms" && -n "$as" ]] \
     && [[ -z "$(printf '%s\n' "$mp" "$ms" | sort -u | comm -12 - <(printf '%s\n' "$ap" "$as" | sort -u))" ]]; then
    pass "주소 대역 분리: $TELOS_MGMT_ID Pod ${mp}.x Service ${ms}.x / $TELOS_TARGET_ID Pod ${ap}.x Service ${as}.x"
  elif [[ -n "$mp" && -n "$ap" && -n "$ms" && -n "$as" \
          && "$(yq -r '.addressOverlap // ""' "$TELOS_INVENTORY")" == "cluster-internal-only" ]]; then
    # 프로필이 선언한 예외: 클러스터 안 대역만 겹치고 클러스터 사이 경로는 노드·API 주소다 (design.md §6.1). 판정에서 빼고 남긴다
    warn "주소 대역 겹침 (프로필 예외 addressOverlap=cluster-internal-only): $TELOS_MGMT_ID Pod ${mp}.x Service ${ms}.x / $TELOS_TARGET_ID Pod ${ap}.x Service ${as}.x"
  else
    fail "주소 대역 겹침 또는 조회 실패: $TELOS_MGMT_ID Pod '${mp}' Service '${ms}' / $TELOS_TARGET_ID Pod '${ap}' Service '${as}'"
  fi
}

# ---------------------------------------------------------------- 3. 노드 배치 (Management)

# 노드의 workload 라벨. 노드 이름은 프로필마다 다르다 (k3d-mgmt-agent-0, telos-mgmt-kr1-ci-build-node-0)
node_workload() { kctl "$1" get node "$2" -o jsonpath='{.metadata.labels.workload}' 2>/dev/null || true; }

verify_placement() {
  log "== 3. 노드 역할과 배치 ($TELOS_CTX_MGMT)"
  local ctx="$TELOS_CTX_MGMT" phase node reason
  local toleration='  tolerations:
    - key: dedicated
      operator: Equal
      value: ci-build
      effect: NoSchedule'

  apply_pod "$ctx" place-platform place "  nodeSelector:
    workload: platform" "true"
  apply_pod "$ctx" place-ci place "  nodeSelector:
    workload: ci-build
${toleration}" "true"
  apply_pod "$ctx" place-ci-no-toleration place "  nodeSelector:
    workload: ci-build" "true"

  phase="$(pod_final_phase "$ctx" place-platform)"
  node="$(pod_field "$ctx" place-platform '{.spec.nodeName}')"
  if [[ "$phase" == "Succeeded" && -n "$node" && "$(node_workload "$ctx" "$node")" == "platform" ]]; then
    pass "workload=platform Pod → $node"
  else
    fail "workload=platform Pod: phase=$phase node=${node:-없음} (기대 workload=platform 노드)"
  fi

  phase="$(pod_final_phase "$ctx" place-ci)"
  node="$(pod_field "$ctx" place-ci '{.spec.nodeName}')"
  if [[ "$phase" == "Succeeded" && -n "$node" && "$(node_workload "$ctx" "$node")" == "ci-build" ]]; then
    pass "workload=ci-build + 톨러레이션 Pod → $node"
  else
    fail "workload=ci-build Pod: phase=$phase node=${node:-없음} (기대 workload=ci-build 노드)"
  fi

  local message
  kctl "$ctx" -n "$NS" wait pod/place-ci-no-toleration --timeout="${UNSCHEDULABLE_WAIT_SEC}s" \
    --for=jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}'=Unschedulable >/dev/null 2>&1 || true
  message="$(pod_field "$ctx" place-ci-no-toleration '{.status.conditions[?(@.type=="PodScheduled")].message}')"
  # 메시지에 테인트 키는 나오지 않는다. workload=ci-build 노드에는 모두 dedicated 테인트가 있으므로 이 사유면 테인트 때문이다
  if [[ "$message" == *"untolerated taint"* ]]; then
    pass "톨러레이션 없는 ci-build Pod 는 스케줄 불가 (untolerated taint 사유)"
  else
    node="$(pod_field "$ctx" place-ci-no-toleration '{.spec.nodeName}')"
    reason="$(pod_field "$ctx" place-ci-no-toleration '{.status.conditions[?(@.type=="PodScheduled")].reason}')"
    fail "톨러레이션 없는 ci-build Pod: node=${node:-없음} reason=${reason:-없음} (기대 Unschedulable)"
  fi
}

# ---------------------------------------------------------------- 4. NetworkPolicy

verify_network_policy() {
  local ctx="$1" ip phase url
  log "== 4. NetworkPolicy 집행 ($ctx)"

  apply_pod "$ctx" np-server np-server "" \
    "echo telos > /tmp/index.html && exec httpd -f -p ${HTTP_PORT} -h /tmp"
  if ! kctl "$ctx" -n "$NS" wait pod/np-server --for=condition=Ready --timeout="${POD_TIMEOUT_SEC}s" >/dev/null 2>&1; then
    fail "$ctx np-server 가 Ready 가 되지 않음"
    return
  fi
  ip="$(pod_field "$ctx" np-server '{.status.podIP}')"
  url="http://${ip}:${HTTP_PORT}/"

  # 정책 적용 전: 접속되어야 한다
  apply_pod "$ctx" np-baseline np-baseline "" "wget -q -T 3 -O - ${url}"
  phase="$(pod_final_phase "$ctx" np-baseline)"
  if [[ "$phase" != "Succeeded" ]]; then
    fail "$ctx 정책 적용 전 접속 실패 (phase=$phase). 시험 전제가 성립하지 않음"
    return
  fi
  pass "$ctx 정책 적용 전 접속됨"

  # np-allowed 라벨만 들어오게 한다
  kctl "$ctx" -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: np-server-allow-only-allowed
spec:
  podSelector:
    matchLabels:
      telos.io/verify: np-server
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              telos.io/verify: np-allowed
      ports:
        - protocol: TCP
          port: ${HTTP_PORT}
EOF

  # 정책 반영에 몇 초 걸릴 수 있어 재시도한다. 일시적 실패 한 번으로 PASS 되지 않게 "연속 3회 실패"를 차단으로 본다.
  # k3s 정책 컨트롤러는 REJECT 라 차단도 Connection refused 로 보인다 (Calico 는 DROP 이라 시간 초과). 그래서 오류 문구로는 서버 다운과
  # 구분할 수 없고, 아래 np-allowed 를 차단 판정 뒤에 순서대로 실행해 서버가 살아 있었음을 증명한다.
  apply_pod "$ctx" np-denied np-denied "" \
    "n=0; for i in \$(seq 1 20); do if wget -q -T 2 -O - ${url} >/dev/null 2>&1; then n=0; else n=\$((n+1)); [ \$n -ge 3 ] && exit 0; fi; sleep 1; done; exit 1"
  phase="$(pod_final_phase "$ctx" np-denied)"
  if [[ "$phase" == "Succeeded" ]]; then
    pass "$ctx 허용 라벨 없는 Pod 차단됨"
  else
    fail "$ctx 허용 라벨 없는 Pod 가 계속 접속됨 (phase=$phase). 정책 미집행"
  fi
  # 차단 판정이 끝난 뒤 실행해, 같은 시점에 서버가 살아 있었음을 증명한다
  apply_pod "$ctx" np-allowed np-allowed "" \
    "for i in \$(seq 1 20); do wget -q -T 2 -O - ${url} >/dev/null 2>&1 && exit 0; sleep 2; done; exit 1"
  phase="$(pod_final_phase "$ctx" np-allowed)"
  if [[ "$phase" == "Succeeded" ]]; then
    pass "$ctx 허용 라벨 Pod 접속됨"
  else
    fail "$ctx 허용 라벨 Pod 도 막힘 (phase=$phase)"
  fi
}

# ---------------------------------------------------------------- 5. 스토리지

verify_storage() {
  local ctx="$1" sc phase pvc_phase
  log "== 5. 스토리지 ($ctx)"
  sc="$(kctl "$ctx" get storageclass \
    -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{end}')"
  if [[ -z "$sc" ]]; then
    fail "$ctx 기본 StorageClass 없음"
    return
  fi

  kctl "$ctx" -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: verify-data
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 64Mi
EOF
  # volumeMounts 가 필요해 apply_pod 대신 직접 쓴다
  kctl "$ctx" -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: storage-rw
  labels:
    telos.io/verify: storage
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 0
  automountServiceAccountToken: false
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: verify-data
  containers:
    - name: main
      image: ${TEST_IMAGE}
      command: ["sh", "-c", "echo telos > /data/probe && grep -q telos /data/probe"]
      volumeMounts:
        - name: data
          mountPath: /data
EOF
  phase="$(pod_final_phase "$ctx" storage-rw)"
  pvc_phase="$(kctl "$ctx" -n "$NS" get pvc verify-data -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  if [[ "$phase" == "Succeeded" && "$pvc_phase" == "Bound" ]]; then
    pass "$ctx StorageClass $sc: PVC Bound, 쓰기·읽기 성공"
  else
    fail "$ctx StorageClass $sc: PVC=$pvc_phase Pod=$phase"
  fi
}

# ---------------------------------------------------------------- 실행

for cluster in "${TELOS_CLUSTERS[@]}"; do reset_namespace "$(ctx_of "$cluster")"; done

verify_credentials
verify_cluster_id
verify_definition_applied
verify_placement
for cluster in "${TELOS_CLUSTERS[@]}"; do
  verify_network_policy "$(ctx_of "$cluster")"
  verify_storage "$(ctx_of "$cluster")"
done

log "== 결과: PASS $passed, FAIL $failed"
(( failed == 0 )) || die "1단계 검증 실패 ${failed}건"
log "1단계 검증 통과"
