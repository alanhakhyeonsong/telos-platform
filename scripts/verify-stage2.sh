#!/usr/bin/env bash
# 2단계 완료 기준 검증 (design.md §7.1, docs/profiles/local-k3d.md "2단계 검증").
#   - Argo CD 가 플랫폼 도구를 GitOps 로 관리한다 (default 프로젝트 미사용)
#   - Jenkins Controller 는 플랫폼 노드, 내장 executor 0
#   - Jenkins 계정은 테넌트 빌드 네임스페이스 Pod 관리만 할 수 있다
#   - 정상·실패 빌드 모두 Agent Pod 가 회수된다
#   - 두 번째 동시 요청은 한도(1)에 따라 대기한다
#   - Agent 에서 대상 클러스터 API, Management API, Argo CD 로 가는 경로가 막힌다 (Jenkins·인터넷은 열림)
# Jenkins 검증 Job(telos-verify/*)을 실행한다. 그 밖의 리소스는 바꾸지 않는다 (telos-verify 네임스페이스 제외).
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd curl ""
require_cmd yq "brew install yq"
guard_kubeconfig

readonly CTX="$TELOS_CTX_MGMT"
readonly APPS=("root-$TELOS_MGMT_ID" projects argocd build-platform jenkins)
readonly NS_ARGOCD="telos-argocd"
readonly NS_JENKINS="telos-jenkins"
readonly NS_BUILD="telos-build-platform"   # 테넌트 platform 빌드 네임스페이스 (ADR 0008)
readonly APP_WAIT_SEC=900          # 첫 설치는 Jenkins 플러그인 내려받기 시간이 들어간다
readonly BUILD_WAIT_SEC=300
readonly NS_VERIFY="telos-verify"
readonly PROBE_IMAGE="busybox:1.37@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec"

passed=0
failed=0
pass() { log "PASS $*"; passed=$((passed + 1)); }
fail() { log "FAIL $*"; failed=$((failed + 1)); }

