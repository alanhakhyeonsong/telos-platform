#!/usr/bin/env bash
# 포털 BFF 로컬 개발 실행 (5-5 P2~P6, design.md §3.11.5). Management 배포(P7) 전까지 운영자 Mac 에서 띄운다.
#   1. telos-portal 의 portal-app 실행 파일을 만든다 (Gradle, 바뀐 것이 없으면 그대로)
#   2. 운영자 OpenBao 세션으로 AppRole telos-portal 의 secret_id 를 래핑 발급하고 풀어 로그인한다
#   3. KV kv/platform/portal/* 에서 DB 비밀번호, OIDC client secret, 배포 기록 조회 계정(Jenkins·Argo CD 조회, GitHub App)을 읽어
#      configtree 디렉토리(0700, 파일 0600)에 둔다.
#      값은 화면·로그·프로세스 인자·환경 변수에 남기지 않는다. 포털 토큰은 읽은 뒤 바로 폐기한다
#   4. 대상 클러스터 런타임 조회용 kubeconfig(포털 런타임 조회 SA 의 8시간 토큰)를 만들고, PostgreSQL·Jenkins·Argo CD·Harbor 에 port-forward 를 열고 portal-app 을 프로필 portal-dev-<프로필>(local, nhncloud) 로 127.0.0.1:<localDevPort> 에 띄운다 (Ctrl-C 로 끝낸다)
#   5. JVM 은 신뢰 CA 번들(profile-ca 는 프로필 CA, acme-dnsplus 는 Let's Encrypt 루트)을 더한 신뢰 저장소를 쓴다
#   6. 인가 정책은 telos-gitops 작업 사본의 iam/ 을 읽는다 (바꾸면 30초 안에 다시 읽는다)
#   7. 인자 true(make portal-dev PROVISIONER=true)면 프로비저너도 켠다 (5-5 P5g, D2): provisioner-login.sh 로 머신 신원(래핑 secret_id,
#      프로비저너 SA kubeconfig)을 준비하고 프로필 portal-dev-<프로필>,provisioner 로 띄운다(portal-dev-<프로필> 이 provisioner-<프로필> 을 묶는다). 운영 > 대조 실행(/api/platform)과
#      팀 관리자 앱 대조(/api/teams/.../reconcile)가 이때만 동작한다(꺼져 있으면 503 PROVISIONER_DISABLED).
#      인증 없는 관리 API(/internal/provisioner)는 이 실행에서 열리지 않는다(make provision 전용)
#   8. 둘째 인자 true(make portal-dev WEB=true)면 FE 개발 서버(Vite)를 127.0.0.1:<localDevPort> 에 띄우고 portal-app 은 <localDevPort+1> 로 옮긴다.
#      Vite 가 /api·/oauth2·/login·/logout 을 portal-app 으로 넘긴다(Management 의 Gateway 와 같은 모양). Keycloak redirect URI 는
#      <localDevPort> 그대로라 Keycloak 설정을 바꾸지 않는다. 로그인 뒤 FE 첫 화면(/)으로 온다. Node 는 frontend/mise.toml 버전이다
# 브라우저: http://127.0.0.1:<localDevPort>/oauth2/authorization/keycloak 로 로그인하면 /api/me 로 돌아온다 (WEB=true 면 http://127.0.0.1:<localDevPort>/)
# 먼저: make configure (운영자 OpenBao 세션 $TELOS_STATE_DIR/openbao/operator-token)
# TELOS_PORTAL_DIR: telos-portal 작업 사본 (기본: 작업 공간의 telos-portal)
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd jq "brew install jq"
guard_kubeconfig

JAVA_BIN="$(java25_bin)"
readonly JAVA_BIN
KEYTOOL="$(dirname "$JAVA_BIN")/keytool"
readonly KEYTOOL
PORTAL_DIR="${TELOS_PORTAL_DIR:-$ROOT_DIR/../telos-portal}"
readonly PORTAL_DIR
readonly OPERATOR_TOKEN="$TELOS_STATE_DIR/openbao/operator-token"
readonly OUT_DIR="$TELOS_STATE_DIR/portal"
readonly APP_LOG="$OUT_DIR/portal-dev.log"
readonly PORTAL_YAML="$ROOT_DIR/profiles/$TELOS_PROFILE/portal.yaml"
readonly WITH_PROVISIONER="${1:-false}"
readonly WITH_WEB="${2:-false}"
readonly PROVISIONER_DIR="$TELOS_STATE_DIR/provisioner"
# 인가 정책 원본 (5-5 P3). 로컬 개발은 telos-gitops 작업 사본의 iam/ 을 읽는다 (Management 배포는 ConfigMap 마운트)
POLICY_DIR="${TELOS_GITOPS_DIR:-$ROOT_DIR/../telos-gitops}/iam"
readonly POLICY_DIR

