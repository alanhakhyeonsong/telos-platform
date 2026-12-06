#!/usr/bin/env bash
# 점진 배포 완료 기준 검증 (ADR 0035, design.md §4.5, 계획 portal-progressive-delivery P5). 대상 클러스터 alpha 하나에서 본다.
#   1. 전제: Rollouts 컨트롤러 Ready, Gateway API 플러그인 설정(sha256 이 Ansible 고정값과 같음), CRD, AppProject 허용 kind,
#      배포 계정 rollouts 쓰기 (대조군: AnalysisTemplate 은 허용 목록 밖, kube-system 쓰기 거부)
#   2. 임시 Application 이 테넌트 ApplicationSet 의 0.5.0 동기화 정책(templatePatch)을 그대로 쓰는지 (live ApplicationSet 에서 만든다)
#      롤링에서도 HTTPRoute 가 <app> 100·<app>-canary 0 두 backendRef 이고 <app>-canary Service 가 있는지 (차트 0.6.0, 실측 16)
#   3. 롤링 → 블루그린: 연속 요청 실패 0, Rollout Healthy 뒤 Deployment 정리(PruneLast), 새 리비전은 미리보기 주소에만,
#      Application Suspended, 액션 계정 promote-full 뒤 운영 주소가 새 리비전
#   4. 블루그린 → 롤링 두 단계: detach 뒤 새 ReplicaSet 없음(currentPodHash 유지), active Service 해시 selector 제거, 실패 0,
#      HTTPRoute 모양 유지(두 backendRef 100/0)
#   5. 롤링 → 카나리: 20% 정지, Rollout 비율 = HTTPRoute weight, 실제 분배, 권한 대조군, 무관한 Git 변경 뒤 비율 유지
#      (ignoreDifferences + ApplyOutOfSyncOnly), 정지 중 Synced 유지, 라우트 규칙 변경 반영(실측 11), resume → 50%, promote-full → 100%
#   6. 중단: abort → 100/0, Rollout Degraded, Application Synced/Degraded, 응답은 stable. Git 되돌리기 → Healthy
#   7. 카나리 → 롤링 두 단계: 블루그린과 같은 확인
#   8. 정리: 임시 Application(finalizer 로 리소스 정리), 앱 네임스페이스 잔여 없음, 원격 임시 브랜치 삭제
# 진행·전환·중단(resume, promote-full, abort)은 포털과 같은 경로다: Keycloak 서비스 계정 telos-portal-cd-action 으로 Argo CD resource action.
#
# 대상 네임스페이스: 새 앱 네임스페이스는 프로비저너만 만들고(쿼터·NetworkPolicy·pull Secret·Argo CD 감시 목록), Argo CD 의 alpha 등록이
# 앱 네임스페이스로 한정돼 있어 임시 네임스페이스를 쓸 수 없다. 그래서 샘플 앱 네임스페이스(app-team-sample-sample-app)에 다른 앱 이름
# progressive-probe 로 배포한다. 차트 리소스 이름·selector 라벨이 모두 앱 이름이라 sample-app 과 겹치지 않고, 정리는 이 Application 이
# 만든 것(finalizer)과 이름 progressive-probe* 만 본다. sample-app Application 에는 잠시 orphaned 경고만 생긴다.
#
# 부수 효과: 테넌트 GitOps 저장소에 임시 브랜치 verify/progressive-<시각>(끝나면 삭제, main 은 건드리지 않음), 앱 네임스페이스에
# progressive-probe Pod 1~2개(쿼터 여유 안). 이미지는 sample-app 의 배포 digest 를 그대로 쓰고(빌드 없음), 리비전은 환경변수
# TELOS_SOURCE_SHA 만 바꿔 만든다(/version 응답으로 구분). 약 40분.
# 먼저: source profiles/nhncloud/env.sh, 테넌트 저장소 HTTPS push 자격 증명(verify-stage4 와 같음), make configure(Rollouts, 액션 계정)
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd curl ""
require_cmd jq "brew install jq"
require_cmd yq "brew install yq"
require_cmd git ""
guard_kubeconfig

readonly TENANT="team-sample"
readonly APP="progressive-probe"
readonly TARGET="$TELOS_TARGET_ID"
readonly APP_NS="app-${TENANT}-sample-app"
readonly ARGO_APP="verify-${APP}"
readonly PROJECT="tenant-${TENANT}"
readonly APPSET="tenant-${TENANT}-apps"
# 0.6.0: HTTPRoute 가 전략과 무관하게 같은 모양이다(실측 16). 0.5.0 으로 돌리면 롤링 모양 확인이 실패한다
readonly CHART_VERSION="${TELOS_PROBE_CHART_VERSION:-0.6.0}"
readonly GITOPS_REPO_HTTPS="https://github.com/alanhakhyeonsong/telos-gitops-${TENANT}.git"
RUN_ID="$(date +%Y%m%d%H%M%S)"; readonly RUN_ID
readonly BRANCH="verify/progressive-${RUN_ID}"
readonly DIR="telos-verify/${APP}"
readonly DEPLOYER="system:serviceaccount:telos-argocd:argocd-deployer"
readonly ROLLOUTS_NS="telos-argo-rollouts"
CTX_TARGET="$(ctx_of "$TARGET")"; readonly CTX_TARGET
CA_FILE="$(trust_ca_file)"; readonly CA_FILE
readonly KC_TOKEN_URL="https://sso.$TELOS_DOMAIN/realms/telos/protocol/openid-connect/token"
readonly SYNC_WAIT_SEC=600
readonly ROLL_WAIT_SEC=600
readonly HTTP_WAIT_SEC=300
readonly MIN_PROBE_SAMPLES=30
readonly STALL_WAIT_SEC="${TELOS_PROGRESSIVE_STALL_WAIT_SEC:-300}"
# 카나리 전환 멈춤(실측 14)을 FAIL 로 남긴 뒤 복구해 뒤 항목을 계속 본다. false 면 복구하지 않는다(원인 조사용)
readonly STALL_RECOVER="${TELOS_PROGRESSIVE_STALL_RECOVER:-true}"
# all(기본), canary-switch(롤링 r0 → 카나리 전환만), bluegreen-canary-switch(블루그린 구간 뒤 카나리 전환까지). 뒤 둘은 동기화 문제 재현용
STALL_DIR=""
readonly SCENARIO="${TELOS_PROGRESSIVE_SCENARIO:-all}"
# abort-detach: 롤링 → 카나리 전환 뒤 r3 중단 직후 되돌리기와 detach 를 한 커밋으로 반영한다. 정리 지연(30초) 중인 중단 Pod 가
# 운영 Service 에 들어오는지 본다 (2026-12-06 가설 1 재현)
case "$SCENARIO" in all|canary-switch|bluegreen-canary-switch|abort-detach) ;; *) die "TELOS_PROGRESSIVE_SCENARIO 는 all, canary-switch, bluegreen-canary-switch, abort-detach 입니다 (입력: $SCENARIO)";; esac

passed=0
failed=0
pass() { log "PASS $*"; passed=$((passed + 1)); }
fail() { log "FAIL $*"; failed=$((failed + 1)); }
expect() { # 설명 기대 실제
  if [[ "$3" == "$2" ]]; then pass "$1 ($3)"; else fail "$1 (기대 $2, 실제 ${3:-없음})"; fi
}

# 동시 실행 가드: 이름이 고정이라(APP, ARGO_APP) 두 실행이 겹치면 뒤 실행이 앞 실행의 Application 을 덮어쓰고,
# 먼저 끝난 쪽의 정리가 다른 실행의 Application 을 지운다 (2026-12-06 lessons-log). trap 을 걸기 전에 멈춰 남의 것을 정리하지 않는다
other_app="$(kctl "$TELOS_CTX_MGMT" -n telos-argocd get application "$ARGO_APP" -o name 2>/dev/null || true)"
other_branches="$(git ls-remote --heads "$GITOPS_REPO_HTTPS" 'verify/progressive-*' 2>/dev/null \
  | awk '{sub("refs/heads/", "", $2); printf "%s ", $2}' || true)"
