#!/usr/bin/env bash
# 포털 머신 신원·도구 계정 권한 대조군 (5-5 P1, ADR 0017, design.md §3.11.4·§3.13.6). 허용돼야 할 것과 거부돼야 할 것을 같이 본다.
# 포털 신원 그대로 쓴다: OpenBao AppRole telos-portal(운영자 세션으로 secret_id 래핑 발급) → KV kv/platform/portal/* → 각 도구.
# 부작용: Jenkins telos-verify/sleep 빌드를 한 번 실행하고 바로 중단한다. ESO 확인용 ExternalSecret 은 telos-postgresql 에 만들고 trap 으로 지운다.
# 먼저: make configure. secret_id 발급 신원은 provisioner-login 과 같다 (ADR 0028): 운영자 OpenBao 세션(openbao/operator-token)이
# 유효하면 그것, 아니면 기반 설정 토큰(openbao/bootstrap-token). 재구축 뒤에는 운영자 세션이 이전 OpenBao 것이라 무효다
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd jq "brew install jq"
require_cmd openssl "brew install openssl"
require_cmd yq "brew install yq"
guard_kubeconfig

readonly OPERATOR_TOKEN="$TELOS_STATE_DIR/openbao/operator-token"
readonly BOOTSTRAP_TOKEN="$TELOS_STATE_DIR/openbao/bootstrap-token"
# 프로필 신뢰 CA (profile-ca 면 프로필 CA, acme-dnsplus 면 Let's Encrypt 루트)
CA="$(trust_ca_file)"; readonly CA
readonly KC_TOKEN_URL="https://sso.$TELOS_DOMAIN/realms/telos/protocol/openid-connect/token"
readonly KC_AUTH_URL="https://sso.$TELOS_DOMAIN/realms/telos/protocol/openid-connect/auth"
readonly TENANT="team-sample"
readonly APP_NS="app-$TENANT-sample-app"
CTX_TARGET="$(ctx_of "$TELOS_TARGET_ID")"
readonly CTX_TARGET
readonly PORTAL_YAML="$ROOT_DIR/profiles/$TELOS_PROFILE/portal.yaml"
readonly PSQL="${TELOS_PSQL:-/opt/homebrew/opt/libpq/bin/psql}"


passed=0
failed=0
pass() { log "PASS $*"; passed=$((passed + 1)); }
fail() { log "FAIL $*"; failed=$((failed + 1)); }
expect() { # 설명 기대 실제
  if [[ "$3" == "$2" ]]; then pass "$1 ($3)"; else fail "$1 (기대 $2, 실제 ${3:-없음})"; fi
}

(umask 077; mkdir -p "$TELOS_STATE_DIR/portal")
WORK="$(mktemp -d "$TELOS_STATE_DIR/portal/verify.XXXXXX")"
chmod 700 "$WORK"
umask 077
cleanup() {
  if [[ -s "$WORK/ob.hdr" ]]; then curl -s -o /dev/null -X POST -H @"$WORK/ob.hdr" "$OB/v1/auth/token/revoke-self" || true; fi
  kctl "$TELOS_CTX_MGMT" -n telos-postgresql delete externalsecret -l telos.io/verify=portal-identity --ignore-not-found >/dev/null 2>&1 || true
  rm -rf "$WORK"; pf_close_all
}
trap cleanup EXIT

pf_open OB "$TELOS_CTX_MGMT" telos-openbao svc/openbao 8200
pf_open JK "$TELOS_CTX_MGMT" telos-jenkins svc/jenkins 8080
pf_open AC "$TELOS_CTX_MGMT" telos-argocd svc/argocd-server 80
pf_open HB "$TELOS_CTX_MGMT" telos-harbor svc/harbor-core 80
pf_open PG "$TELOS_CTX_MGMT" telos-postgresql svc/telos-postgresql-rw 5432

code() { curl -s -o /dev/null -w '%{http_code}' "$@" || true; }

