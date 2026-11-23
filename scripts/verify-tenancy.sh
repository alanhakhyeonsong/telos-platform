#!/usr/bin/env bash
# 멀티테넌시 실증 (design.md §3.15, ADR 0008). 지금 구축된 영역만 본다: 빌드 네임스페이스, 네트워크, 자원, 빌드 cloud.
#   1. tenants/*.yaml 마다 빌드 네임스페이스·라벨·쿼터·RBAC·Jenkins cloud 가 있다 (원본과 어긋나지 않는다)
#   2. 테넌트 빌드 네임스페이스끼리, 그리고 빌드 네임스페이스 안팎이 네트워크로 막힌다 (대조군 포함)
#   3. 쿼터를 넘는 요청은 거부되고, 자원 값이 없는 컨테이너에는 기본값이 들어간다
#   4. 테넌트 Job 은 자기 cloud 로 자기 네임스페이스에서만 Agent 를 띄우고, 다른 테넌트 cloud 는 못 쓴다
# 시험 Pod 는 telos-verify 와 각 빌드 네임스페이스의 probe-* 이름으로 만들고 끝나면 지운다.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd curl ""
require_cmd yq "brew install yq"
guard_kubeconfig

readonly CTX="$TELOS_CTX_MGMT"
readonly NS_ARGOCD="telos-argocd"
readonly NS_JENKINS="telos-jenkins"
readonly NS_VERIFY="telos-verify"
readonly TENANT_A="platform"
readonly TENANT_B="team-sample"
readonly IMAGE="busybox:1.37@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec"
readonly GITOPS_DIR="${TELOS_GITOPS_DIR:-$ROOT_DIR/../telos-gitops}"
readonly BUILD_WAIT_SEC=300

passed=0
failed=0
pass() { log "PASS $*"; passed=$((passed + 1)); }
fail() { log "FAIL $*"; failed=$((failed + 1)); }

ns_build() { echo "telos-build-$1"; }

