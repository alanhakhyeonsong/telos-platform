#!/usr/bin/env bash
# 4단계 완료 기준 검증 (design.md §7.1, §3.3.2, §3.4, §4.4, ADR 0012·0013·0014).
#   1. 대상 클러스터 등록 범위: Argo CD 계정은 앱 네임스페이스의 표준 차트 kind 만 쓸 수 있다 (대조군 포함)
#   2. AppProject tenant-<tenant>: 다른 네임스페이스·다른 저장소·차트 밖 kind 는 거부, 허용 kind 는 동기화 (대조군)
#   3. 소스 변경 한 건 -> CI -> 게시(배포 태그, values-image.yaml 커밋) -> Argo CD 자동 동기화 -> Alpha 응답이 새 SHA
#   4. Git revert 한 건 -> Alpha 가 이전 digest 와 이전 SHA 로 돌아간다
# 부수 효과: telos-sample-app main 에 빈 커밋 하나, 테넌트 저장소에 봇 커밋과 revert 커밋이 남는다(배포 이력).
# 시험용 브랜치·Application 은 trap 으로 지운다. 약 15분.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd curl ""
require_cmd yq "brew install yq"
require_cmd git ""
guard_kubeconfig

readonly TENANT="team-sample"
readonly APP="sample-app"
readonly TARGET="alpha"
readonly APP_NS="app-${TENANT}-${APP}"
readonly ARGO_APP="${TENANT}-${APP}-${TARGET}"
readonly PROJECT="tenant-${TENANT}"
readonly SOURCE_REPO="https://github.com/alanhakhyeonsong/telos-sample-app.git"
readonly GITOPS_REPO_HTTPS="https://github.com/alanhakhyeonsong/telos-gitops-${TENANT}.git"
readonly GITOPS_REPO_SSH="git@github.com:alanhakhyeonsong/telos-gitops-${TENANT}.git"
readonly APP_HOST="${APP}.${TENANT}.apps.${TELOS_DOMAIN}"
readonly JENKINS_HOST="jenkins.ops.${TELOS_DOMAIN}"
readonly REGISTRY="harbor.${TELOS_DOMAIN}"
# 프로필 신뢰 CA (profile-ca 면 프로필 CA, acme-dnsplus 면 Let's Encrypt 루트)
CA_FILE="$(trust_ca_file)"; readonly CA_FILE
# multibranch Job 의 main 브랜치 Job (ADR 0016)
readonly JOB_PATH="job/${TENANT}/job/${APP}/job/main"
readonly VERIFY_BRANCH="telos-verify/project-boundary"
readonly DEPLOYER="system:serviceaccount:telos-argocd:argocd-deployer"
readonly BUILD_WAIT_SEC=1500
readonly SYNC_WAIT_SEC=420

passed=0
failed=0
pass() { log "PASS $*"; passed=$((passed + 1)); }
fail() { log "FAIL $*"; failed=$((failed + 1)); }

workdir="$(mktemp -d "$TELOS_STATE_DIR/verify4.XXXXXX")"
cleanup() {
  pf_close_all
  kctl "$TELOS_CTX_MGMT" -n telos-argocd delete application verify-allowed verify-forbidden verify-cluster verify-other-ns verify-other-repo \
    --ignore-not-found --wait=false >/dev/null 2>&1 || true
  if [[ -d "$workdir/gitops" ]]; then
    git -C "$workdir/gitops" push -q origin --delete "$VERIFY_BRANCH" >/dev/null 2>&1 || true
  fi
  rm -rf "$workdir"
}
trap cleanup EXIT

curl_conf() { # 파일 사용자 비밀번호
  (umask 077; {
    printf 'user = "%s:%s"\ncacert = "%s"\n' "$2" "$3" "$CA_FILE"
    printf 'resolve = "%s:443:127.0.0.1"\n' "$REGISTRY" "$JENKINS_HOST" "$APP_HOST"
  } > "$1")
}
curl_conf "$workdir/jenkins.conf" admin "$(tr -d '\n' < "$TELOS_STATE_DIR/secrets/jenkins-admin")"
curl_conf "$workdir/harbor.conf" admin "$(tr -d '\n' < "$TELOS_STATE_DIR/secrets/harbor-admin")"
jcurl() { curl -s -K "$workdir/jenkins.conf" -b "$workdir/cookies" -c "$workdir/cookies" "$@"; }
hcurl() { curl -s -K "$workdir/harbor.conf" "$@"; }
# 관리 API 는 port-forward 로 클러스터 안 Service 에 붙는다. ops Gateway 는 브라우저 전용 앞단 SSO 다 (5-3c, design.md §6.1.1)
pf_open JENKINS_URL "$TELOS_CTX_MGMT" telos-jenkins svc/jenkins 8080
pf_open HARBOR_URL "$TELOS_CTX_MGMT" telos-harbor svc/harbor-core 80
HARBOR_API="$HARBOR_URL/api/v2.0"
app_version() { # 앱 /version 의 sourceSha (엣지 -> alpha Gateway -> 테넌트 리스너)
  curl -s --max-time 10 --cacert "$CA_FILE" --resolve "$APP_HOST:443:127.0.0.1" "https://$APP_HOST/version" \
    | yq -p json -r '.sourceSha' 2>/dev/null || true
}
argo() { kctl "$TELOS_CTX_MGMT" -n telos-argocd get application "$1" -o jsonpath="$2" 2>/dev/null || true; }
can() { kctl "$TELOS_CTX_ALPHA" auth can-i "$@" --as "$DEPLOYER" 2>/dev/null || true; }