# ---------------------------------------------------------------- OpenBao: AppRole telos-portal
log "== OpenBao: AppRole telos-portal"
issuer=""
for t in "$OPERATOR_TOKEN" "$BOOTSTRAP_TOKEN"; do
  [[ -s "$t" ]] || continue
  printf 'X-Vault-Token: %s\n' "$(tr -d '\n' < "$t")" > "$WORK/op.hdr"
  if [[ "$(code -H @"$WORK/op.hdr" "$OB/v1/auth/token/lookup-self")" == "200" ]]; then issuer="$t"; break; fi
done
if [[ -z "$issuer" ]]; then
  # 기반 설정 토큰을 폐기한 뒤(Runbook R5)에는 운영자 세션이 유일한 발급 신원이다. 만료됐으면 OIDC 로그인을 띄운다
  openbao_operator_session "$OB" "$OPERATOR_TOKEN"
  issuer="$OPERATOR_TOKEN"
fi
log "secret_id 발급 신원: $(basename "$issuer")"
printf 'X-Vault-Token: %s\nX-Vault-Wrap-TTL: 5m\n' "$(tr -d '\n' < "$issuer")" > "$WORK/op.hdr"
curl -s -X POST -H @"$WORK/op.hdr" "$OB/v1/auth/approle/role/telos-portal/secret-id" > "$WORK/wrap.json" || true
printf 'X-Vault-Token: %s\n' "$(jq -r '.wrap_info.token // empty' "$WORK/wrap.json")" > "$WORK/wrap.hdr"
curl -s -X POST -H @"$WORK/wrap.hdr" "$OB/v1/sys/wrapping/unwrap" \
  | jq '{role_id: "telos-portal", secret_id: .data.secret_id}' > "$WORK/login.json" || true
curl -s -X POST --data @"$WORK/login.json" "$OB/v1/auth/approle/login" > "$WORK/tok.json" || true
expect "AppRole 정책" "default,telos-portal" "$(jq -r '.auth.policies // [] | join(",")' "$WORK/tok.json")"
printf 'X-Vault-Token: %s\n' "$(jq -r '.auth.client_token // empty' "$WORK/tok.json")" > "$WORK/ob.hdr"
expect "secret_id 재사용 거부" "400" "$(code -X POST --data @"$WORK/login.json" "$OB/v1/auth/approle/login")"
kv() { curl -s -H @"$WORK/ob.hdr" "$OB/v1/kv/data/$1" | jq -r ".data.data.$2 // empty"; }
for p in database oidc ci-engine/read ci-engine/run gitops-cd/read container-registry/read source-control; do
  expect "포털 KV 읽기 platform/portal/$p" "200" "$(code -H @"$WORK/ob.hdr" "$OB/v1/kv/data/platform/portal/$p")"
done
for p in platform/provisioner/identity platform/ci-engine/break-glass "tenants/$TENANT/container-registry/ci-push"; do
  expect "범위 밖 KV 거부 $p" "403" "$(code -H @"$WORK/ob.hdr" "$OB/v1/kv/data/$p")"
done

# ---------------------------------------------------------------- ESO 플랫폼 스토어
log "== ESO 플랫폼 스토어: 포털 경로는 database 만"
for k in oidc:clientId database:username; do
  n="${k%%:*}"; prop="${k##*:}"
  kctl "$TELOS_CTX_MGMT" -n telos-postgresql apply -f - >/dev/null <<EOF
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: { name: verify-portal-$n, labels: { telos.io/verify: portal-identity } }
spec:
  refreshInterval: 1h
  secretStoreRef: { kind: ClusterSecretStore, name: openbao-platform }
  target: { name: verify-portal-$n, creationPolicy: Owner }
  data: [ { secretKey: x, remoteRef: { key: platform/portal/$n, property: $prop } } ]
EOF
done
es_reason() {
  local r=""
  for _ in $(seq 1 15); do
    r="$(kctl "$TELOS_CTX_MGMT" -n telos-postgresql get externalsecret "verify-portal-$1" -o jsonpath='{.status.conditions[0].reason}' 2>/dev/null || true)"
    [[ -n "$r" ]] && break; sleep 2
  done
  echo "$r"
}
expect "ESO 가 포털 OIDC secret 을 읽지 못함" "SecretSyncedError" "$(es_reason oidc)"
expect "ESO 가 포털 DB 비밀번호는 읽음 (CNPG 계정용)" "SecretSynced" "$(es_reason database)"