workdir="$(mktemp -d "$TELOS_STATE_DIR/verify-tenancy.XXXXXX")"
pf_pid=""
cleanup() {
  if [[ -n "$pf_pid" ]]; then kill "$pf_pid" 2>/dev/null || true; fi
  rm -rf "$workdir"
  local t
  for t in "$TENANT_A" "$TENANT_B"; do
    kctl "$CTX" -n "$(ns_build "$t")" delete pod -l telos.io/verify=tenancy --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
  kctl "$CTX" delete namespace "$NS_VERIFY" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

# ---------------------------------------------------------------- 1. 테넌트 원본과 실제 상태
verify_tenant_resources() {
  log "== 1. tenants/*.yaml 과 실제 상태"
  local f id ns sync health labels jcasc
  for f in "$GITOPS_DIR"/tenants/*.yaml; do
    id="$(yq -r '.id' "$f")"; ns="$(ns_build "$id")"
    # cloud 는 플랫폼 테넌트면 Jenkins 차트 기본 cloud, 그 밖은 build-namespace 차트 조각 jenkins-casc-<tenant> (D4, 5-4 P7)
    if [[ "$id" == "platform" ]]; then
      jcasc="$(kctl "$CTX" -n "$NS_JENKINS" get configmap jenkins-jenkins-jcasc-config -o jsonpath='{.data}' 2>/dev/null || true)"
    else
      jcasc="$(kctl "$CTX" -n "$NS_JENKINS" get configmap "jenkins-casc-$id" -o jsonpath='{.data}' 2>/dev/null || true)"
    fi
    sync="$(kctl "$CTX" -n "$NS_ARGOCD" get application "build-$id" -o jsonpath='{.status.sync.status}' 2>/dev/null || true)"
    health="$(kctl "$CTX" -n "$NS_ARGOCD" get application "build-$id" -o jsonpath='{.status.health.status}' 2>/dev/null || true)"
    if [[ "$sync" == "Synced" && "$health" == "Healthy" ]]; then pass "[$id] Application build-$id Synced, Healthy"; else fail "[$id] Application build-$id sync=${sync:-없음} health=${health:-없음}"; fi
    labels="$(kctl "$CTX" get namespace "$ns" -o jsonpath='{.metadata.labels.telos\.io/tenant}/{.metadata.labels.telos\.io/purpose}' 2>/dev/null || true)"
    if [[ "$labels" == "$id/build" ]]; then pass "[$id] $ns 라벨 tenant=$id purpose=build"; else fail "[$id] $ns 라벨 '${labels}'"; fi
    if kctl "$CTX" -n "$ns" get resourcequota build-quota >/dev/null 2>&1 && kctl "$CTX" -n "$ns" get limitrange build-defaults >/dev/null 2>&1; then
      pass "[$id] ResourceQuota, LimitRange 있음"
    else
      fail "[$id] ResourceQuota 또는 LimitRange 없음"
    fi
    if [[ "$(kctl "$CTX" auth can-i create pods -n "$ns" --as "system:serviceaccount:${NS_JENKINS}:jenkins" 2>/dev/null || true)" == "yes" ]]; then
      pass "[$id] CI 엔진 계정이 $ns 에 Agent Pod 생성 가능"
    else
      fail "[$id] CI 엔진 계정이 $ns 에 Pod 를 만들 수 없음"
    fi
    if grep -q "name: \\\\\"build-$id\\\\\"\|name: \"build-$id\"" <<<"$jcasc" && grep -q "namespace: \\\\\"$ns\\\\\"\|namespace: \"$ns\"" <<<"$jcasc"; then
      pass "[$id] Jenkins cloud build-$id → $ns"
    else
      fail "[$id] Jenkins cloud build-$id 가 없음 (build-namespace 차트 조각 jenkins-casc-$id 확인)"
    fi
  done
  if [[ "$(kctl "$CTX" auth can-i get secrets -n "$(ns_build "$TENANT_B")" --as "system:serviceaccount:${NS_JENKINS}:jenkins" 2>/dev/null || true)" == "no" ]]; then
    pass "CI 엔진 계정은 테넌트 네임스페이스 Secret 을 못 읽음"
  else
    fail "CI 엔진 계정이 테넌트 네임스페이스 Secret 을 읽을 수 있음"
  fi
}

# ---------------------------------------------------------------- 2. 네트워크
# 시험 Pod: busybox httpd 를 띄우고 kubectl exec 로 다른 Pod 에 접속해 본다
start_probe() { # ns name
  kctl "$CTX" -n "$1" run "$2" --image="$IMAGE" --restart=Never --labels="telos.io/verify=tenancy,app=$2" \
    --overrides='{"spec":{"automountServiceAccountToken":false}}' \
    -- sh -c 'echo telos > /tmp/index.html && exec httpd -f -p 8080 -h /tmp' >/dev/null
}
probe_ip() { kctl "$CTX" -n "$1" get pod "$2" -o jsonpath='{.status.podIP}'; }
# from_ns from_pod url → OPEN / BLOCKED. BLOCKED 는 연속 3회 실패일 때만 (일시 오류와 구분)
reach() {
  local n=0 _
  for _ in 1 2 3 4 5; do
    if kctl "$CTX" -n "$1" exec "$2" -- wget -q -T 3 -O /dev/null "$3" >/dev/null 2>&1; then echo OPEN; return; fi
    n=$((n + 1)); (( n >= 3 )) && { echo BLOCKED; return; }
    sleep 1
  done
  echo BLOCKED
}
expect() { # 기대 실제 설명
  if [[ "$1" == "$2" ]]; then pass "$3: $2"; else fail "$3: $2 (기대 $1)"; fi
}

verify_network() {
  log "== 2. 네트워크 격리"
  local nsa nsb ip_b ip_v
  nsa="$(ns_build "$TENANT_A")"; nsb="$(ns_build "$TENANT_B")"
  # 앞선 검증이 --wait=false 로 지운 네임스페이스가 Terminating 이면 Pod 생성이 거부된다 (lessons-log 2026-11-20). 삭제 완료를 기다린 뒤 만든다
  kctl "$CTX" delete namespace "$NS_VERIFY" --ignore-not-found --wait=true --timeout=120s >/dev/null
  kctl "$CTX" create namespace "$NS_VERIFY" >/dev/null 2>&1 || true
  start_probe "$nsa" probe-a
  start_probe "$nsb" probe-b
  start_probe "$NS_VERIFY" probe-v
  start_probe "$NS_VERIFY" probe-v2
  local p
  for p in "$nsa/probe-a" "$nsb/probe-b" "$NS_VERIFY/probe-v" "$NS_VERIFY/probe-v2"; do
    kctl "$CTX" -n "${p%/*}" wait pod "${p#*/}" --for=condition=Ready --timeout=180s >/dev/null 2>&1 || fail "시험 Pod $p 가 Ready 가 아님"
  done
  ip_b="$(probe_ip "$nsb" probe-b)"; ip_v="$(probe_ip "$NS_VERIFY" probe-v)"

  # 대조군: 정책 없는 네임스페이스끼리는 열림, 테넌트 B 서버는 자기 안에서는 살아 있음
  expect OPEN "$(reach "$NS_VERIFY" probe-v2 "http://$ip_v:8080/")" "대조군 telos-verify → telos-verify"
  expect OPEN "$(reach "$nsb" probe-b "http://127.0.0.1:8080/")" "대조군 $TENANT_B 서버 자체 응답"

  expect BLOCKED "$(reach "$nsa" probe-a "http://$ip_b:8080/")" "테넌트 $TENANT_A → $TENANT_B"
  expect BLOCKED "$(reach "$nsb" probe-b "http://$(probe_ip "$nsa" probe-a):8080/")" "테넌트 $TENANT_B → $TENANT_A"
  expect BLOCKED "$(reach "$NS_VERIFY" probe-v "http://$ip_b:8080/")" "빌드 밖 → 테넌트 $TENANT_B (수신 차단)"
  expect BLOCKED "$(reach "$nsa" probe-a "http://$ip_v:8080/")" "테넌트 $TENANT_A → 빌드 밖 사설 대역 (송신 차단)"
}