if [[ -n "$other_app" || -n "$other_branches" ]]; then
  app_state="없음"
  if [[ -n "$other_app" ]]; then
    app_state="$(kctl "$TELOS_CTX_MGMT" -n telos-argocd get application "$ARGO_APP" -o jsonpath='{.metadata.labels.telos\.io/verify-run}' 2>/dev/null || true)"
    app_state="있음 (실행 ID ${app_state:-모름})"
  fi
  die "다른 점진 배포 검증이 실행 중이거나 지난 실행의 잔여물이 있습니다 (Application $ARGO_APP: $app_state, 원격 브랜치: ${other_branches:-없음}). 실행 중인 검증이 없으면 둘을 지운 뒤 다시 실행하세요"
fi
unset other_app other_branches

(umask 077; mkdir -p "$TELOS_STATE_DIR/verify")
WORK="$(mktemp -d "$TELOS_STATE_DIR/verify/progressive.XXXXXX")"
chmod 700 "$WORK"
# 연속 요청·엔드포인트 기록은 정리 뒤에도 남긴다 (2026-12-06: 응답 없음 원인을 가를 기록이 WORK 와 함께 지워졌다)
KEEP_DIR="$TELOS_STATE_DIR/verify/progressive-$RUN_ID"
(umask 077; mkdir -p "$KEEP_DIR")
PROBE_SEQ=0
PROBE_PID=""
EP_PID=""
CLEANED=0
OB=""

# ---------------------------------------------------------------- 정리
probe_kill() { if [[ -n "$PROBE_PID" ]]; then kill "$PROBE_PID" 2>/dev/null || true; wait "$PROBE_PID" 2>/dev/null || true; PROBE_PID=""; fi; }
ep_kill() { if [[ -n "$EP_PID" ]]; then kill "$EP_PID" 2>/dev/null || true; wait "$EP_PID" 2>/dev/null || true; EP_PID=""; fi; }
residue() { # 앱 네임스페이스에 남은 progressive-probe 리소스 이름 (이 스크립트가 만든 이름만 본다)
  kctl "$CTX_TARGET" -n "$APP_NS" get deployments.apps,rollouts.argoproj.io,replicasets.apps,pods,services,httproutes.gateway.networking.k8s.io,serviceaccounts,configmaps \
    -o name 2>/dev/null | grep -E "/${APP}(-|$)" || true
}
teardown() {
  probe_kill
  ep_kill
  local owner
  owner="$(kctl "$TELOS_CTX_MGMT" -n telos-argocd get application "$ARGO_APP" -o jsonpath='{.metadata.labels.telos\.io/verify-run}' 2>/dev/null || true)"
  if [[ -n "$owner" && "$owner" != "$RUN_ID" ]]; then
    # 다른 실행이 같은 이름으로 다시 만든 Application 이다. 지우면 그 실행이 깨진다
    warn "정리: Application $ARGO_APP 은 다른 실행($owner)의 것이라 지우지 않는다" >&2
    if [[ -d "$WORK/gitops/.git" ]]; then git -C "$WORK/gitops" push -q origin --delete "$BRANCH" >/dev/null 2>&1 || true; fi
    echo ""
    return 0
  fi
  log "정리: 임시 Application $ARGO_APP 삭제 (finalizer 로 리소스 정리)"
  kctl "$TELOS_CTX_MGMT" -n telos-argocd delete application "$ARGO_APP" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  local deadline=$((SECONDS + 300)) left=""
  while (( SECONDS < deadline )); do
    left="$(kctl "$TELOS_CTX_MGMT" -n telos-argocd get application "$ARGO_APP" -o name 2>/dev/null || true)$(residue)"
    [[ -z "$left" ]] && break
    sleep 5
  done
  if [[ -d "$WORK/gitops/.git" ]]; then
    git -C "$WORK/gitops" push -q origin --delete "$BRANCH" >/dev/null 2>&1 || true
  fi
  echo "$left"
}
cleanup() {
  if [[ "$CLEANED" != "1" ]]; then
    local left
    left="$(teardown)"
    [[ -z "$left" ]] || warn "정리 뒤 남은 것: $(echo "$left" | tr '\n' ' ') (수동 확인 필요)"
  fi
  pf_close_all
  rm -rf "$WORK"
}
trap cleanup EXIT

# ================================================================ 8. 정리
finish() {
  log "== 9. 정리"
  left="$(teardown)"
  CLEANED=1
  if [[ -z "$left" ]]; then pass "임시 Application·앱 네임스페이스 리소스 정리, 잔여 없음"; else fail "정리 뒤 남은 것: $(echo "$left" | tr '\n' ' ')"; fi
  if [[ -z "$(git ls-remote --heads "$GITOPS_REPO_HTTPS" "$BRANCH" 2>/dev/null || true)" ]]; then pass "원격 임시 브랜치 삭제"; else fail "원격 임시 브랜치 남음: $BRANCH"; fi
  if [[ -z "$SAMPLE_BEFORE" ]]; then
    fail "sample-app 워크로드 영향 없음 (대조군): 시작 시 sample-app Deployment·Rollout 을 찾지 못해 기준이 없음"
  else
    expect "sample-app 워크로드 영향 없음 (대조군)" "$SAMPLE_BEFORE" "$(sample_workload)"
  fi

  log "== 결과: PASS $passed, FAIL $failed"
  (( failed == 0 )) || die "점진 배포 검증 실패 ${failed}건"
  log "점진 배포 검증 통과"
}

code() { curl -s -o /dev/null -w '%{http_code}' "$@" || true; }