# ---------------------------------------------------------------- PostgreSQL
log "== PostgreSQL: portal 계정"
PGPORT="${PG##*:}"
printf 'localhost:%s:*:portal:%s\n' "$PGPORT" "$(kv platform/portal/database password)" > "$WORK/pgpass"
# kubectl port-forward 는 PostgreSQL 서버가 연결을 닫으면 세션 전체가 끊긴다(lost connection to pod, 2026-11-24 실측).
# 그래서 연결마다 port-forward 를 따로 연다
pf_open PG2 "$TELOS_CTX_MGMT" telos-postgresql svc/telos-postgresql-rw 5432
PG2PORT="${PG2##*:}"
printf 'localhost:%s:*:portal:%s\n' "$PG2PORT" "$(kv platform/portal/database password)" >> "$WORK/pgpass"
psql_q() { PGPASSFILE="$WORK/pgpass" "$PSQL" "host=localhost port=$1 user=portal dbname=$2 sslmode=require" -tAc "$3" 2>&1 | head -1 || true; }
expect "portal DB 접속" "portal|portal" "$(psql_q "$PGPORT" portal 'select current_user || $$|$$ || current_database()')"
kc_out="$(psql_q "$PG2PORT" keycloak 'select count(*) from user_entity')"
if [[ "$kc_out" == *"permission denied for table user_entity"* ]]; then
  pass "keycloak DB 테이블 읽기 거부"
else fail "keycloak DB 테이블 읽기 거부 (${kc_out:0:80})"; fi

# ---------------------------------------------------------------- Keycloak client telos-portal (BFF)
log "== Keycloak client telos-portal"
printf 'grant_type=client_credentials&client_id=telos-portal&client_secret=wrong' > "$WORK/f"
expect "틀린 client secret 거부" "401" "$(code --cacert "$CA" --data @"$WORK/f" "$KC_TOKEN_URL")"
dev_port="$(sed -n 's/^localDevPort: *\([0-9]*\).*/\1/p' "$PORTAL_YAML" 2>/dev/null || true)"; dev_port="${dev_port:-18080}"
enc() { jq -rn --arg v "$1" '$v|@uri'; }
auth_q="client_id=telos-portal&response_type=code&scope=openid"
expect "등록한 로컬 redirect 허용" "302" \
  "$(code --cacert "$CA" "$KC_AUTH_URL?$auth_q&redirect_uri=$(enc "http://127.0.0.1:$dev_port/login/oauth2/code/keycloak")&code_challenge=abc&code_challenge_method=S256")"
expect "등록 안 된 redirect 거부" "400" \
  "$(code --cacert "$CA" "$KC_AUTH_URL?$auth_q&redirect_uri=$(enc "https://evil.example/cb")&code_challenge=abc&code_challenge_method=S256")"
loc="$(curl -s -o /dev/null -D - --cacert "$CA" "$KC_AUTH_URL?$auth_q&redirect_uri=$(enc "http://127.0.0.1:$dev_port/login/oauth2/code/keycloak")" | tr -d '\r' | sed -n 's/^[Ll]ocation: //p' || true)"
if [[ "$loc" == *"code_challenge_method"* ]]; then pass "PKCE 없는 인가 요청 거부"; else fail "PKCE 없는 인가 요청 거부"; fi

# ---------------------------------------------------------------- 도구 계정 토큰 (Keycloak 서비스 계정)
tool_token() { # 이름 KV경로 → $WORK/<이름>.hdr
  printf 'grant_type=client_credentials&client_id=%s&client_secret=%s' "$(kv "$2" clientId)" "$(kv "$2" clientSecret)" > "$WORK/f"
  printf 'Authorization: Bearer %s\n' "$(curl -s --cacert "$CA" --data @"$WORK/f" "$KC_TOKEN_URL" | jq -r '.access_token // empty')" > "$WORK/$1.hdr"
  rm -f "$WORK/f"
}
tool_token ci-read platform/portal/ci-engine/read
tool_token ci-run platform/portal/ci-engine/run
tool_token cd-read platform/portal/gitops-cd/read
tool_token cd-action platform/portal/gitops-cd/action