# ---------------------------------------------------------------- 1. 등록 범위
verify_registration() {
  log "== 1. 대상 클러스터 등록 범위 (design.md §3.3.2)"
  local ns cr
  ns="$(kctl "$TELOS_CTX_MGMT" -n telos-argocd get secret "cluster-$TARGET" -o jsonpath='{.data.namespaces}' 2>/dev/null | base64 -d || true)"
  cr="$(kctl "$TELOS_CTX_MGMT" -n telos-argocd get secret "cluster-$TARGET" -o jsonpath='{.data.clusterResources}' 2>/dev/null | base64 -d || true)"
  if [[ ",$ns," == *",$APP_NS,"* && "$cr" == "false" ]]; then
    pass "Argo CD 클러스터 $TARGET 감시 범위: $ns, 클러스터 범위 리소스 끔"
  else
    fail "클러스터 Secret namespaces='$ns' clusterResources='$cr'"
  fi
  local q
  for q in "create deployments.apps -n $APP_NS" "create httproutes.gateway.networking.k8s.io -n $APP_NS"; do
    # shellcheck disable=SC2086
    if [[ "$(can $q)" == "yes" ]]; then pass "배포 계정 허용: $q (대조군)"; else fail "배포 계정이 못 함: $q"; fi
  done
  for q in "create namespaces" "create clusterrolebindings" "create networkpolicies.networking.k8s.io -n $APP_NS" \
           "create rolebindings.rbac.authorization.k8s.io -n $APP_NS" "create resourcequotas -n $APP_NS" \
           "create deployments.apps -n kube-system" "list secrets -n kube-system"; do
    # shellcheck disable=SC2086
    if [[ "$(can $q)" == "no" ]]; then pass "배포 계정 거부: $q"; else fail "배포 계정이 할 수 있음: $q"; fi
  done
}

# ---------------------------------------------------------------- 2. AppProject 경계
test_app() { # 이름 저장소 리비전 경로 네임스페이스
  kctl "$TELOS_CTX_MGMT" apply -f - >/dev/null <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: $1
  namespace: telos-argocd
  finalizers: [resources-finalizer.argocd.argoproj.io]
spec:
  project: $PROJECT
  source: { repoURL: "$2", targetRevision: "$3", path: "$4" }
  destination: { name: $TARGET, namespace: "$5" }
  syncPolicy: { automated: { prune: true } }
EOF
}
wait_app_message() { # 이름 → 조건·작업 메시지 (최대 120초)
  local deadline=$((SECONDS + 120)) msg=""
  while (( SECONDS < deadline )); do
    msg="$(argo "$1" '{range .status.conditions[*]}{.message}{" "}{end}{.status.operationState.message}')"
    [[ -n "$msg" ]] && { echo "$msg"; return; }
    sleep 5
  done
  echo ""
}
verify_project() {
  log "== 2. AppProject $PROJECT 경계 (design.md §3.4, ADR 0014)"
  git clone -q "$GITOPS_REPO_HTTPS" "$workdir/gitops" || { fail "테넌트 저장소 clone 실패"; return; }
  local g="$workdir/gitops"
  git -C "$g" checkout -q -b "$VERIFY_BRANCH"
  mkdir -p "$g/telos-verify/allowed" "$g/telos-verify/forbidden" "$g/telos-verify/cluster"
  cat > "$g/telos-verify/allowed/cm.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata: { name: telos-verify-allowed }
data: { purpose: "verify-stage4 대조군" }
EOF
  cat > "$g/telos-verify/forbidden/np.yaml" <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: telos-verify-allow-all }