[[ "$WITH_PROVISIONER" == "true" || "$WITH_PROVISIONER" == "false" ]] || die "PROVISIONER 는 true 또는 false 입니다 (입력: $WITH_PROVISIONER)"
[[ "$WITH_WEB" == "true" || "$WITH_WEB" == "false" ]] || die "WEB 은 true 또는 false 입니다 (입력: $WITH_WEB)"
[[ -x "$PORTAL_DIR/gradlew" ]] || die "telos-portal 작업 사본이 없습니다 ($PORTAL_DIR). TELOS_PORTAL_DIR 로 지정하세요"
[[ -d "$POLICY_DIR" ]] || die "인가 정책 디렉토리가 없습니다 ($POLICY_DIR). TELOS_GITOPS_DIR 로 telos-gitops 작업 사본을 지정하세요"
[[ -s "$OPERATOR_TOKEN" ]] || die "$OPERATOR_TOKEN 이 없습니다. make configure 로 운영자 세션을 먼저 만드세요"
DEV_PORT="$(sed -n 's/^localDevPort: *\([0-9]*\).*/\1/p' "$PORTAL_YAML" 2>/dev/null || true)"
DEV_PORT="${DEV_PORT:-18080}"
readonly DEV_PORT
if lsof -nP -iTCP:"$DEV_PORT" -sTCP:LISTEN >/dev/null 2>&1; then
  die "127.0.0.1:$DEV_PORT 를 이미 쓰고 있습니다 (Keycloak redirect URI 가 이 포트로 고정돼 있다)"
fi
# 브라우저가 보는 포트(DEV_PORT)는 그대로 두고, FE 를 함께 띄우면 portal-app 은 바로 다음 포트다
if [[ "$WITH_WEB" == "true" ]]; then
  API_PORT=$((DEV_PORT + 1))
  if lsof -nP -iTCP:"$API_PORT" -sTCP:LISTEN >/dev/null 2>&1; then
    die "127.0.0.1:$API_PORT 를 이미 쓰고 있습니다 (WEB=true 에서 portal-app 포트)"
  fi
  readonly WEB_DIR="$PORTAL_DIR/frontend"
  [[ -f "$WEB_DIR/package-lock.json" ]] || die "FE 작업 사본이 없습니다 ($WEB_DIR)"
  WEB_NODE="$(sed -n 's/^node *= *"\([0-9.]*\)".*/\1/p' "$WEB_DIR/mise.toml")"
  [[ -n "$WEB_NODE" ]] || die "$WEB_DIR/mise.toml 에 node 버전이 없습니다"
  readonly WEB_NODE
  POST_LOGIN_PATH="/"
else
  API_PORT="$DEV_PORT"
  POST_LOGIN_PATH="/api/me"
fi
readonly API_PORT POST_LOGIN_PATH

log "portal-app 실행 파일 (Gradle bootJar)"
(cd "$PORTAL_DIR" && ./gradlew -q :portal-app:bootJar) || die "portal-app 빌드 실패"
readonly APP_JAR="$PORTAL_DIR/portal-app/build/libs/app.jar"
[[ -s "$APP_JAR" ]] || die "$APP_JAR 가 없습니다"

(umask 077; mkdir -p "$OUT_DIR")
chmod 700 "$OUT_DIR"
WORK="$(mktemp -d "$OUT_DIR/dev.XXXXXX")"
chmod 700 "$WORK"
readonly SECRETS_DIR="$WORK/secrets"
# 실행 중에 IDE·Gradle 이 app.jar 를 다시 만들면 실행 중인 JVM 이 jar 안 클래스를 잃는다(2026-11-24). 작업 디렉토리 사본으로 실행한다
cp "$APP_JAR" "$WORK/app.jar"
(umask 077; mkdir -p "$SECRETS_DIR")

APP_PID=""
WEB_PID=""
cleanup() {
  if [[ -n "$WEB_PID" ]]; then
    kill "$WEB_PID" 2>/dev/null || true
    wait "$WEB_PID" 2>/dev/null || true
  fi
  if [[ -n "$APP_PID" ]]; then
    kill "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
  pf_close_all
}
trap cleanup EXIT INT TERM

pf_open OB "$TELOS_CTX_MGMT" telos-openbao svc/openbao 8200

