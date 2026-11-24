#!/usr/bin/env bash
# 로컬 프로필: make stop 이나 Docker Desktop 재시작 뒤 클러스터를 다시 쓸 수 있는 상태로 되돌린다. 멱등.
#   1. 클러스터·엣지 기동
#   2. 노드 이름 해석·에이전트 서버 캐시 복구 (cluster-hosts.sh)
#   3. 노드 Ready 대기, 상태를 잃은 Pod(Unknown) 정리
#   4. OpenBao unseal (Runbook R5, unseal 키는 상태 디렉토리 0600 파일)
#   5. ESO 스토어·ExternalSecret 재동기화 (봉인 중 실패로 쌓인 backoff 해소)
#   6. 전체 Pod Ready 와 Argo CD 앱 Synced·Healthy 확인
# 클러스터를 새로 만들지는 않는다 (없으면 make up).
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_profile local   # k3d·Docker 전용. nhncloud 클러스터는 Terraform 이 만든다

MGMT_CTX="$(ctx_of mgmt)"
readonly MGMT_CTX
readonly UNSEAL_FILE="$TELOS_STATE_DIR/openbao/init.json"
readonly WAIT_NODES_SEC=300
readonly WAIT_PODS_SEC=900
readonly UNKNOWN_GRACE_SEC=120

# ---------------------------------------------------------------- 1. 기동
for cluster in "${TELOS_CLUSTERS[@]}"; do
  cluster_exists "$cluster" || die "클러스터 $cluster 가 없습니다 (make up)"
done
# k3d cluster start 는 서버 준비 신호를 기다리다 돌아오지 않을 때가 있다 (2026-11-18 alpha 에서 24분 대기, lessons-log).
# 시간 제한을 두고, 넘기면 컨테이너가 떠 있는지만 보고 넘어간다. 실제 준비는 아래 노드 Ready 확인이 판정한다
readonly K3D_START_TIMEOUT=180s
for cluster in "${TELOS_CLUSTERS[@]}"; do
  log "클러스터 $cluster 기동"
  if ! k3d cluster start "$cluster" --timeout "$K3D_START_TIMEOUT" >/dev/null 2>&1; then
    # 서버·에이전트만 센다 (k3d 도구 컨테이너는 일을 마치면 멈출 수 있다)
    running=0; total=0
    for role in server agent; do
      running=$((running + $(docker ps -q --filter "label=k3d.cluster=$cluster" --filter "label=k3d.role=$role" | wc -l)))
      total=$((total + $(docker ps -aq --filter "label=k3d.cluster=$cluster" --filter "label=k3d.role=$role" | wc -l)))
    done
    [[ "$running" == "$total" && "$running" != 0 ]] || die "클러스터 $cluster 컨테이너 기동 실패 ($running/$total)"
    log "k3d 대기 시간 초과 ($K3D_START_TIMEOUT), 컨테이너 $running/$total 실행 중이라 계속한다"
  fi
done

# 엣지는 노드 컨테이너가 모두 IP 를 받은 뒤 (다시) 켠다. 클러스터 안 어드미션(Kyverno 가 Harbor 를 읽는다)과 ESO 가 엣지를 거친다.
# 노드 IP 는 재시작 순서에 따라 바뀐다. 엣지가 먼저 뜨면 이름을 못 찾아 재시작을 반복했다 (2026-11-20, lessons-log).
# Docker Desktop 재시작 때는 restart 정책으로 엣지가 먼저 떠 있을 수 있어 재시작으로 맞춘다. 이후 IP 변경은 nginx resolve 가 따라간다
if docker inspect "$TELOS_EDGE_CONTAINER" >/dev/null 2>&1; then
  log "엣지 프록시 (재)시작: $TELOS_EDGE_CONTAINER"
  docker restart "$TELOS_EDGE_CONTAINER" >/dev/null
else
  "$ROOT_DIR/scripts/local-edge.sh"
fi

# ---------------------------------------------------------------- 2. 이름 해석·에이전트
"$ROOT_DIR/scripts/cluster-hosts.sh"