# ---------------------------------------------------------------- 조회 도우미
argo() { kctl "$TELOS_CTX_MGMT" -n telos-argocd get application "$ARGO_APP" -o jsonpath="$1" 2>/dev/null || true; }
ro() { kctl "$CTX_TARGET" -n "$APP_NS" get rollouts.argoproj.io "$APP" -o jsonpath="$1" 2>/dev/null || true; }
route_weight() { # 백엔드 Service 이름 → 첫 규칙의 weight
  kctl "$CTX_TARGET" -n "$APP_NS" get httproutes.gateway.networking.k8s.io "$APP" -o json 2>/dev/null \
    | jq -r --arg n "$1" '[.spec.rules[0].backendRefs[] | select(.name == $n) | .weight][0] // empty' 2>/dev/null || true
}
route_shape() { # 첫 규칙의 backendRef 이름:weight 목록 (예: progressive-probe:100,progressive-probe-canary:0)
  kctl "$CTX_TARGET" -n "$APP_NS" get httproutes.gateway.networking.k8s.io "$APP" -o json 2>/dev/null \
    | jq -r '[.spec.rules[0].backendRefs[] | "\(.name):\(.weight)"] | join(",")' 2>/dev/null || true
}
svc_selector_hash() { kctl "$CTX_TARGET" -n "$APP_NS" get service "$1" -o jsonpath='{.spec.selector.rollouts-pod-template-hash}' 2>/dev/null || true; }
exists() { [[ -n "$(kctl "$CTX_TARGET" -n "$APP_NS" get "$1" "$2" -o name 2>/dev/null || true)" ]]; }
# PruneLast 라 점진 배포 → 롤링에서 Rollout 은 동기화 마지막에 지워진다. Application Healthy 직후 한 번만 보면 지우는 중에 걸리므로 기다려서 본다
deployment_only() { exists deployments.apps "$APP" && ! exists rollouts.argoproj.io "$APP"; }
rs_count() { kctl "$CTX_TARGET" -n "$APP_NS" get replicasets.apps -l "app.kubernetes.io/name=$APP" -o name 2>/dev/null | grep -c . || true; }
version_of() { # 호스트 → /version 의 sourceSha
  edge_curl "$1" -s --max-time 5 --cacert "$CA_FILE" "https://$1/version" 2>/dev/null | jq -r '.sourceSha // empty' 2>/dev/null || true
}
wait_for() { # 초 조건함수 [인자...] → 조건이 참이 될 때까지
  local deadline=$((SECONDS + $1)); shift
  while (( SECONDS < deadline )); do
    if "$@"; then return 0; fi
    sleep 3
  done
  return 1
}
app_at() { # 리비전 동기화상태 health
  local revs st
  revs="$(argo '{.status.sync.revisions}')"
  st="$(argo '{.status.sync.status}/{.status.health.status}')"
  [[ "$revs" == *"$1"* && "$st" == "$2/$3" ]]
}
stall_dump() { # 멈춤 진단: Application·Rollout·HTTPRoute 상태를 상태 디렉토리에 남긴다 (비밀값 없음)
  STALL_DIR="$TELOS_STATE_DIR/verify/progressive-stall-$RUN_ID"
  (umask 077; mkdir -p "$STALL_DIR")
  kctl "$TELOS_CTX_MGMT" -n telos-argocd get application "$ARGO_APP" -o json > "$STALL_DIR/application.json" 2>/dev/null || true
  kctl "$CTX_TARGET" -n "$APP_NS" get rollouts.argoproj.io "$APP" -o json > "$STALL_DIR/rollout.json" 2>/dev/null || true
  kctl "$CTX_TARGET" -n "$APP_NS" get httproutes.gateway.networking.k8s.io "$APP" -o json > "$STALL_DIR/httproute.json" 2>/dev/null || true
  kctl "$CTX_TARGET" -n "$APP_NS" get events --field-selector "involvedObject.name=$APP" -o json > "$STALL_DIR/events.json" 2>/dev/null || true
}
refresh() { kctl "$TELOS_CTX_MGMT" -n telos-argocd annotate application "$ARGO_APP" "argocd.argoproj.io/refresh=${1:-normal}" --overwrite >/dev/null 2>&1 || true; }
wait_app() { # 리비전 health(기본 Healthy) → Synced 이고 그 health 일 때까지 (Argo CD 가 저장소를 빨리 보게 refresh 를 건다)
  local health="${2:-Healthy}" deadline=$((SECONDS + SYNC_WAIT_SEC)) next=0
  while (( SECONDS < deadline )); do
    if (( SECONDS >= next )); then refresh; next=$((SECONDS + 30)); fi
    if app_at "$1" Synced "$health"; then return 0; fi
    sleep 5
  done
  return 1
}
check_app() { # 설명 리비전 health
  if wait_app "$2" "$3"; then pass "$1: Application Synced/$3 (${2:0:12})"
  else fail "$1: Application $(argo '{.status.sync.status}/{.status.health.status}') (기대 Synced/$3, ${2:0:12})"; return 1; fi
}
ro_phase_is() { [[ "$(ro '{.status.phase}')" == "$1" ]]; }
version_is() { [[ "$(version_of "$1")" == "$2" ]]; }
host_serves() { # 설명 호스트 기대 리비전
  if wait_for "$HTTP_WAIT_SEC" version_is "$2" "$3"; then pass "$1 ($2 → $3)"; else fail "$1 ($2 → $(version_of "$2"), 기대 $3)"; fi
}

# 운영 Service 엔드포인트 기록 (detach 구간). selector 에서 해시가 빠지면 정리 지연 중인 다른 리비전 Pod 가
# 운영 Service 에 들어올 수 있다 (2026-12-06 가설 1). 1초마다 Ready 엔드포인트의 Pod 이름을 Mac 시각과 함께 남긴다
ep_sampler_start() { # 기록 이름
  local f="$KEEP_DIR/endpoints-$1.log"
  (umask 077; : > "$f")
  (
    set +e
    while :; do
      pods="$(kctl "$CTX_TARGET" -n "$APP_NS" get endpointslices.discovery.k8s.io -l "kubernetes.io/service-name=$APP" -o json 2>/dev/null \
        | jq -r '[.items[].endpoints[]? | select(.conditions.ready != false) | .targetRef.name // empty] | sort | join(",")' 2>/dev/null)"
      printf '%s %s\n' "$(date +%s)" "${pods:--}" >> "$f"
      sleep 1
    done
  ) &
  EP_PID=$!
}
ep_sampler_stop_check() { # 설명 기록이름 기대해시 → 기록 동안 운영 Service 엔드포인트 Pod 가 기대 해시뿐인지
  ep_kill
  local f="$KEEP_DIR/endpoints-$2.log" others n
  n="$(grep -c . "$f" 2>/dev/null || true)"; n="${n:-0}"
  # Rollout Pod 이름은 <앱>-<해시>-<접미사>
  others="$(awk '{ print $2 }' "$f" 2>/dev/null | tr ',' '\n' | grep -v '^-$' | grep . \
    | sed -E "s/^${APP}-([a-z0-9]+)-[a-z0-9]+$/\1/" | sort -u | grep -vx "$3" | tr '\n' ' ' || true)"
  if (( n == 0 )); then
    fail "$1: 엔드포인트 기록 없음 ($f)"
  elif [[ -z "$others" ]]; then
    pass "$1: 운영 Service 엔드포인트는 stable($3) Pod 뿐 ($n 회 기록)"
  else
    fail "$1: 운영 Service 엔드포인트에 stable($3) 밖 Pod 해시 $others가 들어옴. 처음 $(awk -v h="$3" '{ n=split($2, a, ","); for (i=1;i<=n;i++) if (a[i] != "-" && index(a[i], "-" h "-") == 0) { print $1; exit } }' "$f" 2>/dev/null || true) (기록 $f)"
  fi
}