log "OpenBao: AppRole telos-portal 로그인 (운영자 세션으로 secret_id 래핑 발급)"
(umask 077; printf 'X-Vault-Token: %s\nX-Vault-Wrap-TTL: 5m\n' "$(tr -d '\n' < "$OPERATOR_TOKEN")" > "$WORK/op.hdr")
wrap="$(curl -s -X POST -H @"$WORK/op.hdr" "$OB/v1/auth/approle/role/telos-portal/secret-id" | jq -r '.wrap_info.token // empty' || true)"
rm -f "$WORK/op.hdr"
[[ -n "$wrap" ]] || die "secret_id 발급 실패 (운영자 세션이 만료됐으면 make configure 또는 scripts/openbao-ansible-login.sh)"
(umask 077; printf 'X-Vault-Token: %s\n' "$wrap" > "$WORK/wrap.hdr")
unset wrap
curl -s -X POST -H @"$WORK/wrap.hdr" "$OB/v1/sys/wrapping/unwrap" \
  | jq '{role_id: "telos-portal", secret_id: .data.secret_id}' > "$WORK/login.json"
token="$(curl -s -X POST --data @"$WORK/login.json" "$OB/v1/auth/approle/login" | jq -r '.auth.client_token // empty' || true)"
rm -f "$WORK/wrap.hdr" "$WORK/login.json"
[[ -n "$token" ]] || die "AppRole telos-portal 로그인 실패"
(umask 077; printf 'X-Vault-Token: %s\n' "$token" > "$WORK/ob.hdr")
unset token

kv_to_file() { # KV경로 속성 파일이름(=Spring 속성 이름)
  local v
  v="$(curl -s -H @"$WORK/ob.hdr" "$OB/v1/kv/data/$1" | jq -r ".data.data.$2 // empty" || true)"
  [[ -n "$v" ]] || die "KV $1 의 $2 를 읽지 못했습니다 (make configure 로 포털 비밀값을 먼저 넣으세요)"
  (umask 077; printf '%s' "$v" > "$SECRETS_DIR/$3")
}
kv_to_file platform/portal/database password spring.datasource.password
kv_to_file platform/portal/oidc clientSecret spring.security.oauth2.client.registration.keycloak.client-secret
# 배포 기록 주기 조회 (5-5 P4): 도구마다 따로인 포털 조회 계정 (design.md §3.11.4)
kv_to_file platform/portal/ci-engine/read clientId telos.portal.delivery.ci-engine.client-id
kv_to_file platform/portal/ci-engine/read clientSecret telos.portal.delivery.ci-engine.client-secret
# 빌드 실행·중단 전용 계정 (5-5 P5b, ADR 0017: 조회와 실행 분리)
kv_to_file platform/portal/ci-engine/run clientId telos.portal.delivery.ci-engine-run.client-id
kv_to_file platform/portal/ci-engine/run clientSecret telos.portal.delivery.ci-engine-run.client-secret
kv_to_file platform/portal/gitops-cd/read clientId telos.portal.delivery.gitops-cd.client-id
kv_to_file platform/portal/gitops-cd/read clientSecret telos.portal.delivery.gitops-cd.client-secret
kv_to_file platform/portal/source-control appId telos.portal.delivery.source-control.app-id
kv_to_file platform/portal/source-control privateKey telos.portal.delivery.source-control.private-key
# 이미지 조회 robot (5-5 P5c, 읽기 전용)
kv_to_file platform/portal/container-registry/read username telos.portal.delivery.container-registry.username
kv_to_file platform/portal/container-registry/read password telos.portal.delivery.container-registry.password
# 도구 이벤트 수신 토큰 (5-5 P4). 출처마다 따로다. 로컬 개발에서는 운영자가 curl 로 이벤트를 흉내 낼 때 쓴다
kv_to_file platform/portal/webhook/ci-engine token telos.portal.hooks.ci-engine-token
kv_to_file platform/portal/webhook/gitops-cd token telos.portal.hooks.gitops-cd-token
kv_to_file platform/portal/webhook/alerting token telos.portal.hooks.alerting-token
curl -s -o /dev/null -X POST -H @"$WORK/ob.hdr" "$OB/v1/auth/token/revoke-self" || true
rm -f "$WORK/ob.hdr"