# ---------------------------------------------------------------- 3. 노드
not_ready_nodes() {
  local cluster
  for cluster in "${TELOS_CLUSTERS[@]}"; do
    kctl "$(ctx_of "$cluster")" get nodes --no-headers 2>/dev/null | awk -v c="$cluster" '$2 != "Ready" {print c "/" $1}' || true
  done
}
log "노드 Ready 대기 (최대 ${WAIT_NODES_SEC}초)"
deadline=$((SECONDS + WAIT_NODES_SEC))
while [[ -n "$(not_ready_nodes)" ]]; do
  (( SECONDS < deadline )) || die "Ready 가 아닌 노드: $(not_ready_nodes | tr '\n' ' ') (에이전트 로그: docker logs <노드>)"
  sleep 5
done

# 노드가 돌아온 뒤에도 Unknown 으로 남는 Pod 는 컨트롤러가 새로 만들도록 지운다 (StatefulSet 은 같은 이름으로 다시 만든다)
sleep "$UNKNOWN_GRACE_SEC"
for cluster in "${TELOS_CLUSTERS[@]}"; do
  ctx="$(ctx_of "$cluster")"
  while read -r ns pod; do
    [[ -n "$pod" ]] || continue
    log "상태를 잃은 Pod 정리: $cluster $ns/$pod"
    kctl "$ctx" -n "$ns" delete pod "$pod" --wait=false >/dev/null || true
  done < <(kctl "$ctx" get pods -A --no-headers 2>/dev/null | awk '$4 == "Unknown" {print $1, $2}' || true)
done

# ---------------------------------------------------------------- 4. OpenBao unseal
openbao_unseal() {
  [[ -f "$UNSEAL_FILE" ]] || die "unseal 키 파일이 없습니다: $UNSEAL_FILE"
  local ns=telos-openbao pf_log pf port="" sealed i
  log "OpenBao Pod 실행 대기"
  kctl "$MGMT_CTX" -n "$ns" wait pod/openbao-0 --for=jsonpath='{.status.phase}'=Running --timeout=300s >/dev/null \
    || die "openbao-0 가 Running 이 아닙니다"
  pf_log="$(mktemp "$TELOS_STATE_DIR/pf.XXXXXX")"
  kctl "$MGMT_CTX" -n "$ns" port-forward svc/openbao :8200 > "$pf_log" 2>&1 &
  pf=$!
  for i in $(seq 1 30); do
    port="$(sed -nE 's/^Forwarding from 127\.0\.0\.1:([0-9]+) .*/\1/p' "$pf_log" | head -1)"
    [[ -n "$port" ]] && break
    sleep 1
  done
  [[ -n "$port" ]] || { kill "$pf" 2>/dev/null || true; rm -f "$pf_log"; die "OpenBao port-forward 실패"; }
  local api="http://127.0.0.1:$port/v1"
  sealed="$(curl -s "$api/sys/seal-status" | jq -r '.sealed' || true)"
  if [[ "$sealed" == "true" ]]; then
    log "OpenBao unseal"
    # 키는 파일에서 jq 로 읽어 표준 입력으로만 넘긴다 (프로세스 인자·화면에 남기지 않는다)
    local n
    n="$(jq -r '.keys_base64 | length' "$UNSEAL_FILE")"
    for ((i = 0; i < n; i++)); do
      jq -c --argjson i "$i" '{key: .keys_base64[$i]}' "$UNSEAL_FILE" \
        | curl -s -o /dev/null -X PUT -H 'Content-Type: application/json' --data-binary @- "$api/sys/unseal"
      sealed="$(curl -s "$api/sys/seal-status" | jq -r '.sealed' || true)"
      [[ "$sealed" == "false" ]] && break
    done
  fi
  kill "$pf" 2>/dev/null || true
  rm -f "$pf_log"
  [[ "$sealed" == "false" ]] || die "OpenBao 가 봉인 상태입니다 (seal-status sealed=$sealed)"
  log "OpenBao 봉인 해제됨"
}
openbao_unseal

# ---------------------------------------------------------------- 5. ESO 재동기화
ts="$(date +%s)"
for cluster in "${TELOS_CLUSTERS[@]}"; do
  ctx="$(ctx_of "$cluster")"
  kctl "$ctx" annotate clustersecretstore --all "telos.io/force-sync=$ts" --overwrite >/dev/null 2>&1 || true
  kctl "$ctx" annotate externalsecret -A --all "force-sync=$ts" --overwrite >/dev/null 2>&1 || true
done
log "ESO 스토어·ExternalSecret 재동기화 요청"