# ---------------------------------------------------------------- Jenkins (JWT Auth Filter)
log "== Jenkins: 조회·실행 분리"
who() { curl -s ${1:+-H @"$WORK/$1.hdr"} "$JK/whoAmI/api/json" | jq -r '.name // empty'; }
expect "조회 계정 신원" "telos-portal-ci-read" "$(who ci-read)"
expect "실행 계정 신원" "telos-portal-ci-run" "$(who ci-run)"
expect "다른 aud 토큰은 익명" "anonymous" "$(who cd-read)"
expect "조회 계정 Job 목록" "200" "$(code -g -H @"$WORK/ci-read.hdr" "$JK/api/json?tree=jobs[name]")"
expect "익명 Job 목록 거부" "403" "$(code -g "$JK/api/json?tree=jobs[name]")"
J="$JK/job/telos-verify/job/sleep"
expect "조회 계정 빌드 실행 거부" "403" "$(code -X POST -H @"$WORK/ci-read.hdr" "$J/build?delay=0sec")"
rc="$(curl -s -D "$WORK/hdr" -o /dev/null -w '%{http_code}' -X POST -H @"$WORK/ci-run.hdr" "$J/build?delay=0sec" || true)"
expect "실행 계정 빌드 실행 (crumb 없음)" "201" "$rc"
q="$(tr -d '\r' < "$WORK/hdr" | sed -n 's/^[Ll]ocation: *//p')"; q="${q#http*://*/}"
n=""
for _ in $(seq 1 30); do
  n="$(curl -s -H @"$WORK/ci-run.hdr" "$JK/${q}api/json" | jq -r '.executable.number // empty' || true)"
  [[ -n "$n" ]] && break; sleep 2
done
if [[ -n "$n" ]]; then
  expect "조회 계정 빌드 중단 거부" "403" "$(code -X POST -H @"$WORK/ci-read.hdr" "$J/$n/stop")"
  expect "실행 계정 빌드 중단" "302" "$(code -X POST -H @"$WORK/ci-run.hdr" "$J/$n/stop")"
  r=""
  for _ in $(seq 1 15); do
    r="$(curl -s -H @"$WORK/ci-read.hdr" "$J/$n/api/json" | jq -r '.result // empty' || true)"; [[ -n "$r" ]] && break; sleep 2
  done
  expect "중단된 빌드 결과" "ABORTED" "$r"
else
  fail "빌드 번호를 받지 못함 (큐 $q)"
fi
expect "실행 계정 Job 설정 변경 거부" "403" "$(code -X POST -H @"$WORK/ci-run.hdr" --data-binary '<x/>' "$J/config.xml")"

# ---------------------------------------------------------------- Argo CD
log "== Argo CD: 조회만"
app="$TENANT-sample-app-$TELOS_TARGET_ID"
expect "조회 계정 Application 목록" "200" "$(code -H @"$WORK/cd-read.hdr" "$AC/api/v1/applications")"
expect "조회 계정 리소스 트리" "200" "$(code -H @"$WORK/cd-read.hdr" "$AC/api/v1/applications/$app/resource-tree")"
expect "조회 계정 sync 거부" "403" \
  "$(code -X POST -H @"$WORK/cd-read.hdr" -H 'Content-Type: application/json' -d '{"dryRun":true}' "$AC/api/v1/applications/$app/sync")"
expect "조회 계정 삭제 거부" "403" \
  "$(code -X DELETE -H @"$WORK/cd-read.hdr" -H 'Content-Type: application/json' "$AC/api/v1/applications/$app?cascade=false")"
expect "다른 aud 토큰 거부" "401" "$(code -H @"$WORK/ci-read.hdr" "$AC/api/v1/applications")"