spec: { podSelector: {}, ingress: [{}] }
EOF
  cat > "$g/telos-verify/cluster/cr.yaml" <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: telos-verify-escalate }
rules: [{ apiGroups: ["*"], resources: ["*"], verbs: ["*"] }]
EOF
  git -C "$g" add -A && git -C "$g" -c user.name=telos-verify -c user.email=verify@telos.invalid commit -q -m "verify-stage4: 프로젝트 경계 시험 (자동 삭제)"
  git -C "$g" push -q origin "$VERIFY_BRANCH" || { fail "시험 브랜치 push 실패"; return; }

  test_app verify-allowed "$GITOPS_REPO_SSH" "$VERIFY_BRANCH" telos-verify/allowed "$APP_NS"
  test_app verify-forbidden "$GITOPS_REPO_SSH" "$VERIFY_BRANCH" telos-verify/forbidden "$APP_NS"
  test_app verify-cluster "$GITOPS_REPO_SSH" "$VERIFY_BRANCH" telos-verify/cluster "$APP_NS"
  test_app verify-other-ns "$GITOPS_REPO_SSH" "$VERIFY_BRANCH" telos-verify/allowed kube-system
  test_app verify-other-repo "git@github.com:alanhakhyeonsong/telos-gitops.git" main tenants "$APP_NS"

  local deadline=$((SECONDS + 180)) st=""
  while (( SECONDS < deadline )); do
    st="$(argo verify-allowed '{.status.sync.status}')"
    [[ "$st" == "Synced" ]] && break
    sleep 5
  done
  if [[ "$st" == "Synced" ]] && kctl "$TELOS_CTX_ALPHA" -n "$APP_NS" get configmap telos-verify-allowed >/dev/null 2>&1; then
    pass "허용 kind(ConfigMap)는 동기화됨 (대조군)"
  else
    fail "허용 kind 동기화 안 됨 (sync=$st)"
  fi
  local msg
  msg="$(wait_app_message verify-forbidden)"
  if [[ "$msg" == *"not permitted"* ]] && ! kctl "$TELOS_CTX_ALPHA" -n "$APP_NS" get networkpolicy telos-verify-allow-all >/dev/null 2>&1; then
    pass "차트 밖 kind(NetworkPolicy) 거부 (AppProject 허용 목록), 생성되지 않음"
  else
    fail "차트 밖 kind 거부 확인 실패: ${msg:0:160}"
  fi
  # 클러스터 범위는 AppProject 보다 앞에서 막힌다: 감시 범위가 네임스페이스뿐이라 Argo CD 가 다루지 못한다 (§3.3.2)
  msg="$(wait_app_message verify-cluster)"
  if [[ "$msg" == *"not permitted"* || "$msg" == *"namespaced mode"* ]] && ! kctl "$TELOS_CTX_ALPHA" get clusterrole telos-verify-escalate >/dev/null 2>&1; then
    pass "클러스터 범위(ClusterRole) 거부, 생성되지 않음"
  else
    fail "클러스터 범위 거부 확인 실패: ${msg:0:160}"
  fi
  msg="$(wait_app_message verify-other-ns)"
  if [[ "$msg" == *"not permitted"* || "$msg" == *"allowed destinations"* ]]; then pass "다른 네임스페이스(kube-system) 대상 거부"; else fail "다른 네임스페이스 대상: ${msg:0:160}"; fi
  msg="$(wait_app_message verify-other-repo)"
  if [[ "$msg" == *"not permitted"* ]]; then pass "허용 밖 저장소(telos-gitops) 거부"; else fail "허용 밖 저장소: ${msg:0:160}"; fi
}