# ---------------------------------------------------------------- 연속 요청 (공백 판정)
probe_start() { # 호스트 → 0.2초 간격 요청을 기록한다 (시각 코드 리비전)
  local host="$1" f="$WORK/probe.log"
  : > "$f"
  (
    set +e
    while :; do
      out="$(edge_curl "$host" -s --max-time 3 --cacert "$CA_FILE" -w '\n%{http_code}' "https://$host/version" 2>/dev/null)"
      c="${out##*$'\n'}"; b="${out%$'\n'*}"
      s="$(jq -r '.sourceSha // "-"' <<<"$b" 2>/dev/null)"
      printf '%s %s %s\n' "$(date +%s)" "${c:-000}" "${s:--}" >> "$f"
      sleep 0.2
    done
  ) &
  PROBE_PID=$!
}
probe_stop_check() { # 설명 → HTTP 오류 0 이고 표본이 충분한지
  # 응답 없음(000: 3초 안에 응답이 없거나 연결 오류)은 HTTP 오류와 따로 센다. 전환 공백이면 Envoy 가 503 을 준다.
  # 2026-11-30 반복 실측에서 000 은 전환 시점과 무관하게 한 건씩만 나왔다(운영자 Mac → 공인 LB 경로). 연속 2건 이상이거나 1% 를 넘으면 실패다
  probe_kill
  local f="$WORK/probe.log" total http_bad none none_run
  PROBE_SEQ=$((PROBE_SEQ + 1))
  # 파일 이름은 번호만 쓰고 설명은 목록 파일에 둔다 (설명이 한글이다)
  (umask 077; cp "$f" "$KEEP_DIR/probe-$PROBE_SEQ.log" 2>/dev/null || true; printf 'probe-%s.log %s\n' "$PROBE_SEQ" "$1" >> "$KEEP_DIR/index.txt")
  # 응답한 리비전 분포 (sourceSha 의 verify-<RUN_ID>- 접두사를 뺀다, - 는 응답 없음·본문 없음)
  log "     응답 리비전 분포: $(awk -v p="verify-$RUN_ID-" '{ sub(p, "", $3); n[$3]++ } END { for (k in n) printf "%s=%d ", k, n[k] }' "$f" 2>/dev/null || true)"
  total="$(grep -c . "$f" 2>/dev/null || true)"; total="${total:-0}"
  http_bad="$(awk '$2 != "200" && $2 != "000"' "$f" | grep -c . || true)"; http_bad="${http_bad:-0}"
  none="$(awk '$2 == "000"' "$f" | grep -c . || true)"; none="${none:-0}"
  none_run="$(awk '{ if ($2 == "000") { r++; if (r > m) m = r } else r = 0 } END { print m + 0 }' "$f" 2>/dev/null || echo 0)"
  if (( total >= MIN_PROBE_SAMPLES && http_bad == 0 && none_run < 2 && none * 100 <= total )); then
    if (( none > 0 )); then pass "$1: 연속 요청 $total 건 HTTP 오류 0 (응답 없음 $none 건, 연속 없음)"; else pass "$1: 연속 요청 $total 건 실패 0"; fi
  else
    fail "$1: 연속 요청 $total 건 중 HTTP 오류 $http_bad, 응답 없음 $none (최대 연속 $none_run, 표본 최소 $MIN_PROBE_SAMPLES)"
    awk '$2 != "200"' "$f" | head -5 | sed 's/^/    /' >&2 || true
  fi
}
sample_count() { # 호스트 횟수 리비전 → 그 리비전 응답 수
  local n=0
  for _ in $(seq 1 "$2"); do
    if [[ "$(version_of "$1")" == "$3" ]]; then n=$((n + 1)); fi
  done
  echo "$n"
}

# ---------------------------------------------------------------- Argo CD API (포털 계정)
pf_open AC "$TELOS_CTX_MGMT" telos-argocd svc/argocd-server 80
ac_ensure() { # 오래 도는 검증이라 port-forward 가 끊겼으면 다시 연다
  [[ "$(code "$AC/healthz")" == "200" ]] || pf_open AC "$TELOS_CTX_MGMT" telos-argocd svc/argocd-server 80
}
cd_token() { # 계정(read|action) → $WORK/<계정>.hdr (Keycloak 액세스 토큰은 짧아서 부를 때마다 받는다)
  printf 'Authorization: Bearer %s\n' \
    "$(curl -s --cacert "$CA_FILE" --data @"$WORK/$1.form" "$KC_TOKEN_URL" | jq -r '.access_token // empty' || true)" > "$WORK/$1.hdr"
}
rollout_action() { # 계정 액션 [Application] [네임스페이스] → HTTP 코드
  local app="${3:-$ARGO_APP}" ns="${4:-$APP_NS}"
  ac_ensure; cd_token "$1"
  code -X POST -H @"$WORK/$1.hdr" -H 'Content-Type: application/json' -d "\"$2\"" \
    "$AC/api/v1/applications/$app/resource/actions?namespace=$ns&resourceName=$APP&version=v1alpha1&kind=Rollout&group=argoproj.io"
}

# ---------------------------------------------------------------- Git (임시 브랜치)
LAST_SHA=""
git_push() { # 메시지 → LAST_SHA
  local g="$WORK/gitops"
  git -C "$g" add -A
  git -C "$g" -c user.name=telos-verify -c user.email=verify@telos.invalid commit -q -m "verify-progressive: $1 (자동 삭제 브랜치)"
  git -C "$g" push -q origin "$BRANCH" || die "임시 브랜치 push 실패"
  LAST_SHA="$(git -C "$g" rev-parse HEAD)"
  log "     커밋 ${LAST_SHA:0:12}: $1"
  # 포털과 같이 커밋 직후 hard refresh 한다. 2026-11-30 실측: 새 리비전에서 이전 manifest 로 비교한 결과(Synced)가 남아
  # ApplyOutOfSyncOnly 가 HTTPRoute 를 건너뛰고 Rollout Healthy 를 기다리며 동기화가 멈췄다 (ADR 0035 실측 14)
  refresh hard
}
set_marker() { M="$1" yq -i '.env.TELOS_SOURCE_SHA = strenv(M)' "$WORK/gitops/$DIR/values.yaml"; }
set_strategy() { # 전략 [detach]
  if [[ "${2:-}" == "detach" ]]; then
    printf 'workload:\n  strategy: %s\n  progressive:\n    detach: true\n' "$1" > "$WORK/gitops/$DIR/values-strategy.yaml"
  else
    printf 'workload:\n  strategy: %s\n' "$1" > "$WORK/gitops/$DIR/values-strategy.yaml"
  fi
}
rev() { echo "verify-${RUN_ID}-$1"; }
sample_workload() { # 대조군: sample-app 워크로드(전략에 따라 Deployment 또는 Rollout)의 종류·세대·이미지
  local kind out
  for kind in deployments.apps rollouts.argoproj.io; do
    out="$(kctl "$CTX_TARGET" -n "$APP_NS" get "$kind" sample-app \
      -o jsonpath='{.kind}/{.metadata.name} generation={.metadata.generation} image={.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
    if [[ -n "$out" ]]; then echo "$out"; return; fi
  done
}

# ================================================================ 1. 전제
log "== 1. 전제: Argo Rollouts·플러그인·CRD·AppProject ($TARGET)"
# 대조군 기준: 같은 네임스페이스의 sample-app 은 전략(롤링·블루그린·카나리, 중단 포함)과 무관하게 끝날 때 그대로여야 한다
SAMPLE_BEFORE="$(sample_workload)"
log "     대조군 sample-app: ${SAMPLE_BEFORE:-없음}"
# 네임스페이스의 모든 Deployment 가 원하는 수만큼 Ready 이고 컨트롤러(argo-rollouts)가 있는지
ready="$(kctl "$CTX_TARGET" -n "$ROLLOUTS_NS" get deployments.apps -o json 2>/dev/null \
  | jq -r '[.items[] | {n: .metadata.name, ok: ((.status.readyReplicas // 0) >= (.spec.replicas // 1) and (.spec.replicas // 1) > 0)}]
           | "\(any(.[]; .n == "argo-rollouts")) \(all(.[]; .ok)) \(map(.n) | join(","))"' 2>/dev/null || true)"
if [[ "$ready" == "true true "* ]]; then pass "Rollouts 컨트롤러 Ready (${ready#true true })"; else fail "Rollouts 컨트롤러 Ready (${ready:-조회 실패})"; fi
plugins="$(kctl "$CTX_TARGET" -n "$ROLLOUTS_NS" get configmap argo-rollouts-config -o jsonpath='{.data.trafficRouterPlugins}' 2>/dev/null || true)"
want_sha="$(yq -r '.target_platform_addons_argo_rollouts_plugin.sha256' "$ROOT_DIR/ansible/roles/target_platform_addons/defaults/main.yml")"
if [[ "$plugins" == *"argoproj-labs/gatewayAPI"* && -n "$want_sha" && "$plugins" == *"$want_sha"* ]]; then
  pass "Gateway API 플러그인 설정 (sha256 ${want_sha:0:12} 고정값과 같음)"
else
  fail "Gateway API 플러그인 설정 (argo-rollouts-config trafficRouterPlugins: ${plugins:0:120})"
fi
expect "CRD rollouts.argoproj.io" "rollouts.argoproj.io" "$(kctl "$CTX_TARGET" get crd rollouts.argoproj.io -o jsonpath='{.metadata.name}' 2>/dev/null || true)"
kinds="$(kctl "$TELOS_CTX_MGMT" -n telos-argocd get appproject "$PROJECT" -o json 2>/dev/null \
  | jq -r '.spec.namespaceResourceWhitelist[] | "\(.group)/\(.kind)"' 2>/dev/null || true)"