# 액션 계정 (ADR 0035): 테넌트 프로젝트 앱의 Rollout 액션(resume·promote-full·abort)과 조회만. 권한 판정은 리소스 조회보다 먼저라,
# 없는 Rollout 이름으로 부르면 허용이면 403 이 아닌 오류(리소스 없음), 거부면 403 이다. 실제 Rollout 을 움직이지 않는다
log "== Argo CD: 액션 계정 (Rollout 액션만)"
ns="app-$TENANT-sample-app"
rq() { printf 'namespace=%s&resourceName=telos-verify-none&version=v1alpha1&kind=Rollout&group=argoproj.io' "$ns"; }
act() { code -X POST -H @"$WORK/cd-action.hdr" -H 'Content-Type: application/json' -d "\"$2\"" "$AC/api/v1/applications/$1/resource/actions?$(rq)"; }
expect "액션 계정 테넌트 앱 조회" "200" "$(code -H @"$WORK/cd-action.hdr" "$AC/api/v1/applications/$app")"
for a in resume promote-full abort; do
  rc="$(act "$app" "$a")"
  if [[ "$rc" != "403" && "$rc" != "401" && -n "$rc" ]]; then pass "액션 계정 Rollout $a 권한 통과 ($rc, 리소스 없음)"; else fail "액션 계정 Rollout $a 권한 통과 ($rc)"; fi
done
expect "액션 계정 Rollout 다른 액션(restart) 거부" "403" "$(act "$app" restart)"
expect "액션 계정 Deployment restart 거부" "403" \
  "$(code -X POST -H @"$WORK/cd-action.hdr" -H 'Content-Type: application/json' -d '"restart"' \
     "$AC/api/v1/applications/$app/resource/actions?namespace=$ns&resourceName=sample-app&version=v1&kind=Deployment&group=apps")"
expect "액션 계정 sync 거부" "403" \
  "$(code -X POST -H @"$WORK/cd-action.hdr" -H 'Content-Type: application/json' -d '{"dryRun":true}' "$AC/api/v1/applications/$app/sync")"
expect "액션 계정 플랫폼 앱(argocd) Rollout 액션 거부" "403" "$(act argocd resume)"
expect "조회 계정 Rollout 액션 거부" "403" \
  "$(code -X POST -H @"$WORK/cd-read.hdr" -H 'Content-Type: application/json' -d '"resume"' "$AC/api/v1/applications/$app/resource/actions?$(rq)")"

# ---------------------------------------------------------------- Harbor
log "== Harbor: 조회 robot"
printf 'user = "%s:%s"\n' "$(kv platform/portal/container-registry/read username)" "$(kv platform/portal/container-registry/read password)" > "$WORK/hb.cfg"
H="$HB/api/v2.0"
expect "저장소 목록" "200" "$(code -K "$WORK/hb.cfg" "$H/projects/$TENANT/repositories")"
dig="$(curl -s -K "$WORK/hb.cfg" "$H/projects/$TENANT/repositories/sample-app/artifacts?page_size=20&with_accessory=true" \
  | jq -r '[.[] | select((.accessories // []) | map(.type) | index("signature.cosign"))][0].digest // empty' || true)"
if [[ -n "$dig" ]]; then pass "서명(accessory) 조회 ${dig:0:19}"; else fail "서명(accessory) 조회"; fi
expect "아티팩트 삭제 거부" "403" "$(code -K "$WORK/hb.cfg" -X DELETE "$H/projects/$TENANT/repositories/sample-app/artifacts/${dig:-sha256:0}")"
expect "프로젝트 생성 거부" "403" "$(code -K "$WORK/hb.cfg" -X POST -H 'Content-Type: application/json' -d '{"project_name":"verify-portal"}' "$H/projects")"
expect "robot 목록 거부" "403" "$(code -K "$WORK/hb.cfg" "$H/robots")"
pull="$(curl -s -K "$WORK/hb.cfg" "$HB/service/token?service=harbor-registry&scope=repository:$TENANT/sample-app:pull" | jq -r '.token // empty' \
  | python3 -c 'import sys,json,base64; p=sys.stdin.read().strip().split(".")[1]; p+="="*(-len(p)%4); print(json.dumps([a for x in json.loads(base64.urlsafe_b64decode(p)).get("access") or [] for a in x.get("actions") or []]))' \
  2>/dev/null || true)"