# ---------------------------------------------------------------- 3. 자원
verify_resources() {
  log "== 3. 쿼터와 기본 자원값"
  local nsb out req
  nsb="$(ns_build "$TENANT_B")"
  out="$(kctl "$CTX" -n "$nsb" run probe-big --image="$IMAGE" --restart=Never --labels=telos.io/verify=tenancy \
    --overrides='{"spec":{"automountServiceAccountToken":false,"containers":[{"name":"probe-big","image":"'"$IMAGE"'","command":["true"],"resources":{"requests":{"memory":"50Gi"},"limits":{"memory":"50Gi"}}}]}}' 2>&1 || true)"
  if grep -q "exceeded quota" <<<"$out"; then pass "$TENANT_B 쿼터 초과 요청 거부"; else fail "$TENANT_B 쿼터 초과 요청이 거부되지 않음: $out"; fi
  req="$(kctl "$CTX" -n "$nsb" get pod probe-b -o jsonpath='{.spec.containers[0].resources.requests.memory}/{.spec.containers[0].resources.limits.memory}' 2>/dev/null || true)"
  if [[ "$req" == "256Mi/512Mi" ]]; then pass "자원 값이 없는 컨테이너에 기본값 적용 ($req)"; else fail "기본 자원값 '$req' (기대 256Mi/512Mi)"; fi
}

# ---------------------------------------------------------------- 4. 빌드 cloud
JENKINS_URL=""
start_port_forward() {
  kctl "$CTX" -n "$NS_JENKINS" port-forward svc/jenkins :8080 > "$workdir/pf.log" 2>&1 &
  pf_pid=$!
  local _ port
  for _ in $(seq 1 30); do
    port="$(sed -nE 's/^Forwarding from 127\.0\.0\.1:([0-9]+) .*/\1/p' "$workdir/pf.log" | head -1)"
    if [[ -n "$port" ]] && curl -s -o /dev/null "http://127.0.0.1:${port}/login"; then JENKINS_URL="http://127.0.0.1:${port}"; return 0; fi
    sleep 1
  done
  die "Jenkins port-forward 실패"
}
jcurl() { curl -s -K "$workdir/curl.conf" -b "$workdir/cookies" -c "$workdir/cookies" "$@"; }
prepare_api() {
  (umask 077; printf 'user = "admin:%s"\n' "$(cat "$TELOS_STATE_DIR/secrets/jenkins-admin")" > "$workdir/curl.conf")
  local crumb
  crumb="$(jcurl "$JENKINS_URL/crumbIssuer/api/json" | yq -p json -r '.crumbRequestField + ":" + .crumb')"
  [[ "$crumb" == *:* ]] || die "Jenkins crumb 조회 실패"
  echo "header = \"$crumb\"" >> "$workdir/curl.conf"
}
job_url() { echo "$JENKINS_URL/job/$TENANT_B/job/$1"; }
build_json() { jcurl "$(job_url "$1")/$2/api/json" || true; }