if grep -qx 'argoproj.io/Rollout' <<<"$kinds"; then pass "AppProject $PROJECT 허용 kind argoproj.io/Rollout"; else fail "AppProject 허용 kind 에 Rollout 없음"; fi
if grep -qxE 'argoproj.io/(AnalysisTemplate|AnalysisRun|\*)' <<<"$kinds"; then fail "AppProject 가 AnalysisTemplate·AnalysisRun 을 허용"; else pass "AppProject 허용 목록에 AnalysisTemplate·AnalysisRun 없음 (대조군)"; fi
can() { kctl "$CTX_TARGET" auth can-i "$@" --as "$DEPLOYER" 2>/dev/null || true; }
expect "배포 계정 Rollout 쓰기 ($APP_NS)" "yes" "$(can create rollouts.argoproj.io -n "$APP_NS")"
expect "배포 계정 Rollout 쓰기 거부 (kube-system, 대조군)" "no" "$(can create rollouts.argoproj.io -n kube-system)"
# Argo CD 리소스 액션(resume, promote-full, abort)은 status 하위 리소스를 patch 한다 (2026-11-30 실측: 없으면 promote-full 403)
expect "배포 계정 Rollout status patch ($APP_NS)" "yes" "$(can patch rollouts.argoproj.io --subresource=status -n "$APP_NS")"

# ---------------------------------------------------------------- 포털 Argo CD 계정 자격 증명 (KV → 0600 파일)
log "== 포털 Argo CD 계정 자격 증명 (KV platform/portal/gitops-cd/*)"
pf_open OB "$TELOS_CTX_MGMT" telos-openbao svc/openbao 8200
openbao_token_header "$OB" "$WORK/ob.hdr"
for acct in read action; do
  json="$(curl -s -H @"$WORK/ob.hdr" "$OB/v1/kv/data/platform/portal/gitops-cd/$acct" || true)"
  id="$(jq -r '.data.data.clientId // empty' <<<"$json" 2>/dev/null || true)"
  sec="$(jq -r '.data.data.clientSecret // empty' <<<"$json" 2>/dev/null || true)"
  [[ -n "$id" && -n "$sec" ]] || die "KV platform/portal/gitops-cd/$acct 를 읽지 못했습니다"
  (umask 077; printf 'grant_type=client_credentials&client_id=%s&client_secret=%s' "$id" "$sec" > "$WORK/$acct.form")
done
unset json id sec
# 토큰을 다 읽었으니 바로 폐기한다 (AppRole 토큰은 30분, 이 검증은 그보다 길다)
openbao_token_revoke "$OB" "$WORK/ob.hdr"
rm -f "$WORK/ob.hdr"
cd_token action
expect "액션 계정 토큰 발급, Argo CD 조회 (대조군)" "200" "$(code -H @"$WORK/action.hdr" "$AC/api/v1/applications?projects=$PROJECT")"

# ================================================================ 2. 임시 Application (ApplicationSet 정책 그대로)
log "== 2. 임시 Application: live ApplicationSet $APPSET 의 0.5.0 정책을 그대로 쓴다"
appset="$(kctl "$TELOS_CTX_MGMT" -n telos-argocd get applicationset "$APPSET" -o json 2>/dev/null || true)"
[[ -n "$appset" ]] || die "ApplicationSet $APPSET 를 읽지 못했습니다"
patch_raw="$(jq -r '.spec.templatePatch // ""' <<<"$appset")"
if [[ "$patch_raw" == *'semverCompare ">=0.5.0" .chart.version'* ]]; then
  pass "templatePatch 조건은 차트 >=0.5.0 (임시 앱 차트 $CHART_VERSION 에 적용됨)"
else
  fail "templatePatch 조건이 예상과 다름"
fi
# templatePatch 의 Go 템플릿 줄({{ ... }})을 빼면 0.5.0 이상 앱에 덧붙는 YAML 이다
patch_json="$(sed '/{{/d' <<<"$patch_raw" | yq -o json '.' 2>/dev/null || true)"
APP_HOST=""; PREVIEW_HOST=""
app_json="$(jq -n --argjson as "$appset" --argjson p "${patch_json:-null}" \
  --arg name "$ARGO_APP" --arg app "$APP" --arg target "$TARGET" --arg ns "$APP_NS" --arg chart "$CHART_VERSION" \
  --arg branch "$BRANCH" --arg dir "$DIR" --arg run "$RUN_ID" '
  $as.spec.template.spec as $t |
  {
    apiVersion: "argoproj.io/v1alpha1", kind: "Application",
    metadata: { name: $name, namespace: "telos-argocd", finalizers: ["resources-finalizer.argocd.argoproj.io"],
                labels: { "telos.io/verify": "progressive", "telos.io/verify-run": $run } },
    spec: {
      project: $t.project,
      sources: [
        ($t.sources[0]
          | .targetRevision = $chart
          | .helm.releaseName = $app
          | .helm.valueFiles = ["$values/\($dir)/values.yaml", "$values/\($dir)/values-strategy.yaml", "$values/\($dir)/values-image.yaml"]
          | .helm.parameters |= map(if .name == "global.app" then .value = $app elif .name == "global.clusterId" then .value = $target else . end)),
        ($t.sources[1] | .targetRevision = $branch),
        { repoURL: $t.sources[1].repoURL, targetRevision: $branch, path: "\($dir)/extra" }
      ],
      destination: { name: $target, namespace: $ns },
      syncPolicy: ($t.syncPolicy | .syncOptions = $p.spec.syncPolicy.syncOptions),
      ignoreDifferences: $p.spec.ignoreDifferences
    }
  }' 2>/dev/null || true)"
[[ -n "$app_json" ]] || die "임시 Application 을 만들지 못했습니다 (ApplicationSet 모양이 예상과 다름)"
if [[ "$app_json" == *"{{"* ]]; then die "임시 Application 에 Go 템플릿이 남았습니다"; fi
expect "ignoreDifferences: HTTPRoute weight" ".spec.rules[].backendRefs[].weight" \
  "$(jq -r '[.spec.ignoreDifferences[]? | select(.kind == "HTTPRoute") | .jqPathExpressions[]][0] // empty' <<<"$app_json")"
expect "syncOptions (PruneLast, ApplyOutOfSyncOnly, RespectIgnoreDifferences 없음)" "ApplyOutOfSyncOnly=true,PruneLast=true" \
  "$(jq -r '.spec.syncPolicy.syncOptions // [] | sort | join(",")' <<<"$app_json")"
expect "자동 동기화 prune·selfHeal" "true/true" "$(jq -r '"\(.spec.syncPolicy.automated.prune)/\(.spec.syncPolicy.automated.selfHeal)"' <<<"$app_json")"
apps_domain="$(jq -r '.spec.sources[0].helm.parameters[] | select(.name == "global.appsDomain") | .value' <<<"$app_json")"
[[ -n "$apps_domain" ]] || die "global.appsDomain 을 ApplicationSet 에서 읽지 못했습니다"
APP_HOST="$APP.$TENANT.$apps_domain"
PREVIEW_HOST="$APP-preview.$TENANT.$apps_domain"
log "     주소: https://$APP_HOST, 미리보기 https://$PREVIEW_HOST"

