#!/usr/bin/env bash
# 5-4 프로비저너 완료 기준 검증 (design.md §3.14.1, §7.1, 로드맵 5-4, ADR 0022).
# 시험 테넌트 team-prove(앱 prove-app)는 사람이 tenants 파일 PR 과 저장소 2개만 만들고, 나머지는 프로비저너가 만든다.
#   1. 등록: 프로비저너가 만든 오브젝트가 있고 동작한다 (Management, 대상 클러스터, Jenkins, Argo CD)
#   2. 멱등: 프로비저너 두 번째 실행(드라이런) 변경 0
#   3. 빌드·배포: 소스 main 빌드 -> 게시(서명, values-image.yaml 커밋) -> Argo CD 동기화 -> Alpha 응답이 소스 HEAD
#   4. 테넌트 간 거부 (대조군 포함): 다른 테넌트 KV·스토어·이미지, Jenkins 자격 증명 범위
# 먼저: make provision DRY_RUN=false (team-prove 가 등록돼 있어야 한다). 부수 효과: 테넌트 저장소에 봇 커밋(배포 이력).
# 시험용 ExternalSecret·Pod 는 trap 으로 지운다. 첫 빌드는 이미지 내려받기로 10분 이상 걸릴 수 있다.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd curl ""
require_cmd jq "brew install jq"
require_cmd yq "brew install yq"
require_cmd git ""
guard_kubeconfig

readonly TENANT="team-prove"
readonly APP="prove-app"
readonly OTHER="team-sample"
readonly TARGET="$TELOS_TARGET_ID"
readonly APP_NS="app-${TENANT}-${APP}"
readonly BUILD_NS="telos-build-${TENANT}"
readonly ARGO_APP="${TENANT}-${APP}-${TARGET}"
readonly SOURCE_REPO="https://github.com/alanhakhyeonsong/telos-prove-app.git"
readonly APP_HOST="${APP}.${TENANT}.apps.${TELOS_DOMAIN}"
# 프로필 신뢰 CA (profile-ca 면 프로필 CA, acme-dnsplus 면 Let's Encrypt 루트)
CA_FILE="$(trust_ca_file)"; readonly CA_FILE
readonly JOB="job/${TENANT}/job/${APP}"
readonly BUILD_WAIT_SEC=1500
readonly SYNC_WAIT_SEC=420
CTX_TARGET="$(ctx_of "$TARGET")"
readonly CTX_TARGET

passed=0
failed=0
pass() { log "PASS $*"; passed=$((passed + 1)); }
fail() { log "FAIL $*"; failed=$((failed + 1)); }
expect() { # 설명 기대 실제
  if [[ "$3" == "$2" ]]; then pass "$1 ($3)"; else fail "$1 (기대 $2, 실제 ${3:-없음})"; fi
}

workdir="$(mktemp -d "$TELOS_STATE_DIR/verify-provisioner.XXXXXX")"
cleanup() {
  pf_close_all
  kctl "$CTX_TARGET" -n "$APP_NS" delete externalsecret,pod -l telos.io/verify=provisioner --ignore-not-found --wait=false >/dev/null 2>&1 || true
  rm -rf "$workdir"
}
trap cleanup EXIT