verify_build_clouds() {
  log "== 4. 테넌트 빌드 cloud"
  local nsa nsb n json building result seen_b=0 seen_a=0 deadline
  nsa="$(ns_build "$TENANT_A")"; nsb="$(ns_build "$TENANT_B")"
  start_port_forward
  prepare_api

  # 자기 cloud: Agent 는 자기 네임스페이스에만 뜬다
  n="$(jcurl "$(job_url telos-verify-own-cloud)/api/json" | yq -p json -r '.nextBuildNumber')"
  jcurl -X POST -o /dev/null "$(job_url telos-verify-own-cloud)/build?delay=0sec"
  deadline=$((SECONDS + BUILD_WAIT_SEC))
  while (( SECONDS < deadline )); do
    (( $(kctl "$CTX" -n "$nsb" get pods --no-headers 2>/dev/null | grep -v '^probe-' | grep -c . || true) > 0 )) && seen_b=1
    (( $(kctl "$CTX" -n "$nsa" get pods --no-headers 2>/dev/null | grep -v '^probe-' | grep -c . || true) > 0 )) && seen_a=1
    json="$(build_json telos-verify-own-cloud "$n")"
    building="$(yq -p json -r '.building' <<<"${json:-{\}}" 2>/dev/null || echo none)"
    [[ "$building" == "false" ]] && break
    sleep 2
  done
  result="$(yq -p json -r '.result' <<<"${json:-{\}}" 2>/dev/null || echo none)"
  expect SUCCESS "$result" "$TENANT_B 자기 cloud 빌드 #$n"
  if (( seen_b == 1 )); then pass "$TENANT_B Agent 가 $nsb 에 생성됨"; else fail "$TENANT_B Agent 를 $nsb 에서 보지 못함"; fi
  if (( seen_a == 0 )); then pass "$TENANT_B 빌드 중 $nsa 에 Agent 없음"; else fail "$TENANT_B 빌드 중 $nsa 에 Pod 가 생김"; fi

  # 다른 테넌트 cloud: 거부되거나, 최소한 Agent 가 만들어지지 않아야 한다
  n="$(jcurl "$(job_url telos-verify-other-cloud)/api/json" | yq -p json -r '.nextBuildNumber')"
  jcurl -X POST -o /dev/null "$(job_url telos-verify-other-cloud)/build?delay=0sec"
  seen_a=0
  deadline=$((SECONDS + 60))
  while (( SECONDS < deadline )); do
    (( $(kctl "$CTX" -n "$nsa" get pods --no-headers 2>/dev/null | grep -v '^probe-' | grep -c . || true) > 0 )) && seen_a=1
    json="$(build_json telos-verify-other-cloud "$n")"
    [[ "$(yq -p json -r '.building' <<<"${json:-{\}}" 2>/dev/null)" == "false" ]] && break
    sleep 2
  done
  result="$(yq -p json -r '.result' <<<"${json:-{\}}" 2>/dev/null || echo none)"
  if (( seen_a == 0 )) && [[ "$result" == "FAILURE" ]]; then
    pass "$TENANT_B 가 $TENANT_A cloud 사용 시 거부 (빌드 FAILURE, Agent 없음)"
  elif (( seen_a == 0 )) && [[ "$result" == "null" ]]; then
    pass "$TENANT_B 가 $TENANT_A cloud 사용 시 Agent 가 만들어지지 않음 (60초 대기, 빌드 중단)"
    jcurl -X POST -o /dev/null "$(job_url telos-verify-other-cloud)/$n/stop"
  else
    fail "$TENANT_B 가 $TENANT_A cloud 를 사용함 (result=$result, $nsa Pod=$seen_a)"
  fi
  if grep -qi "not allowed\|not authorized\|restrict" <<<"$(jcurl "$(job_url telos-verify-other-cloud)/$n/consoleText")"; then
    log "     거부 사유: $(jcurl "$(job_url telos-verify-other-cloud)/$n/consoleText" | grep -im1 'not allowed\|not authorized\|restrict' | cut -c1-160)"
  fi
}

verify_tenant_resources
verify_network
verify_resources
verify_build_clouds

log "== 결과: PASS $passed, FAIL $failed"
(( failed == 0 )) || die "멀티테넌시 검증 실패 ${failed}건"
log "멀티테넌시 검증 통과"