# 임시 브랜치: 값 파일 3개(ApplicationSet valueFiles 와 같은 계층) + 무관한 변경용 ConfigMap
git clone -q "$GITOPS_REPO_HTTPS" "$WORK/gitops" || die "테넌트 저장소 clone 실패"
git -C "$WORK/gitops" checkout -q -b "$BRANCH"
mkdir -p "$WORK/gitops/$DIR/extra"
img_src="$WORK/gitops/apps/sample-app/envs/$TARGET/values-image.yaml"
[[ -f "$img_src" ]] || die "sample-app 배포 이미지 값이 없습니다: apps/sample-app/envs/$TARGET/values-image.yaml"
yq '{"image": .image}' "$img_src" > "$WORK/gitops/$DIR/values-image.yaml"
cat > "$WORK/gitops/$DIR/values.yaml" <<'EOF'
# verify-progressive 임시 앱 (scripts/verify-progressive.sh 가 만들고 브랜치째 지운다)
workload:
  type: service
  replicas: 1
resources:
  requests: { cpu: 100m, memory: 320Mi }
  limits: { memory: 512Mi }
route:
  enabled: true
  timeouts:
    request: 30s
pdb:
  enabled: false
observability:
  otel:
    enabled: false
env:
  JAVA_TOOL_OPTIONS: "-XX:MaxRAMPercentage=75"
  SPRING_PROFILES_ACTIVE: alpha
  TELOS_SOURCE_SHA: ""
EOF
cat > "$WORK/gitops/$DIR/extra/cm.yaml" <<EOF
apiVersion: v1
kind: ConfigMap
metadata: { name: $APP-extra }
data: { marker: "0" }
EOF
set_marker "$(rev r0)"
set_strategy RollingUpdate
git_push "롤링 r0"

printf '%s' "$app_json" | kctl "$TELOS_CTX_MGMT" apply -f - >/dev/null || die "임시 Application 생성 실패"
check_app "롤링 r0 배포" "$LAST_SHA" Healthy || die "임시 앱이 배포되지 않아 멈춘다"
if wait_for 60 deployment_only; then pass "롤링: Deployment 만 있음"; else fail "롤링: Deployment/Rollout 상태가 예상과 다름 (60초 대기)"; fi
host_serves "운영 주소 응답 r0" "$APP_HOST" "$(rev r0)"
# 차트 0.6.0: 롤링에서도 카나리와 같은 HTTPRoute 모양이다. 카나리 전환이 HTTPRoute 적용을 기다리지 않는다 (실측 16)
expect "롤링 HTTPRoute 모양 (두 backendRef, canary weight 0)" "$APP:100,$APP-canary:0" "$(route_shape)"
if exists services "$APP-canary"; then pass "롤링: $APP-canary Service 있음 (차트 0.6.0)"; else fail "롤링: $APP-canary Service 없음 (차트 $CHART_VERSION)"; fi

# ================================================================ 3. 롤링 → 블루그린
if [[ "$SCENARIO" != "canary-switch" && "$SCENARIO" != "abort-detach" ]]; then
log "== 3. 롤링 → 블루그린 (한 번에, PruneLast)"
probe_start "$APP_HOST"
set_strategy BlueGreen
git_push "블루그린 전환"
# Deployment 가 지워지는 시점에 Rollout 이 이미 Healthy 였는지 본다 (PruneLast, 실측 7)
seen_healthy=0; deadline=$((SECONDS + SYNC_WAIT_SEC)); next=0
while (( SECONDS < deadline )); do
  if (( SECONDS >= next )); then refresh; next=$((SECONDS + 30)); fi
  if ro_phase_is Healthy; then seen_healthy=1; fi
  if ! exists deployments.apps "$APP"; then break; fi
  sleep 2
done
if exists deployments.apps "$APP"; then fail "Deployment 가 정리되지 않음"
elif (( seen_healthy == 1 )); then pass "Deployment 는 Rollout Healthy 뒤에 정리됨 (PruneLast)"
else fail "Deployment 가 Rollout Healthy 전에 지워짐"; fi
check_app "블루그린 전환" "$LAST_SHA" Healthy || true
expect "블루그린 첫 리비전 Rollout" "Healthy" "$(ro '{.status.phase}')"
probe_stop_check "롤링 → 블루그린"

set_marker "$(rev r1)"
git_push "블루그린 새 리비전 r1"
probe_start "$APP_HOST"
if wait_for "$ROLL_WAIT_SEC" ro_phase_is Paused; then pass "블루그린 새 리비전 전환 대기 (Paused)"; else fail "블루그린 Paused 아님 ($(ro '{.status.phase}'))"; fi
check_app "블루그린 전환 대기" "$LAST_SHA" Suspended || true
host_serves "미리보기 주소가 새 리비전" "$PREVIEW_HOST" "$(rev r1)"
expect "운영 주소는 이전 리비전 유지" "$(rev r0)" "$(version_of "$APP_HOST")"
expect "액션 계정 promote-full (전환)" "200" "$(rollout_action action promote-full)"
if wait_for "$ROLL_WAIT_SEC" ro_phase_is Healthy; then pass "전환 뒤 Rollout Healthy"; else fail "전환 뒤 Rollout $(ro '{.status.phase}')"; fi
host_serves "운영 주소가 새 리비전" "$APP_HOST" "$(rev r1)"
check_app "블루그린 전환 완료" "$LAST_SHA" Healthy || true
if [[ -n "$(svc_selector_hash "$APP")" ]]; then pass "active Service selector 에 해시 (Rollouts 관리)"; else fail "active Service selector 에 해시 없음"; fi
probe_stop_check "블루그린 새 리비전·전환"