expect "레지스트리 pull 권한 없음" "[]" "$pull"

# ---------------------------------------------------------------- GitHub App (테넌트 GitOps 저장소 쓰기)
log "== GitHub App telos-portal-$TELOS_PROFILE"
kv platform/portal/source-control privateKey > "$WORK/app.pem"
app_id="$(kv platform/portal/source-control appId)"
b64() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
now="$(date +%s)"
jh="$(printf '{"alg":"RS256","typ":"JWT"}' | b64)"; jp="$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) "$app_id" | b64)"
js="$(printf '%s.%s' "$jh" "$jp" | openssl dgst -sha256 -sign "$WORK/app.pem" | b64)"
printf 'Authorization: Bearer %s.%s.%s\nAccept: application/vnd.github+json\n' "$jh" "$jp" "$js" > "$WORK/gh.hdr"
rm -f "$WORK/app.pem"
expect "App 권한" '{"contents":"write","metadata":"read","pull_requests":"write"}' \
  "$(curl -s -H @"$WORK/gh.hdr" https://api.github.com/app | jq -c '.permissions' || true)"
inst="$(curl -s -H @"$WORK/gh.hdr" https://api.github.com/app/installations | jq -r '.[0].id // empty' || true)"
curl -s -X POST -H @"$WORK/gh.hdr" "https://api.github.com/app/installations/$inst/access_tokens" > "$WORK/gh.json" || true
printf 'Authorization: token %s\nAccept: application/vnd.github+json\n' "$(jq -r '.token // empty' "$WORK/gh.json")" > "$WORK/ghi.hdr"
rm -f "$WORK/gh.json"
repos="$(curl -s -H @"$WORK/ghi.hdr" https://api.github.com/installation/repositories | jq -c '[.repositories[].name] | sort' || true)"
# 기대 목록은 테넌트 원본(telos-gitops/tenants/*.yaml 의 gitopsRepo)에 플랫폼 카탈로그 telos-gitops 를 더해 만든다.
# 카탈로그 설치는 팀 등록 PR 때문이다(ADR 0032, 2026-11-28). 테넌트가 늘면 따라 늘어난다
GITOPS_DIR="${TELOS_GITOPS_DIR:-$ROOT_DIR/../telos-gitops}"
want_repos="$({ echo telos-gitops; for f in "$GITOPS_DIR"/tenants/*.yaml; do yq -r '.gitopsRepo // ""' "$f" \
  | sed -nE 's#.*/([^/]+)\.git$#\1#p'; done; } | jq -Rsc 'split("\n") | map(select(length > 0)) | sort')"
expect "설치 저장소는 플랫폼 카탈로그와 테넌트 GitOps 저장소만" "$want_repos" "$repos"
# 대조군: 설치 범위 밖의 비공개 저장소(샘플 앱 소스 저장소). 공개 저장소는 설치와 무관하게 200 이라 쓰지 않는다.
# telos-platform 은 2026-11-30 공개로 바뀌어 대조군에서 뺐다. 대조군이 비공개인지 인증 없는 조회로 먼저 확인한다(공개면 이 검사가 의미 없다)
CONTROL_REPO=alanhakhyeonsong/telos-sample-app
expect "범위 밖 대조군 저장소는 비공개 (인증 없이 404)" "404" "$(code "https://api.github.com/repos/$CONTROL_REPO")"
expect "범위 밖 저장소(telos-sample-app) 접근 거부" "404" "$(code -H @"$WORK/ghi.hdr" "https://api.github.com/repos/$CONTROL_REPO/contents/README.md")"
expect "deploy key 관리 거부" "403" "$(code -H @"$WORK/ghi.hdr" "https://api.github.com/repos/alanhakhyeonsong/telos-gitops-$TENANT/keys")"
expect "카탈로그 deploy key 관리 거부 (ADR 0032)" "403" "$(code -H @"$WORK/ghi.hdr" https://api.github.com/repos/alanhakhyeonsong/telos-gitops/keys)"
curl -s -o /dev/null -X DELETE -H @"$WORK/ghi.hdr" https://api.github.com/installation/token || true