# 기동 중 어드미션(Kyverno 미준비, Harbor 미도달)에 거부된 ReplicaSet 은 재시도 간격이 길어진다.
# 원하는 수가 있는데 Pod 가 하나도 없는 ReplicaSet 을 지워 Deployment 가 바로 다시 만들게 한다 (같은 템플릿)
sleep 30
for cluster in "${TELOS_CLUSTERS[@]}"; do
  ctx="$(ctx_of "$cluster")"
  while read -r ns rs; do
    [[ -n "$rs" ]] || continue
    log "Pod 생성이 멈춘 ReplicaSet 재생성: $cluster $ns/$rs"
    kctl "$ctx" -n "$ns" delete replicaset "$rs" --wait=false >/dev/null || true
  done < <(kctl "$ctx" get replicaset -A --no-headers 2>/dev/null | awk '$3 > 0 && $4 == 0 {print $1, $2}' || true)
done

# ---------------------------------------------------------------- 6. 확인
# Jenkins 차트 init 은 같은 Pod 안에서 다시 돌면 공유 플러그인 볼륨의 덮어쓰기 확인(yes n | cp -i)에 걸려 종료 코드 1로 끝난다.
# kubelet 은 실패한 init 만 재시도하므로 앞의 clear-shared-plugins 가 다시 돌지 않는다 (lessons-log 2026-11-18, 2026-11-20).
# init 이 한 번이라도 실패한 Jenkins Pod 는 지워 새 emptyDir 로 처음부터 돌게 한다. 같은 Pod(UID)는 한 번만 지운다
JENKINS_RECOVERED_UIDS=" "
recover_jenkins_init() {
  local uid name
  while read -r uid name; do
    [[ -n "$name" ]] || continue
    [[ "$JENKINS_RECOVERED_UIDS" == *" $uid "* ]] && continue
    log "Jenkins init 실패 Pod 재생성: telos-jenkins/$name (init 재시도는 cp -i 덮어쓰기 거절로 실패한다)"
    kctl "$MGMT_CTX" -n telos-jenkins delete pod "$name" --wait=false >/dev/null || true
    JENKINS_RECOVERED_UIDS+="$uid "
  done < <(kctl "$MGMT_CTX" -n telos-jenkins get pods -l app.kubernetes.io/component=jenkins-controller -o json 2>/dev/null \
    | jq -r '.items[]
        | select(any(.status.initContainerStatuses[]?; .name == "init"
            and ((.restartCount // 0) > 0 or .state.terminated.reason == "Error" or .lastState.terminated.reason == "Error")))
        | "\(.metadata.uid) \(.metadata.name)"' || true)
}
unhealthy_pods() {
  local cluster
  for cluster in "${TELOS_CLUSTERS[@]}"; do
    kctl "$(ctx_of "$cluster")" get pods -A --no-headers 2>/dev/null | awk -v c="$cluster" '
      { split($3, r, "/") }
      $4 == "Completed" || $4 == "Succeeded" { next }
      $4 != "Running" || r[1] != r[2] { print c " " $1 "/" $2 " " $3 " " $4 }' || true
  done
}
unhealthy_apps() {
  kctl "$MGMT_CTX" -n telos-argocd get applications --no-headers 2>/dev/null \
    | awk '$2 != "Synced" || $3 != "Healthy" {print $1 " " $2 " " $3}' || true
}
log "Pod Ready 와 Argo CD 앱 상태 대기 (최대 ${WAIT_PODS_SEC}초, Jenkins 는 플러그인을 다시 받아 10분 이상 걸릴 수 있다)"
deadline=$((SECONDS + WAIT_PODS_SEC))
recover_jenkins_init
while [[ -n "$(unhealthy_pods)$(unhealthy_apps)" ]]; do
  recover_jenkins_init
  if (( SECONDS >= deadline )); then
    log "시간 안에 정상이 되지 않았습니다"
    unhealthy_pods | sed 's/^/  Pod  /'
    unhealthy_apps | sed 's/^/  App  /'
    die "위 항목을 확인하세요 (Pod 생성 거부는 kubectl get events, ReplicaSet backoff 는 해당 ReplicaSet 삭제)"
  fi
  sleep 15
done
log "기동 완료: 모든 Pod Ready, Argo CD 앱 Synced·Healthy"