# ================================================================ 점진 → 롤링 두 단계 (블루그린·카나리 공통)
other_rs_up() { # stableRS 해시 → Rollout 소유 ReplicaSet 중 stable 밖이고 spec.replicas > 0 인 이름 (포털 사전조건과 같은 판정)
  kctl "$CTX_TARGET" -n "$APP_NS" get replicasets.apps -o json 2>/dev/null \
    | jq -r --arg ro "$APP" --arg stable "$APP-$1" '.items[]
        | select(any(.metadata.ownerReferences[]?; .kind == "Rollout" and .name == $ro))
        | select((.spec.replicas // 0) > 0 and .metadata.name != $stable) | .metadata.name' 2>/dev/null || true
}
only_stable_rs() { [[ -z "$(other_rs_up "$1")" ]]; }
detach_to_rolling() { # 전략 이름
  local strategy="$1" hash0 rs0 stable_rs
  # 포털은 이전 리비전 Pod 정리(약 30초)가 끝나기 전에는 detach 를 거부한다 (ADR 0035 실측 21). 같은 조건을 기다린다
  stable_rs="$(ro '{.status.stableRS}')"
  if wait_for 120 only_stable_rs "$stable_rs"; then
    pass "$strategy detach 전 이전 리비전 정리 끝 (stable $stable_rs 만 replicas > 0)"
  else
    fail "$strategy detach 전 이전 리비전 정리 안 됨: $(other_rs_up "$stable_rs" | tr '\n' ' ')"
  fi
  probe_start "$APP_HOST"
  hash0="$(ro '{.status.currentPodHash}')"; rs0="$(rs_count)"
  ep_sampler_start "$strategy-detach"
  set_strategy "$strategy" detach
  git_push "$strategy → 롤링 1단계 (detach)"
  check_app "$strategy detach" "$LAST_SHA" Healthy || true
  sleep 10
  if [[ -n "$hash0" && "$(ro '{.status.currentPodHash}')" == "$hash0" && "$(rs_count)" -le "$rs0" ]]; then
    pass "$strategy detach: 새 롤아웃 없음 (currentPodHash $hash0, ReplicaSet $rs0 → $(rs_count))"
  else
    fail "$strategy detach: currentPodHash $hash0 → $(ro '{.status.currentPodHash}'), ReplicaSet $rs0 → $(rs_count)"
  fi
  no_hash() { [[ -z "$(svc_selector_hash "$APP")" ]]; }
  if wait_for 120 no_hash; then pass "$strategy detach: Service selector 에 rollouts-pod-template-hash 없음"; else fail "$strategy detach: selector 해시 남음 ($(svc_selector_hash "$APP"))"; fi
  # <app>-canary 해시가 남아도 weight 0 이라 판정하지 않는다 (차트 0.6.0 service.yaml 주석). Rollouts 가 거두는지 기록만 한다
  log "     참고: $APP-canary selector 해시 '$(svc_selector_hash "$APP-canary")' (비면 Rollouts 가 거둠)"
  ep_sampler_stop_check "$strategy detach" "$strategy-detach" "$hash0"
  set_strategy RollingUpdate
  git_push "$strategy → 롤링 2단계"
  check_app "롤링 복귀" "$LAST_SHA" Healthy || true
  if wait_for 60 deployment_only; then pass "롤링 복귀: Deployment 만 남음"; else fail "롤링 복귀: Deployment/Rollout 상태가 예상과 다름 (60초 대기)"; fi
  expect "$strategy → 롤링: HTTPRoute 모양 유지 (두 backendRef, canary weight 0)" "$APP:100,$APP-canary:0" "$(route_shape)"
  if exists services "$APP-canary"; then pass "$strategy → 롤링: $APP-canary Service 유지"; else fail "$strategy → 롤링: $APP-canary Service 없음"; fi
  probe_stop_check "$strategy → 롤링 두 단계"
}

log "== 4. 블루그린 → 롤링 (두 단계)"
detach_to_rolling BlueGreen
if exists services "$APP-preview" || exists httproutes.gateway.networking.k8s.io "$APP-preview"; then fail "미리보기 Service·라우트가 남음"; else pass "미리보기 Service·라우트 정리됨"; fi
fi

# ================================================================ 5. 롤링 → 카나리
log "== 5. 롤링 → 카나리"
probe_start "$APP_HOST"
set_strategy Canary
git_push "카나리 전환"
# 카나리 전환 완료 = Rollout Healthy + Deployment 정리. Application 의 Synced/Healthy 만으로는 판정하지 않는다:
# 실측 14·16 에서 커밋 직후 이전 리비전 manifest 로 비교한 결과로 Synced/Healthy 가 먼저 보였다. 차트 0.5.0 은 그 뒤 동기화가
# HTTPRoute(canary backendRef 추가)를 건너뛴 채 Rollout Healthy 를 기다리며 멈췄다. 0.6.0 은 HTTPRoute 가 이미 두 backendRef 라 멈추지 않는다
canary_switched() { ro_phase_is Healthy && ! exists deployments.apps "$APP"; }
if wait_for "$STALL_WAIT_SEC" canary_switched; then
  pass "카나리 전환 동기화 멈춤 없음 (Rollout Healthy, Deployment 정리)"
else
  stall_dump
  fail "카나리 전환 동기화 멈춤 (실측 14·16): HTTPRoute '$(route_shape)', Rollout $(ro '{.status.phase}'), 동기화 $(argo '{.status.operationState.phase}'). 진단: $STALL_DIR"
  if [[ "$STALL_RECOVER" == "true" ]]; then
    log "     복구: 멈춘 동기화를 끝내고 새 자동 동기화를 기다린다 (design.md §4.5 Runbook, 뒤 항목 연쇄 실패를 막는다)"
    kctl "$TELOS_CTX_MGMT" -n telos-argocd patch application "$ARGO_APP" --type merge -p '{"status":{"operationState":{"phase":"Terminating"}}}' >/dev/null 2>&1 || true
    refresh hard
    if wait_for "$STALL_WAIT_SEC" canary_switched; then log "     복구됨"; else log "     복구 안 됨"; fi
  fi
fi
check_app "카나리 전환" "$LAST_SHA" Healthy || true
expect "HTTPRoute weight stable/canary" "100/0" "$(route_weight "$APP")/$(route_weight "$APP-canary")"
probe_stop_check "롤링 → 카나리"

# ================================================================ R. 중단 직후 detach (abort-detach 시나리오)
ad_paused() { ro_phase_is Paused && [[ "$(ro '{.status.canary.weights.canary.weight}')" == "20" ]]; }
ad_aborted() { [[ "$(ro '{.status.abort}')" == "true" && "$(ro '{.status.phase}')" == "Degraded" ]]; }
ad_weights_back() { [[ "$(route_weight "$APP")/$(route_weight "$APP-canary")" == "100/0" ]]; }
r3_pods() { kctl "$CTX_TARGET" -n "$APP_NS" get pods -l "rollouts-pod-template-hash=${r3_hash:-none}" -o name 2>/dev/null | grep -c . || true; }
r3_gone() { [[ "$(r3_pods)" == "0" ]]; }
if [[ "$SCENARIO" == "abort-detach" ]]; then
  log "== R. 중단 직후 되돌리기 + detach (가설 1: 정리 지연 중인 중단 Pod 가 운영 Service 에 들어오는가)"
  stable_hash="$(ro '{.status.stableRS}')"
  set_marker "$(rev r3)"
  git_push "카나리 새 리비전 r3 (중단 대상)"
  if wait_for "$ROLL_WAIT_SEC" ad_paused; then pass "r3 카나리 20% 정지"; else fail "r3 정지 아님 ($(ro '{.status.phase}'))"; fi
  r3_hash="$(ro '{.status.currentPodHash}')"
  expect "액션 계정 abort (중단)" "200" "$(rollout_action action abort)"
  if wait_for "$ROLL_WAIT_SEC" ad_aborted; then pass "중단: Rollout abort, Degraded"; else fail "중단 상태 abort=$(ro '{.status.abort}') phase=$(ro '{.status.phase}')"; fi
  abort_at=$SECONDS
  if wait_for 120 ad_weights_back; then pass "중단 뒤 HTTPRoute 100/0"; else fail "중단 뒤 weight $(route_weight "$APP")/$(route_weight "$APP-canary")"; fi
  # 여기부터의 r3 응답·r3 엔드포인트는 모두 누수다 (라우트가 이미 stable 100)
  probe_start "$APP_HOST"
  ep_sampler_start "abort-detach"
  git -C "$WORK/gitops" revert --no-commit HEAD >/dev/null
  set_strategy Canary detach
  git_push "중단 직후 되돌리기 + detach (한 커밋)"
  log "     중단 확인 → push $((SECONDS - abort_at))초 (r3 정리 지연 30초 안이어야 재현 조건이 선다)"
  log "     push 직후 r3($r3_hash) Pod $(r3_pods) 개"
  check_app "중단 직후 되돌리기 + detach" "$LAST_SHA" Healthy || true
  if wait_for 180 r3_gone; then log "     r3 Pod 정리됨 (중단 확인 뒤 $((SECONDS - abort_at))초)"; else log "     r3 Pod 180초 안에 정리 안 됨"; fi
  sleep 10
  ep_sampler_stop_check "중단 직후 detach" "abort-detach" "$stable_hash"
  set_strategy RollingUpdate
  git_push "롤링 2단계"
  check_app "롤링 복귀" "$LAST_SHA" Healthy || true
  if wait_for 60 deployment_only; then pass "롤링 복귀: Deployment 만 남음"; else fail "롤링 복귀: Deployment/Rollout 상태가 예상과 다름 (60초 대기)"; fi
  probe_stop_check "중단 직후 detach → 롤링"
  r3_seen="$(awk -v r="$(rev r3)" '$3 == r' "$WORK/probe.log" | grep -c . || true)"
  expect "중단 뒤 r3 응답 없음 (누수)" "0" "${r3_seen:-0}"
  finish; exit 0
fi
if [[ "$SCENARIO" != "all" ]]; then finish; exit 0; fi

probe_start "$APP_HOST"
set_marker "$(rev r2)"
git_push "카나리 새 리비전 r2"
paused_at() { ro_phase_is Paused && [[ "$(ro '{.status.canary.weights.canary.weight}')" == "$1" ]]; }
if wait_for "$ROLL_WAIT_SEC" paused_at 20; then pass "카나리 20% 에서 정지"; else fail "카나리 정지 아님 ($(ro '{.status.phase}'), weight $(ro '{.status.canary.weights.canary.weight}'))"; fi
check_app "카나리 정지" "$LAST_SHA" Suspended || true
expect "Rollout 비율 = HTTPRoute canary weight" "20" "$(route_weight "$APP-canary")"
n2="$(sample_count "$APP_HOST" 60 "$(rev r2)")"
if (( n2 >= 3 && n2 <= 30 )); then pass "실제 분배: 60건 중 새 리비전 $n2 건 (20% 근처)"; else fail "실제 분배: 60건 중 새 리비전 $n2 건"; fi

log "== 6. 권한 (실제 Rollout 대상)"
expect "액션 계정 restart 거부" "403" "$(rollout_action action restart)"
expect "액션 계정 플랫폼 앱(argocd) Rollout 액션 거부" "403" "$(rollout_action action resume argocd telos-argocd)"
ac_ensure; cd_token read
expect "조회 계정 Rollout 리소스 조회 (대조군)" "200" \
  "$(code -H @"$WORK/read.hdr" "$AC/api/v1/applications/$ARGO_APP/resource?namespace=$APP_NS&resourceName=$APP&version=v1alpha1&kind=Rollout&group=argoproj.io")"
expect "조회 계정 resume 거부" "403" "$(rollout_action read resume)"
expect "권한 거부 뒤 Rollout 그대로 (정지 20%)" "Paused/20" "$(ro '{.status.phase}')/$(ro '{.status.canary.weights.canary.weight}')"

log "== 5-1. 정지 중 무관한 Git 변경 (ignoreDifferences + ApplyOutOfSyncOnly)"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: { name: %s-extra }\ndata: { marker: "1" }\n' "$APP" > "$WORK/gitops/$DIR/extra/cm.yaml"
git_push "무관한 변경 (ConfigMap)"
check_app "무관한 변경 동기화" "$LAST_SHA" Suspended || true
expect "무관한 변경이 클러스터에 반영 (대조군)" "1" "$(kctl "$CTX_TARGET" -n "$APP_NS" get configmap "$APP-extra" -o jsonpath='{.data.marker}' 2>/dev/null || true)"
expect "무관한 동기화 뒤 HTTPRoute canary weight 유지" "20" "$(route_weight "$APP-canary")"
flaps=0
for _ in $(seq 1 20); do [[ "$(argo '{.status.sync.status}')" == "Synced" ]] || flaps=$((flaps + 1)); sleep 3; done
expect "정지 중 60초 동안 OutOfSync 관찰 횟수" "0" "$flaps"
expect "정지 중 weight 유지" "20/20" "$(ro '{.status.canary.weights.canary.weight}')/$(route_weight "$APP-canary")"

log "== 5-2. 정지 중 라우트 규칙 변경 반영 (실측 11·12)"
yq -i '.route.timeouts.request = "45s"' "$WORK/gitops/$DIR/values.yaml"
git_push "라우트 timeout 45s"
check_app "라우트 규칙 변경 동기화" "$LAST_SHA" Suspended || true
expect "HTTPRoute timeout 반영" "45s" "$(kctl "$CTX_TARGET" -n "$APP_NS" get httproutes.gateway.networking.k8s.io "$APP" -o jsonpath='{.spec.rules[0].timeouts.request}' 2>/dev/null || true)"
# 알려진 한계 (ADR 0035 실측 12): 이 적용이 weight 를 Git 값(0)으로 되돌린다. 포털 trafficMismatch 가 알린다. 판정하지 않고 기록만 한다
log "     참고: 라우트 규칙 적용 뒤 canary weight $(route_weight "$APP-canary") (Rollout $(ro '{.status.canary.weights.canary.weight}'), 0 이면 실측 12 의 알려진 한계)"

expect "액션 계정 resume (다음 단계)" "200" "$(rollout_action action resume)"
if wait_for "$ROLL_WAIT_SEC" paused_at 50; then pass "resume 뒤 50% 정지"; else fail "resume 뒤 상태 ($(ro '{.status.phase}'), weight $(ro '{.status.canary.weights.canary.weight}'))"; fi
expect "50% 단계 Rollout 비율 = HTTPRoute weight" "50" "$(route_weight "$APP-canary")"
expect "액션 계정 promote-full (끝까지)" "200" "$(rollout_action action promote-full)"
if wait_for "$ROLL_WAIT_SEC" ro_phase_is Healthy; then pass "promote-full 뒤 Rollout Healthy"; else fail "promote-full 뒤 $(ro '{.status.phase}')"; fi
weights_full() { [[ "$(route_weight "$APP")/$(route_weight "$APP-canary")" == "100/0" ]]; }
if wait_for 120 weights_full; then pass "100% 승격: HTTPRoute 100/0, stable 이 새 리비전"; else fail "승격 뒤 weight $(route_weight "$APP")/$(route_weight "$APP-canary")"; fi
host_serves "운영 주소가 카나리 리비전" "$APP_HOST" "$(rev r2)"
check_app "카나리 완료" "$LAST_SHA" Healthy || true
probe_stop_check "카나리 정지·진행·승격"

# ================================================================ 6. 중단
log "== 7. 중단 (abort) 과 Git 되돌리기"
set_marker "$(rev r3)"
git_push "카나리 새 리비전 r3 (중단 대상)"
if wait_for "$ROLL_WAIT_SEC" paused_at 20; then pass "r3 카나리 20% 정지"; else fail "r3 정지 아님 ($(ro '{.status.phase}'))"; fi
r3_sha="$LAST_SHA"
expect "액션 계정 abort (중단)" "200" "$(rollout_action action abort)"
aborted() { [[ "$(ro '{.status.abort}')" == "true" && "$(ro '{.status.phase}')" == "Degraded" ]]; }
if wait_for "$ROLL_WAIT_SEC" aborted; then pass "중단: Rollout abort, Degraded"; else fail "중단 상태 abort=$(ro '{.status.abort}') phase=$(ro '{.status.phase}')"; fi
weights_back() { [[ "$(route_weight "$APP")/$(route_weight "$APP-canary")" == "100/0" ]]; }
if wait_for 120 weights_back; then pass "중단 뒤 HTTPRoute 100/0"; else fail "중단 뒤 weight $(route_weight "$APP")/$(route_weight "$APP-canary")"; fi
check_app "중단" "$r3_sha" Degraded || true
expect "중단 뒤 20건 모두 stable(r2)" "20" "$(sample_count "$APP_HOST" 20 "$(rev r2)")"
git -C "$WORK/gitops" -c user.name=telos-verify -c user.email=verify@telos.invalid revert --no-edit HEAD >/dev/null
git -C "$WORK/gitops" push -q origin "$BRANCH" || die "revert push 실패"
LAST_SHA="$(git -C "$WORK/gitops" rev-parse HEAD)"
log "     커밋 ${LAST_SHA:0:12}: Git 되돌리기 (r3 revert)"
check_app "Git 되돌리기" "$LAST_SHA" Healthy || true
if ro_phase_is Healthy && [[ "$(ro '{.status.abort}')" != "true" ]]; then pass "되돌리기 뒤 Rollout Healthy, 중단 해제"; else fail "되돌리기 뒤 $(ro '{.status.phase}') abort=$(ro '{.status.abort}')"; fi

# ================================================================ 7. 카나리 → 롤링
log "== 8. 카나리 → 롤링 (두 단계)"
detach_to_rolling Canary
expect "롤링 복귀 뒤 응답 r2" "$(rev r2)" "$(version_of "$APP_HOST")"
finish