# ---------------------------------------------------------------- 3. 소스 변경 -> 배포
NEW_SHA=""; OLD_SHA=""; OLD_DIGEST=""; DIGEST=""; GITOPS_COMMIT=""
prepare_jenkins() {
  local crumb
  crumb="$(jcurl "$JENKINS_URL/crumbIssuer/api/json" | yq -p json -r '.crumbRequestField + ":" + .crumb' 2>/dev/null || true)"
  [[ "$crumb" == *:* ]] || die "Jenkins crumb 조회 실패"
  echo "header = \"$crumb\"" >> "$workdir/jenkins.conf"
}
build_result() {
  local deadline=$((SECONDS + BUILD_WAIT_SEC)) json building
  while (( SECONDS < deadline )); do
    json="$(jcurl "$JENKINS_URL/$JOB_PATH/$1/api/json" || true)"
    building="$(yq -p json -r '.building' <<<"${json:-{\}}" 2>/dev/null || echo none)"
    [[ "$building" == "false" ]] && { yq -p json -r '.result' <<<"$json"; return; }
    sleep 10
  done
  echo TIMEOUT
}
wait_deployed() { # gitops 커밋 → Synced·Healthy 이고 그 리비전일 때까지
  local deadline=$((SECONDS + SYNC_WAIT_SEC)) revs st
  while (( SECONDS < deadline )); do
    revs="$(argo "$ARGO_APP" '{.status.sync.revisions}')"
    st="$(argo "$ARGO_APP" '{.status.sync.status}/{.status.health.status}')"
    [[ "$revs" == *"$1"* && "$st" == "Synced/Healthy" ]] && return 0
    sleep 5
  done
  return 1
}
wait_version() { # 기대 SHA (최대 180초)
  local deadline=$((SECONDS + 180)) v=""
  while (( SECONDS < deadline )); do
    v="$(app_version)"
    [[ "$v" == "$1" ]] && { echo "$v"; return 0; }
    sleep 5
  done
  echo "${v:-응답 없음}"
  return 1
}
wait_pod_digest() { # 기대 digest. 롤링 업데이트가 끝나 실행 Pod 가 그 digest 하나일 때까지 (최대 180초)
  local deadline=$((SECONDS + 180)) d=""
  while (( SECONDS < deadline )); do
    d="$(pod_digest)"
    [[ "$d" == "$1" ]] && return 0
    sleep 5
  done
  return 1
}
pod_digest() {
  kctl "$TELOS_CTX_ALPHA" -n "$APP_NS" get pods -l "app.kubernetes.io/name=$APP" \
    -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.status.containerStatuses[0].imageID}{"\n"}{end}' 2>/dev/null \
    | sed -n 's/.*@//p' | sort -u | tr '\n' ' ' | sed 's/ $//'
}
verify_deploy() {
  log "== 3. 소스 변경 한 건 -> Alpha 응답 변경 (design.md §4.4)"
  OLD_SHA="$(app_version)"; OLD_DIGEST="$(pod_digest)"
  log "     현재 Alpha: sourceSha ${OLD_SHA:0:12}, digest ${OLD_DIGEST:7:12}"

  git clone -q "$SOURCE_REPO" "$workdir/src" || { fail "소스 저장소 clone 실패"; return; }
  git -C "$workdir/src" -c user.name=telos-verify -c user.email=verify@telos.invalid \
    commit -q --allow-empty -m "chore: verify-stage4 배포 확인 (빈 커밋)"
  git -C "$workdir/src" push -q origin HEAD:main || { fail "소스 저장소 push 실패"; return; }
  NEW_SHA="$(git -C "$workdir/src" rev-parse HEAD)"
  log "     소스 변경: ${NEW_SHA:0:12}"

  prepare_jenkins
  local n result record deploy tag_digest bot_files initiator
  n="$(jcurl "$JENKINS_URL/$JOB_PATH/api/json" | yq -p json -r '.nextBuildNumber')"
  # 파라미터 정의는 Jenkinsfile 에 있어 브랜치 Job 의 첫 빌드 뒤에 생긴다. 파라미터가 있는 Job 에 /build 를 보내면 400 이라
  # (2026-11-17 실측) 있으면 buildWithParameters, 없으면 /build 로 건다
  local trigger_path="build?delay=0sec" has_force
  has_force="$(jcurl "$JENKINS_URL/$JOB_PATH/api/json" | yq -p json -r '[.property[].parameterDefinitions[]?.name] | contains(["FORCE_TEST_FAILURE"])' 2>/dev/null || echo false)"
  if [[ "$has_force" == "true" ]]; then trigger_path="buildWithParameters?FORCE_TEST_FAILURE=false&delay=0sec"; fi
  jcurl -X POST -o /dev/null "$JENKINS_URL/$JOB_PATH/$trigger_path"
  log "     team-sample/sample-app #$n 실행 중"
  result="$(build_result "$n")"
  if [[ "$result" == "SUCCESS" ]]; then pass "빌드 #$n SUCCESS"; else fail "빌드 #$n 결과 $result"; return; fi

  record="$(jcurl "$JENKINS_URL/$JOB_PATH/$n/artifact/image.json" || true)"
  deploy="$(jcurl "$JENKINS_URL/$JOB_PATH/$n/artifact/deploy.json" || true)"
  DIGEST="$(yq -p json -r '.digest' <<<"${record:-{\}}" 2>/dev/null || true)"
  local src deploy_tag
  src="$(yq -p json -r '.sourceSha' <<<"${record:-{\}}" 2>/dev/null || true)"
  deploy_tag="$(yq -p json -r '.deployTag' <<<"${deploy:-{\}}" 2>/dev/null || true)"
  GITOPS_COMMIT="$(yq -p json -r '.gitopsCommit' <<<"${deploy:-{\}}" 2>/dev/null || true)"
  if [[ "$src" == "$NEW_SHA" ]]; then pass "빌드가 변경 커밋을 빌드함"; else fail "빌드 SHA $src (기대 $NEW_SHA)"; fi
  if [[ "$deploy_tag" =~ ^${TARGET}-main-[0-9]{14}$ && "$GITOPS_COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
    pass "게시: 배포 태그 $deploy_tag, 테넌트 저장소 커밋 ${GITOPS_COMMIT:0:12}"
  else
    fail "게시 기록 deploy.json 이 없거나 형식이 틀림 (tag '$deploy_tag')"; return
  fi
  tag_digest="$(hcurl "$HARBOR_API/projects/$TENANT/repositories/$APP/artifacts/$deploy_tag" | yq -p json -r '.digest' 2>/dev/null || true)"
  if [[ "$tag_digest" == "$DIGEST" ]]; then pass "배포 태그가 빌드 digest 를 가리킴 (재빌드 없음)"; else fail "배포 태그 digest '$tag_digest'"; fi

  git -C "$workdir/gitops" fetch -q origin main 2>/dev/null || git clone -q "$GITOPS_REPO_HTTPS" "$workdir/gitops"
  bot_files="$(git -C "$workdir/gitops" show --name-only --format= "$GITOPS_COMMIT" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
  if [[ "$bot_files" == "apps/$APP/envs/$TARGET/values-image.yaml" ]]; then
    pass "봇 커밋은 values-image.yaml 하나만 바꿈"
  else
    fail "봇 커밋 변경 파일: '$bot_files'"
  fi

  if wait_deployed "$GITOPS_COMMIT"; then pass "Argo CD 가 ${GITOPS_COMMIT:0:12} 로 동기화, Healthy"; else fail "동기화 대기 시간 초과 ($(argo "$ARGO_APP" '{.status.sync.status}/{.status.health.status}'))"; return; fi
  initiator="$(argo "$ARGO_APP" '{.status.operationState.operation.initiatedBy.automated}')"
  if [[ "$initiator" == "true" ]]; then pass "동기화는 Argo CD 자동 동기화가 시작 (파이프라인은 sync 를 부르지 않음)"; else fail "동기화 시작 주체: automated='$initiator'"; fi
  local v
  if v="$(wait_version "$NEW_SHA")"; then pass "Alpha 응답 /version sourceSha = ${v:0:12} (새 커밋)"; else fail "Alpha 응답 sourceSha '${v:0:12}' (기대 ${NEW_SHA:0:12})"; fi
  if wait_pod_digest "$DIGEST"; then pass "실행 Pod digest 가 빌드 digest 와 같음"; else fail "실행 Pod digest '$(pod_digest)'"; fi
}

# ---------------------------------------------------------------- 4. revert
verify_revert() {
  log "== 4. Git revert 한 건 -> 이전 digest 로 복귀 (design.md §7.2 R1)"
  [[ -n "$GITOPS_COMMIT" && -n "$OLD_DIGEST" ]] || { fail "배포 단계가 끝나지 않아 건너뜀"; return; }
  local g="$workdir/gitops"
  git -C "$g" checkout -q -B main origin/main
  git -C "$g" -c user.name=telos-verify -c user.email=verify@telos.invalid revert --no-edit "$GITOPS_COMMIT" >/dev/null
  git -C "$g" push -q origin main || { fail "revert push 실패"; return; }
  local rc v
  rc="$(git -C "$g" rev-parse HEAD)"
  if wait_deployed "$rc"; then pass "Argo CD 가 revert 커밋 ${rc:0:12} 로 동기화"; else fail "revert 동기화 대기 시간 초과"; return; fi
  if v="$(wait_version "$OLD_SHA")"; then pass "Alpha 응답이 이전 sourceSha ${v:0:12} 로 복귀"; else fail "복귀 후 sourceSha '${v:0:12}' (기대 ${OLD_SHA:0:12})"; fi
  if wait_pod_digest "$OLD_DIGEST"; then pass "실행 Pod digest 가 이전 digest 로 복귀"; else fail "복귀 후 digest '$(pod_digest)'"; fi
}

verify_registration
verify_project
verify_deploy
verify_revert

log "== 결과: PASS $passed, FAIL $failed"
(( failed == 0 )) || die "4단계 검증 실패 ${failed}건"
log "4단계 검증 통과"