CA_FILE="$(trust_ca_file)"
readonly CA_FILE
[[ -s "$CA_FILE" ]] || die "신뢰 CA 번들이 없습니다 ($CA_FILE). make bootstrap 또는 make configure 를 먼저 실행하세요"
log "JVM 신뢰 저장소 (JDK cacerts + $CA_FILE)"
JAVA_HOME_25="$(cd "$(dirname "$JAVA_BIN")/.." && pwd)"
cp "$JAVA_HOME_25/lib/security/cacerts" "$WORK/truststore.p12"
chmod 600 "$WORK/truststore.p12"
# 번들에 인증서가 여러 개일 수 있다 (Let's Encrypt X1·X2). keytool 은 파일의 첫 인증서만 읽으므로 하나씩 나눠 넣는다.
# JDK 기본 cacerts 비밀번호(changeit)는 공개된 기본값이다. 신뢰 저장소에는 공개 인증서만 있다
awk -v dir="$WORK" '/-----BEGIN CERTIFICATE-----/{n++} n{print > (dir "/trust-" n ".pem")}' "$CA_FILE"
ca_count=0
for pem in "$WORK"/trust-*.pem; do
  [[ -s "$pem" ]] || continue
  ca_count=$((ca_count + 1))
  "$KEYTOOL" -importcert -noprompt -alias "telos-trust-$ca_count" -file "$pem" \
    -keystore "$WORK/truststore.p12" -storepass changeit >/dev/null 2>&1 || die "$pem 을 신뢰 저장소에 넣지 못했습니다"
  rm -f "$pem"
done
[[ "$ca_count" -gt 0 ]] || die "$CA_FILE 에 인증서가 없습니다"

# 런타임 조회 (5-5 P5d): 대상 클러스터마다 포털 런타임 조회 SA(telos-portal/telos-portal-runtime)의 짧은 토큰으로 전용 kubeconfig 를 만든다.
# 서버·CA 는 프로필 kubeconfig 에서, 사용자는 SA 토큰. 토큰은 파일로만 옮기고 작업 디렉토리와 함께 지운다. SA 가 없는 클러스터는 건너뛴다
readonly RUNTIME_KUBECONFIG="$WORK/runtime-kubeconfig"
readonly RUNTIME_TOKEN_TTL="8h"
(umask 077; : > "$RUNTIME_KUBECONFIG")
runtime_clusters=""
for cluster in "${TELOS_CLUSTERS[@]}"; do
  ctx="$(ctx_of "$cluster")"
  if ! kctl "$ctx" -n telos-portal get serviceaccount telos-portal-runtime >/dev/null 2>&1; then
    continue
  fi
  (umask 077; kctl "$ctx" -n telos-portal create token telos-portal-runtime --duration="$RUNTIME_TOKEN_TTL" | tr -d '\n' > "$WORK/runtime.tok")
  [[ -s "$WORK/runtime.tok" ]] || die "$ctx 런타임 조회 SA 토큰 발급 실패"
  cluster_json="$(kubectl --kubeconfig "$KUBECONFIG" config view --raw --minify --context "$ctx" -o json | jq -c '.clusters[0].cluster')"
  CTX="$ctx" CL="$cluster_json" TOKFILE="$WORK/runtime.tok" yq -i '
    .apiVersion = "v1" | .kind = "Config" |
    .clusters += [{"name": strenv(CTX), "cluster": (strenv(CL) | from_json)}] |
    .users += [{"name": strenv(CTX), "user": {"token": load_str(strenv(TOKFILE))}}] |
    .contexts += [{"name": strenv(CTX), "context": {"cluster": strenv(CTX), "user": strenv(CTX)}}]
  ' "$RUNTIME_KUBECONFIG"
  rm -f "$WORK/runtime.tok"
  runtime_clusters="$runtime_clusters $cluster"
  log "런타임 조회: $ctx SA telos-portal/telos-portal-runtime 토큰 ($RUNTIME_TOKEN_TTL)"
done
[[ -n "$runtime_clusters" ]] || log "런타임 조회: 포털 런타임 조회 SA 가 있는 대상 클러스터가 없어 끈다"

# 프로비저너 (선택). 머신 신원은 make provision 과 같다: 래핑 secret_id(15분, 1회용, 기동 때 풀고 지운다)와 프로비저너 SA 토큰 kubeconfig
profiles="portal-dev-$TELOS_PROFILE"
if [[ "$WITH_PROVISIONER" == "true" ]]; then
  log "프로비저너 머신 신원 준비 (대조 실행을 켠다)"
  "$ROOT_DIR/scripts/provisioner-login.sh"
  pf_open KC "$TELOS_CTX_MGMT" telos-keycloak svc/keycloak-keycloakx-http 80
  profiles="portal-dev-$TELOS_PROFILE,provisioner"