workdir="$(mktemp -d "$TELOS_STATE_DIR/verify2.XXXXXX")"
pf_pid=""
cleanup() {
  if [[ -n "$pf_pid" ]]; then kill "$pf_pid" 2>/dev/null || true; fi
  rm -rf "$workdir"
  kctl "$CTX" delete namespace "$NS_VERIFY" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

app_field() { kctl "$CTX" -n "$NS_ARGOCD" get application "$1" -o jsonpath="$2" 2>/dev/null || true; }

# ---------------------------------------------------------------- 1. Argo CD
verify_argocd() {
  log "== 1. Argo CD 가 플랫폼 도구를 관리"
  local app deadline sync health
  for app in "${APPS[@]}"; do
    deadline=$((SECONDS + APP_WAIT_SEC))
    while :; do
      sync="$(app_field "$app" '{.status.sync.status}')"
      health="$(app_field "$app" '{.status.health.status}')"
      [[ "$sync" == "Synced" && "$health" == "Healthy" ]] && break
      (( SECONDS < deadline )) || break
      sleep 10
    done
    if [[ "$sync" == "Synced" && "$health" == "Healthy" ]]; then
      pass "Application $app: Synced, Healthy"
    else
      fail "Application $app: sync=${sync:-없음} health=${health:-없음}"
    fi
  done
  local default_apps
  default_apps="$(kctl "$CTX" -n "$NS_ARGOCD" get applications -o jsonpath='{range .items[?(@.spec.project=="default")]}{.metadata.name} {end}')"
  if [[ -z "$default_apps" ]]; then
    pass "default AppProject 를 쓰는 Application 없음"
  else
    fail "default AppProject 사용: $default_apps"
  fi
}

# ---------------------------------------------------------------- 2. Controller 배치와 권한
verify_controller() {
  log "== 2. Jenkins Controller 배치와 권한"
  local node workload sa
  node="$(kctl "$CTX" -n "$NS_JENKINS" get pod -l app.kubernetes.io/component=jenkins-controller -o jsonpath='{.items[0].spec.nodeName}' 2>/dev/null || true)"
  workload="$(kctl "$CTX" get node "${node:-none}" -o jsonpath='{.metadata.labels.workload}' 2>/dev/null || true)"
  if [[ "$workload" == "platform" ]]; then
    pass "Controller 는 플랫폼 노드($node)"
  else
    fail "Controller 노드 ${node:-없음}, workload=${workload:-없음}"
  fi

  sa="system:serviceaccount:${NS_JENKINS}:jenkins"
  can() { kctl "$CTX" auth can-i "$@" --as "$sa" 2>/dev/null || true; }
  local expect_yes=("create pods -n $NS_BUILD" "delete pods -n $NS_BUILD")
  local expect_no=("create pods -n default" "create pods -n kube-system" "create pods -n $NS_ARGOCD" "get secrets -n $NS_BUILD" "get secrets -n $NS_ARGOCD" "get secrets -n kube-system" "create clusterrolebindings")
  local q
  for q in "${expect_yes[@]}"; do
    # shellcheck disable=SC2086
    if [[ "$(can $q)" == "yes" ]]; then pass "Jenkins 계정 허용: $q"; else fail "Jenkins 계정이 못 함: $q"; fi
  done
  for q in "${expect_no[@]}"; do
    # shellcheck disable=SC2086
    if [[ "$(can $q)" == "no" ]]; then pass "Jenkins 계정 거부: $q"; else fail "Jenkins 계정이 할 수 있음: $q"; fi
  done
}

# ---------------------------------------------------------------- Jenkins API
# 로컬 포트는 kubectl 이 빈 포트를 고르게 한다. 사람이 연 port-forward 와 부딪히지 않는다
JENKINS_URL=""
start_port_forward() {
  kctl "$CTX" -n "$NS_JENKINS" port-forward svc/jenkins :8080 > "$workdir/pf.log" 2>&1 &
  pf_pid=$!
  local _ port
  for _ in $(seq 1 30); do
    port="$(sed -nE 's/^Forwarding from 127\.0\.0\.1:([0-9]+) .*/\1/p' "$workdir/pf.log" | head -1)"
    if [[ -n "$port" ]] && curl -s -o /dev/null "http://127.0.0.1:${port}/login"; then
      JENKINS_URL="http://127.0.0.1:${port}"
      return 0
    fi
    sleep 1
  done
  die "Jenkins port-forward 실패: $(cat "$workdir/pf.log")"
}
jcurl() {
  # 비밀번호는 파일에서 curl 설정으로 넘겨 프로세스 목록·로그에 남지 않게 한다
  curl -s -K "$workdir/curl.conf" -b "$workdir/cookies" -c "$workdir/cookies" "$@"
}
prepare_api() {
  (umask 077; printf 'user = "admin:%s"\n' "$(cat "$TELOS_STATE_DIR/secrets/jenkins-admin")" > "$workdir/curl.conf")
  local crumb
  crumb="$(jcurl "$JENKINS_URL/crumbIssuer/api/json" | yq -p json -r '.crumbRequestField + ":" + .crumb')"
  [[ "$crumb" == *:* ]] || die "Jenkins crumb 조회 실패 (관리자 인증 확인)"
  echo "header = \"$crumb\"" >> "$workdir/curl.conf"
}

job_path() { echo "job/telos-verify/job/$1"; }
next_build() { jcurl "$JENKINS_URL/$(job_path "$1")/api/json" | yq -p json -r '.nextBuildNumber'; }
# 대기 시간(quiet period) 없이 바로 실행한다. 대기 중인 같은 Job 요청은 Jenkins 가 하나로 합치므로
# 동시 실행 시험이 성립하려면 요청마다 즉시 빌드가 생겨야 한다.
trigger() { # job [buildWithParameters?k=v]
  local path="${2:-build}" sep="?"
  [[ "$path" == *\?* ]] && sep="&"
  jcurl -X POST -o /dev/null -w '%{http_code}' "$JENKINS_URL/$(job_path "$1")/${path}${sep}delay=0sec"
}
build_exists() { # job number → 빌드가 생길 때까지 최대 60초
  local _
  for _ in $(seq 1 30); do
    [[ "$(jcurl -o /dev/null -w '%{http_code}' "$JENKINS_URL/$(job_path "$1")/$2/api/json")" == "200" ]] && return 0
    sleep 2
  done
  return 1
}
build_result() { # job number → SUCCESS/FAILURE/... 끝날 때까지 대기
  local deadline=$((SECONDS + BUILD_WAIT_SEC)) json building
  while (( SECONDS < deadline )); do
    json="$(jcurl "$JENKINS_URL/$(job_path "$1")/$2/api/json" || true)"
    # yq 의 // 는 false 도 대체값으로 바꾸므로 쓰지 않는다 (빌드 종료를 놓친다)
    building="$(yq -p json -r '.building' <<<"${json:-{\}}" 2>/dev/null || echo none)"
    if [[ "$building" == "false" ]]; then
      yq -p json -r '.result' <<<"$json"
      return 0
    fi
    sleep 3
  done
  echo "TIMEOUT"
}
ci_pod_count() { kctl "$CTX" -n "$NS_BUILD" get pods --no-headers 2>/dev/null | grep -c . || true; }
wait_ci_empty() {
  local _
  for _ in $(seq 1 30); do
    [[ "$(ci_pod_count)" == "0" ]] && return 0
    sleep 2
  done
  return 1
}

# ---------------------------------------------------------------- 3. Agent 수명
verify_agent_lifecycle() {
  log "== 3. 정상·실패 빌드 후 Agent 회수"
  local job expect n result
  for job in success failure; do
    expect="SUCCESS"; [[ "$job" == "failure" ]] && expect="FAILURE"
    n="$(next_build "$job")"
    trigger "$job" >/dev/null
    build_exists "$job" "$n" || { fail "telos-verify/$job #$n 빌드가 생기지 않음"; continue; }
    result="$(build_result "$job" "$n")"
    if [[ "$result" == "$expect" ]]; then
      pass "telos-verify/$job #$n 결과 $result"
    else
      fail "telos-verify/$job #$n 결과 $result (기대 $expect)"
    fi
    if wait_ci_empty; then
      pass "telos-verify/$job 이후 빌드 네임스페이스에 Agent Pod 없음"
    else
      fail "telos-verify/$job 이후 Agent Pod 가 남음: $(ci_pod_count)개"
    fi
  done
}

# ---------------------------------------------------------------- 4. 동시 빌드 한도
verify_concurrency() {
  log "== 4. 동시 요청 두 개 (한도 1)"
  local n1 n2 max=0 queued=0 c q r1 r2 deadline
  n1="$(next_build sleep)"; trigger sleep >/dev/null
  build_exists sleep "$n1" || { fail "sleep #$n1 빌드가 생기지 않음"; return; }
  n2="$(next_build sleep)"; trigger sleep >/dev/null
  build_exists sleep "$n2" || { fail "sleep #$n2 빌드가 생기지 않음 (요청이 합쳐짐)"; return; }
  deadline=$((SECONDS + BUILD_WAIT_SEC))
  while (( SECONDS < deadline )); do
    c="$(ci_pod_count)"; (( c > max )) && max=$c
    q="$(jcurl "$JENKINS_URL/queue/api/json" | yq -p json -r '.items | length')"
    (( c == 1 && q >= 1 )) && queued=1
    [[ "$(jcurl "$JENKINS_URL/$(job_path sleep)/$n2/api/json" | yq -p json -r '.building' 2>/dev/null)" == "false" ]] && break
    sleep 2
  done
  r1="$(build_result sleep "$n1")"; r2="$(build_result sleep "$n2")"
  if (( max <= 1 )); then pass "동시 Agent Pod 최대 ${max}개 (한도 1)"; else fail "동시 Agent Pod 최대 ${max}개"; fi
  if (( queued == 1 )); then pass "Agent 1개 실행 중 두 번째 요청이 대기열에 있었음"; else fail "대기열 대기를 관찰하지 못함"; fi
  if [[ "$r1" == "SUCCESS" && "$r2" == "SUCCESS" ]]; then pass "두 빌드 모두 성공 (#$n1, #$n2)"; else fail "빌드 결과 #$n1=$r1 #$n2=$r2"; fi
  wait_ci_empty || fail "동시 빌드 이후 Agent Pod 가 남음"
}

# ---------------------------------------------------------------- 5. Agent 네트워크 경계
verify_reachability() {
  log "== 5. Agent 에서 대상 클러스터·플랫폼 경로 차단"
  local alpha_ip alpha_api n result console
  # 대상 API 주소: local 은 k3d 네트워크 안 주소, 그 밖의 프로필은 Argo CD 클러스터 Secret 이 쓰는 주소(사설 경로)
  if [[ "$TELOS_PROFILE" == "local" ]]; then
    alpha_ip="$(docker inspect -f "{{(index .NetworkSettings.Networks \"$TELOS_NETWORK\").IPAddress}}" k3d-alpha-server-0)"
    alpha_api="${alpha_ip}:6443"
  else
    alpha_api="$(kctl "$CTX" -n "$NS_ARGOCD" get secret "cluster-$TELOS_TARGET_ID" -o jsonpath='{.data.server}' 2>/dev/null | base64 -d 2>/dev/null || true)"
    alpha_api="${alpha_api#https://}"; alpha_api="${alpha_api%%/*}"
    [[ "$alpha_api" == *:* ]] || alpha_api="${alpha_api}:443"
    alpha_ip="${alpha_api%:*}"
  fi
  [[ -n "$alpha_ip" ]] || { fail "대상 클러스터 API 주소를 찾지 못함"; return; }

  # 대조군: 빌드 네임스페이스 밖(telos-verify)의 Pod 는 Alpha API 에 닿는다 (4단계 Argo CD 전제)
  # 앞선 검증이 --wait=false 로 지운 네임스페이스가 Terminating 이면 Pod 생성이 거부된다 (lessons-log 2026-11-20). 삭제 완료를 기다린 뒤 만든다
  kctl "$CTX" delete namespace "$NS_VERIFY" --ignore-not-found --wait=true --timeout=120s >/dev/null
  kctl "$CTX" create namespace "$NS_VERIFY" >/dev/null 2>&1 || true
  kctl "$CTX" -n "$NS_VERIFY" run alpha-reach --image="$PROBE_IMAGE" --restart=Never \
    --overrides='{"spec":{"automountServiceAccountToken":false}}' \
    -- nc -z -w 5 "$alpha_ip" "${alpha_api##*:}" >/dev/null
  if kctl "$CTX" -n "$NS_VERIFY" wait pod/alpha-reach --timeout=120s \
       --for=jsonpath='{.status.phase}'=Succeeded >/dev/null 2>&1; then
    pass "대조군: 빌드 네임스페이스 밖 Pod 에서 Alpha API($alpha_api) 연결됨"
  else
    fail "대조군: 빌드 네임스페이스 밖 Pod 에서도 Alpha API($alpha_api) 연결 안 됨 (아래 차단 결과를 신뢰할 수 없음)"
  fi

  n="$(next_build reachability)"
  trigger reachability "buildWithParameters?ALPHA_API=${alpha_api}" >/dev/null
  build_exists reachability "$n" || { fail "reachability #$n 빌드가 생기지 않음"; return; }
  result="$(build_result reachability "$n")"
  console="$(jcurl "$JENKINS_URL/$(job_path reachability)/$n/consoleText")"
  # 빌드가 성공했을 때만 판정한다. 실패 로그에는 스크립트 원문이 찍혀 문자열 검색이 거짓 통과할 수 있다
  if [[ "$result" != "SUCCESS" ]]; then
    fail "reachability #$n 결과 $result (차단 판정 불가)"
    return
  fi
  local line
  for line in "BLOCKED ${alpha_api}" "BLOCKED kubernetes.default.svc:443" "BLOCKED argocd-server.${NS_ARGOCD}.svc:80" \
              "OPEN jenkins.${NS_JENKINS}.svc:8080" "OPEN github.com:443" "SA_TOKEN absent"; do
    # 줄 전체가 정확히 같아야 한다 (셸 명령 echo 와 구분)
    if grep -qxF "$line" <<<"$console"; then pass "Agent: $line"; else fail "Agent: '$line' 이 아님"; fi
  done
}

# ---------------------------------------------------------------- 실행
verify_argocd
verify_controller
start_port_forward
prepare_api
verify_agent_lifecycle
verify_concurrency
verify_reachability

log "== 결과: PASS $passed, FAIL $failed"
(( failed == 0 )) || die "2단계 검증 실패 ${failed}건"
log "2단계 검증 통과"