# ---------------------------------------------------------------- 대상 클러스터 런타임 조회
log "== 대상 클러스터: 포털 런타임 조회 SA"
SA="system:serviceaccount:telos-portal:telos-portal-runtime"
can() { kctl "$CTX_TARGET" auth can-i "$@" --as="$SA" 2>/dev/null || true; }
expect "팀 앱 Pod 조회" "yes" "$(can list pods -n "$APP_NS")"
expect "팀 앱 Pod 로그" "yes" "$(can get pods --subresource=log -n "$APP_NS")"
expect "팀 앱 이벤트" "yes" "$(can list events -n "$APP_NS")"
expect "팀 앱 Deployment" "yes" "$(can list deployments.apps -n "$APP_NS")"
# 점진 배포 (ADR 0035): 블루그린 쿼터 경고, Rollout 레플리카 조회. 읽기만
expect "팀 앱 ResourceQuota" "yes" "$(can list resourcequotas -n "$APP_NS")"
expect "팀 앱 Rollout" "yes" "$(can list rollouts.argoproj.io -n "$APP_NS")"
expect "ResourceQuota 변경 거부" "no" "$(can update resourcequotas -n "$APP_NS")"
expect "Rollout 변경 거부" "no" "$(can patch rollouts.argoproj.io -n "$APP_NS")"
expect "Secret 거부" "no" "$(can get secrets -n "$APP_NS")"
expect "exec 거부" "no" "$(can create pods --subresource=exec -n "$APP_NS")"
expect "Pod 삭제 거부" "no" "$(can delete pods -n "$APP_NS")"
expect "플랫폼 네임스페이스 거부" "no" "$(can list pods -n telos-gateway)"
expect "전체 네임스페이스 거부" "no" "$(can list pods -A)"
rb() { # 이름 역할 SA SA네임스페이스 → 서버 dry-run 결과 (프로비저너 SA 로)
  printf 'apiVersion: rbac.authorization.k8s.io/v1\nkind: RoleBinding\nmetadata: { name: %s, namespace: %s }\nroleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: %s }\nsubjects: [ { kind: ServiceAccount, name: %s, namespace: %s } ]\n' \
    "$1" "$APP_NS" "$2" "$3" "$4" > "$WORK/rb.yaml"
  kctl "$CTX_TARGET" apply --dry-run=server --server-side --force-conflicts --field-manager=telos-provisioner-verify \
    -f "$WORK/rb.yaml" --as=system:serviceaccount:telos-portal:telos-provisioner 2>&1 || true
}
if [[ "$(rb telos-portal-runtime-read telos-portal-runtime-read telos-portal-runtime telos-portal)" == *"serverside-applied"* ]]; then
  pass "프로비저너 런타임 RoleBinding 정상 모양 허용"; else fail "프로비저너 런타임 RoleBinding 정상 모양 허용"; fi
if [[ "$(rb telos-portal-runtime-read telos-portal-runtime-read default "$APP_NS")" == *"denied request"* ]]; then
  pass "런타임 역할을 다른 SA 에게 묶기 거부 (VAP)"; else fail "런타임 역할을 다른 SA 에게 묶기 거부 (VAP)"; fi
if [[ "$(rb telos-portal-runtime-read2 telos-portal-runtime-read telos-portal-runtime telos-portal)" == *"denied request"* ]]; then
  pass "다른 이름 RoleBinding 거부 (VAP)"; else fail "다른 이름 RoleBinding 거부 (VAP)"; fi
if [[ "$(rb telos-portal-runtime-read2 cluster-admin telos-portal-runtime telos-portal)" == *"forbidden"* ]]; then
  pass "cluster-admin 묶기 거부 (bind 제한)"; else fail "cluster-admin 묶기 거부 (bind 제한)"; fi

log "== 결과: PASS $passed, FAIL $failed"
[[ "$failed" -eq 0 ]]