M() { kctl "$TELOS_CTX_MGMT" "$@" 2>/dev/null || true; }
T() { kctl "$CTX_TARGET" "$@" 2>/dev/null || true; }
ready() { # 컨텍스트함수 kind 이름 [네임스페이스] → Ready 조건 상태
  local f="$1" kind="$2" name="$3" ns=()
  [[ $# -ge 4 ]] && ns=(-n "$4")
  "$f" ${ns[@]+"${ns[@]}"} get "$kind" "$name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
}

pf_open JENKINS_URL "$TELOS_CTX_MGMT" telos-jenkins svc/jenkins 8080
(umask 077; printf 'user = "admin:%s"\n' "$(tr -d '\n' < "$TELOS_STATE_DIR/secrets/jenkins-admin")" > "$workdir/jenkins.conf")
jcurl() { curl -s -K "$workdir/jenkins.conf" -b "$workdir/cookies" -c "$workdir/cookies" "$@"; }
crumb="$(jcurl "$JENKINS_URL/crumbIssuer/api/json" | jq -r '.crumbRequestField + ":" + .crumb' 2>/dev/null || true)"
[[ "$crumb" == *:* ]] || die "Jenkins crumb 조회 실패"
echo "header = \"$crumb\"" >> "$workdir/jenkins.conf"
creds() { jcurl "$JENKINS_URL/$1/credentials/store/$2/domain/_/api/json?tree=credentials%5Bid%5D" | jq -r '[.credentials[]?.id] | join(",")' 2>/dev/null || true; }

# ---------------------------------------------------------------- 1. 등록
verify_registration() {
  log "== 1. 프로비저너 등록 ($TENANT/$APP)"
  expect "Management: $BUILD_NS/telos-build-sources 관리 표식" telos-provisioner \
    "$(M -n "$BUILD_NS" get configmap telos-build-sources -o jsonpath='{.metadata.labels.telos\.io/managed-by}')"
  expect "Management: Argo CD 저장소 자격 증명 repo-gitops-$TENANT" True "$(ready M externalsecret "repo-gitops-$TENANT" telos-argocd)"
  expect "Management: Argo CD AppProject tenant-$TENANT" "Synced/Healthy" \
    "$(M -n telos-argocd get application "tenant-$TENANT" -o jsonpath='{.status.sync.status}/{.status.health.status}')"
  expect "Management: 앱 JCasC 조각 관리 표식" telos-provisioner \
    "$(M -n telos-jenkins get configmap "jenkins-casc-$TENANT-app-$APP" -o jsonpath='{.metadata.labels.telos\.io/managed-by}')"
  expect "대상: $APP_NS 라벨" "$TENANT/app/telos-provisioner" \
    "$(T get namespace "$APP_NS" -o jsonpath='{.metadata.labels.telos\.io/tenant}/{.metadata.labels.telos\.io/purpose}/{.metadata.labels.telos\.io/managed-by}')"
  expect "대상: ClusterSecretStore openbao-$TENANT" True "$(ready T clustersecretstore "openbao-$TENANT")"
  expect "대상: 앱 pull 자격 증명 telos-registry-pull" True "$(ready T externalsecret telos-registry-pull "$APP_NS")"
  expect "대상: Kyverno pull 자격 증명 registry-pull-$TENANT" True "$(ready T externalsecret "registry-pull-$TENANT" telos-kyverno)"
  expect "대상: 서명 검증 정책 telos-verify-$TENANT 관리 표식" telos-provisioner \
    "$(T get imagevalidatingpolicy "telos-verify-$TENANT" -o jsonpath='{.metadata.labels.telos\.io/managed-by}')"
  expect "대상: SBOM 정책 telos-sbom-$TENANT 관리 표식" telos-provisioner \
    "$(T get clusterpolicy "telos-sbom-$TENANT" -o jsonpath='{.metadata.labels.telos\.io/managed-by}')"
  # 테넌트 리스너 인증서: profile-ca 는 대상 cert-manager Certificate, 공개 CA(acme) 는 OpenBao 에서 받는 ExternalSecret (N6 계약 D2)
  if [[ "$CA_FILE" == */pki/ca.crt ]]; then
    expect "대상: 인증서 public-$TENANT-tls (Certificate)" True "$(ready T certificate "public-$TENANT-tls" telos-gateway)"
  else
    expect "대상: 인증서 public-$TENANT-tls (ExternalSecret)" True "$(ready T externalsecret "public-$TENANT-tls" telos-gateway)"
  fi
  expect "대상: Gateway 리스너 tenant-$TENANT Programmed" True \
    "$(T -n telos-gateway get gateway public -o jsonpath="{.status.listeners[?(@.name==\"tenant-$TENANT\")].conditions[?(@.type==\"Programmed\")].status}")"
  if T -n telos-gateway get gateway public -o jsonpath='{.spec.listeners[*].name}' | grep -qw "tenant-$OTHER"; then
    pass "대조군: 다른 테넌트 리스너 tenant-$OTHER 가 남아 있음 (리스너별 필드 관리자)"
  else
    fail "다른 테넌트 리스너 tenant-$OTHER 가 사라짐"
  fi
  local ns
  ns="$(M -n telos-argocd get secret "cluster-$TARGET" -o jsonpath='{.data.namespaces}' | base64 -d)"
  if [[ ",$ns," == *",$APP_NS,"* ]]; then pass "Argo CD 감시 네임스페이스에 $APP_NS"; else fail "Argo CD 감시 네임스페이스 '$ns'"; fi
  expect "Jenkins: $TENANT/$APP Job 범위 자격 증명" "scm-$TENANT-$APP" "$(creds "$JOB" folder)"
  if [[ ",$(creds "" system)," != *",scm-$TENANT-"* ]]; then
    pass "Jenkins: 시스템 범위에 $TENANT 자격 증명 없음"
  else
    fail "Jenkins: 시스템 범위에 $TENANT 자격 증명이 있다"
  fi
}

# ---------------------------------------------------------------- 2. 멱등
verify_idempotent() {
  log "== 2. 프로비저너 두 번째 실행 (드라이런) 변경 0"
  local out
  out="$("$ROOT_DIR/scripts/provision.sh" all true 2>/dev/null || true)"
  if [[ -z "$out" ]]; then fail "프로비저너 실행 결과 없음 (make provision 로그 확인)"; return; fi
  if grep -q "changed=true" <<<"$out" || ! grep -q "changed=false" <<<"$out"; then
    fail "변경이 남았다: $(grep -E 'changed=true|UPDATED|CREATED|실패' <<<"$out" | head -5 | tr '\n' ' ')"
  else
    pass "모든 대상 changed=false ($(grep -c 'changed=false' <<<"$out")개)"
  fi
}

# ---------------------------------------------------------------- 3. 빌드·배포
build_result() { # 빌드 번호
  local deadline=$((SECONDS + BUILD_WAIT_SEC)) json building
  while (( SECONDS < deadline )); do
    json="$(jcurl "$JENKINS_URL/$JOB/job/main/$1/api/json" || true)"
    building="$(jq -r '.building' <<<"${json:-{\}}" 2>/dev/null || echo none)"
    [[ "$building" == "false" ]] && { jq -r '.result' <<<"$json"; return; }
    sleep 10
  done
  echo TIMEOUT
}
verify_build_deploy() {
  log "== 3. 빌드 -> 게시 -> Alpha 배포 ($TENANT/$APP)"
  local head n result deploy commit deadline revs st v trigger="build?delay=0sec" has_force
  head="$(git ls-remote "$SOURCE_REPO" refs/heads/main | cut -f1)"
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || { fail "소스 저장소 HEAD 조회 실패"; return; }

  # 브랜치 Job 이 없으면 저장소 스캔(Job 범위 deploy key 로 ls-remote)
  if [[ "$(jcurl -o /dev/null -w '%{http_code}' "$JENKINS_URL/$JOB/job/main/api/json")" != 200 ]]; then
    jcurl -X POST -o /dev/null "$JENKINS_URL/$JOB/build?delay=0sec"
    deadline=$((SECONDS + 120))
    while (( SECONDS < deadline )) && [[ "$(jcurl -o /dev/null -w '%{http_code}' "$JENKINS_URL/$JOB/job/main/api/json")" != 200 ]]; do sleep 5; done
  fi
  expect "저장소 스캔: 브랜치 Job main (Job 범위 deploy key)" 200 "$(jcurl -o /dev/null -w '%{http_code}' "$JENKINS_URL/$JOB/job/main/api/json")"

  n="$(jcurl "$JENKINS_URL/$JOB/job/main/api/json" | jq -r '.nextBuildNumber')"
  has_force="$(jcurl "$JENKINS_URL/$JOB/job/main/api/json" | jq -r '[.property[]?.parameterDefinitions[]?.name] | index("FORCE_TEST_FAILURE") != null' 2>/dev/null || echo false)"
  [[ "$has_force" == "true" ]] && trigger="buildWithParameters?FORCE_TEST_FAILURE=false&delay=0sec"
  jcurl -X POST -o /dev/null "$JENKINS_URL/$JOB/job/main/$trigger"
  log "     $TENANT/$APP/main #$n 실행 중 (소스 ${head:0:12})"
  result="$(build_result "$n")"
  if [[ "$result" == "SUCCESS" ]]; then pass "빌드 #$n SUCCESS (build-$TENANT cloud)"; else fail "빌드 #$n 결과 $result"; return; fi

  deploy="$(jcurl "$JENKINS_URL/$JOB/job/main/$n/artifact/deploy.json" || true)"
  commit="$(jq -r '.gitopsCommit' <<<"${deploy:-{\}}" 2>/dev/null || true)"
  if [[ "$commit" =~ ^[0-9a-f]{40}$ ]]; then pass "게시: 테넌트 저장소 커밋 ${commit:0:12} (프로비저너가 등록한 CI 쓰기 키)"; else fail "게시 기록 deploy.json 이 없음"; return; fi

  deadline=$((SECONDS + SYNC_WAIT_SEC))
  while (( SECONDS < deadline )); do
    revs="$(M -n telos-argocd get application "$ARGO_APP" -o jsonpath='{.status.sync.revisions}')"
    st="$(M -n telos-argocd get application "$ARGO_APP" -o jsonpath='{.status.sync.status}/{.status.health.status}')"
    [[ "$revs" == *"$commit"* && "$st" == "Synced/Healthy" ]] && break
    sleep 5
  done
  expect "Argo CD $ARGO_APP 동기화 (서명 검증·이미지 출처·pull 자격 증명 통과)" "Synced/Healthy" "$st"

  deadline=$((SECONDS + 180)); v=""
  while (( SECONDS < deadline )); do
    v="$(edge_curl "$APP_HOST" -s --max-time 10 --cacert "$CA_FILE" "https://$APP_HOST/version" | jq -r '.sourceSha' 2>/dev/null || true)"
    [[ "$v" == "$head" ]] && break
    sleep 5
  done
  expect "Alpha 응답 https://$APP_HOST/version sourceSha (테넌트 리스너)" "${head:0:12}" "${v:0:12}"
}

# ---------------------------------------------------------------- 4. 테넌트 간 거부
es_status() { # 이름 스토어 키 → Ready 상태 (최대 60초)
  printf 'apiVersion: external-secrets.io/v1\nkind: ExternalSecret\nmetadata: {name: %s, namespace: %s, labels: {telos.io/verify: provisioner}}\nspec:\n  refreshInterval: 1h\n  secretStoreRef: {kind: ClusterSecretStore, name: %s}\n  target: {name: %s}\n  dataFrom: [{extract: {key: %s}}]\n' \
    "$1" "$APP_NS" "$2" "$1" "$3" | kctl "$CTX_TARGET" apply -f - >/dev/null 2>&1 || { echo "적용 실패"; return; }
  local deadline=$((SECONDS + 60)) s=""
  while (( SECONDS < deadline )); do
    s="$(ready T externalsecret "$1" "$APP_NS")"
    [[ -n "$s" ]] && break
    sleep 3
  done
  echo "${s:-없음}"
}
verify_isolation() {
  log "== 4. 테넌트 간 거부 ($TENANT ↔ $OTHER)"
  expect "대조군: 자기 테넌트 키 (openbao-$TENANT)" True \
    "$(es_status verify-own "openbao-$TENANT" "tenants/$TENANT/container-registry/pull")"
  expect "거부: 자기 스토어로 다른 테넌트 키 (OpenBao 정책)" False \
    "$(es_status verify-other-key "openbao-$TENANT" "tenants/$OTHER/container-registry/pull")"
  expect "거부: 다른 테넌트 스토어 openbao-$OTHER (스토어 네임스페이스 조건)" False \
    "$(es_status verify-other-store "openbao-$OTHER" "tenants/$OTHER/container-registry/pull")"

  local other_image out
  other_image="$(T -n "app-$OTHER-sample-app" get pods -o jsonpath='{.items[0].spec.containers[0].image}')"
  if [[ -z "$other_image" ]]; then
    fail "$OTHER 앱 이미지를 찾지 못함 (대상 없음)"
  else
    out="$(kctl "$CTX_TARGET" -n "$APP_NS" run verify-other-image --image="$other_image" --restart=Never --labels=telos.io/verify=provisioner \
      --overrides='{"spec":{"automountServiceAccountToken":false}}' --dry-run=server 2>&1 || true)"
    if grep -qE "denied|Forbidden" <<<"$out"; then pass "거부: $APP_NS 에서 $OTHER 이미지 실행 (이미지 출처 정책)"; else fail "$OTHER 이미지가 허용됨: ${out:0:160}"; fi
  fi

  local cfg
  cfg="$(jcurl "$JENKINS_URL/job/$TENANT/config.xml" || true)"
  if grep -q "<string>build-$TENANT</string>" <<<"$cfg" && ! grep -q "<string>build-$OTHER</string>" <<<"$cfg"; then
    pass "Jenkins 폴더 $TENANT 는 cloud build-$TENANT 만 허용"
  else
    fail "Jenkins 폴더 $TENANT 의 허용 cloud 가 다르다"
  fi
  expect "Jenkins: $OTHER 앱 자격 증명은 그 Job 에만" "scm-$OTHER-sample-app" "$(creds "job/$OTHER/job/sample-app" folder)"
  expect "Jenkins: $TENANT 폴더 자격 증명 저장소에 다른 테넌트 키 없음" "" "$(creds "job/$TENANT" folder)"
}

verify_registration
verify_idempotent
verify_build_deploy
verify_isolation

log "== 결과: PASS $passed, FAIL $failed"
[[ "$failed" -eq 0 ]]