fi

pf_open PG "$TELOS_CTX_MGMT" telos-postgresql svc/telos-postgresql-rw 5432
pf_open JK "$TELOS_CTX_MGMT" telos-jenkins svc/jenkins 8080
pf_open AC "$TELOS_CTX_MGMT" telos-argocd svc/argocd-server 80
pf_open HB "$TELOS_CTX_MGMT" telos-harbor svc/harbor-core 80

(umask 077; : > "$APP_LOG")
log "portal-app 시작 (http://127.0.0.1:$API_PORT, 프로필 $profiles, 로그 $APP_LOG)"
TELOS_PORTAL_PORT="$API_PORT" TELOS_PORTAL_DB_PORT="${PG##*:}" TELOS_PORTAL_SECRETS_DIR="$SECRETS_DIR" TELOS_PORTAL_POLICY_DIR="$POLICY_DIR" \
  TELOS_JENKINS_URL="$JK" TELOS_ARGOCD_URL="$AC" TELOS_HARBOR_URL="$HB" \
  TELOS_PORTAL_RUNTIME_KUBECONFIG="${runtime_clusters:+$RUNTIME_KUBECONFIG}" \
  TELOS_OPENBAO_URL="$OB" TELOS_KEYCLOAK_URL="${KC:-}" TELOS_PROVISIONER_DIR="$PROVISIONER_DIR" TELOS_STATE_DIR="$TELOS_STATE_DIR" \
  TELOS_PORTAL_POST_LOGIN_PATH="$POST_LOGIN_PATH" TELOS_DOMAIN="$TELOS_DOMAIN" SPRING_PROFILES_ACTIVE="$profiles" \
  "$JAVA_BIN" -Djavax.net.ssl.trustStore="$WORK/truststore.p12" -Djavax.net.ssl.trustStoreType=PKCS12 \
  -Djavax.net.ssl.trustStorePassword=changeit -jar "$WORK/app.jar" >> "$APP_LOG" 2>&1 &
APP_PID=$!

ready=""
for _ in $(seq 1 60); do
  if ! kill -0 "$APP_PID" 2>/dev/null; then break; fi
  if [[ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$API_PORT/api/me" || true)" == "401" ]]; then ready=1; break; fi
  sleep 2
done
if [[ -z "$ready" ]]; then
  tail -n 40 "$APP_LOG" >&2 || true
  die "portal-app 이 뜨지 않았습니다 (로그 $APP_LOG)"
fi
# 비밀값 파일은 기동 때 읽었으므로 지운다 (configtree 는 기동 때만 읽는다)
rm -rf "$SECRETS_DIR"

if [[ "$WITH_WEB" == "true" ]]; then
  readonly WEB_LOG="$OUT_DIR/portal-web.log"
  (umask 077; : > "$WEB_LOG")
  if [[ ! -d "$WEB_DIR/node_modules" ]]; then
    log "FE 의존성 설치 (npm ci, package-lock.json 그대로)"
    (cd "$WEB_DIR" && mise x "node@$WEB_NODE" -- npm ci >> "$WEB_LOG" 2>&1) || die "npm ci 실패 (로그 $WEB_LOG)"
  fi
  log "FE 개발 서버 시작 (http://127.0.0.1:$DEV_PORT → API 127.0.0.1:$API_PORT, 로그 $WEB_LOG)"
  (cd "$WEB_DIR" && TELOS_PORTAL_API="http://127.0.0.1:$API_PORT" TELOS_PORTAL_WEB_PORT="$DEV_PORT" \
    exec mise x "node@$WEB_NODE" -- npx vite >> "$WEB_LOG" 2>&1) &
  WEB_PID=$!
  web_ready=""
  for _ in $(seq 1 30); do
    if ! kill -0 "$WEB_PID" 2>/dev/null; then break; fi
    if [[ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DEV_PORT/api/me" || true)" == "401" ]]; then web_ready=1; break; fi
    sleep 1
  done
  if [[ -z "$web_ready" ]]; then
    tail -n 40 "$WEB_LOG" >&2 || true
    die "FE 개발 서버가 뜨지 않았습니다 (로그 $WEB_LOG)"
  fi
  log "준비됨: http://127.0.0.1:$DEV_PORT 를 열면 로그인 화면이다 (끝내려면 Ctrl-C)"
else
  log "준비됨: 미인증 /api/me → 401. 로그인: http://127.0.0.1:$DEV_PORT/oauth2/authorization/keycloak (끝내려면 Ctrl-C)"
fi
wait "$APP_PID"
