#!/usr/bin/env bash
# 프로비저너 로컬 실행 (5-4, ADR 0022, design.md §3.14.1).
#   1. telos-portal 의 portal-app 실행 파일을 만든다 (Gradle, 바뀐 것이 없으면 그대로)
#   2. provisioner-login.sh 로 머신 신원을 준비한다 (래핑 secret_id, 프로비저너 SA kubeconfig)
#   3. OpenBao·Harbor·Keycloak 에 port-forward 를 열고 portal-app 을 127.0.0.1 빈 포트로 띄운다
#   4. 관리 API 를 한 번 호출하고 단계별 결과를 출력한 뒤 portal-app 을 내린다
# 사용: provision.sh [대상] [드라이런]
#   대상: all (기본) | tenants/<tenant> | tenants/<tenant>/apps/<app>
#   드라이런: true (기본, 차이만 보고) | false (적용)
# TELOS_PORTAL_DIR: telos-portal 작업 사본 (기본: 작업 공간의 telos-portal)
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd jq "brew install jq"
guard_kubeconfig

# portal-app 은 JDK 25 로 빌드·실행한다 (5-5, 가상 스레드). TELOS_JAVA_HOME > macOS java_home -v 25 > PATH 의 java 순서
JAVA_HOME_25="${TELOS_JAVA_HOME:-}"
if [[ -z "$JAVA_HOME_25" && -x /usr/libexec/java_home ]]; then
  JAVA_HOME_25="$(/usr/libexec/java_home -v 25 2>/dev/null || true)"
fi
if [[ -n "$JAVA_HOME_25" ]]; then
  JAVA_BIN="$JAVA_HOME_25/bin/java"
else
  JAVA_BIN="$(command -v java || true)"
fi
[[ -n "$JAVA_BIN" && -x "$JAVA_BIN" ]] || die "JDK 25 를 찾지 못했습니다. 설치하거나 TELOS_JAVA_HOME 을 지정하세요"
JAVA_MAJOR="$("$JAVA_BIN" -XshowSettings:properties -version 2>&1 | sed -n 's/^ *java.specification.version = //p')"
[[ "${JAVA_MAJOR:-0}" -ge 25 ]] 2>/dev/null || die "JDK 25 이상이 필요합니다 ($JAVA_BIN: ${JAVA_MAJOR:-알 수 없음})"
readonly JAVA_BIN

readonly TARGET="${1:-all}"
readonly DRY_RUN="${2:-true}"
PORTAL_DIR="${TELOS_PORTAL_DIR:-$ROOT_DIR/../telos-portal}"
readonly PORTAL_DIR
readonly OUT_DIR="$TELOS_STATE_DIR/provisioner"
readonly APP_LOG="$OUT_DIR/portal-app.log"

[[ "$TARGET" =~ ^(all|tenants/[a-z0-9-]+|tenants/[a-z0-9-]+/apps/[a-z0-9-]+)$ ]] \
  || die "대상은 all, tenants/<tenant>, tenants/<tenant>/apps/<app> 중 하나입니다 (입력: $TARGET)"
[[ "$DRY_RUN" == "true" || "$DRY_RUN" == "false" ]] || die "드라이런은 true 또는 false 입니다 (입력: $DRY_RUN)"
[[ -x "$PORTAL_DIR/gradlew" ]] || die "telos-portal 작업 사본이 없습니다 ($PORTAL_DIR). TELOS_PORTAL_DIR 로 지정하세요"

log "portal-app 실행 파일 (Gradle bootJar)"
(cd "$PORTAL_DIR" && ./gradlew -q :portal-app:bootJar) || die "portal-app 빌드 실패"
readonly APP_JAR="$PORTAL_DIR/portal-app/build/libs/app.jar"
[[ -s "$APP_JAR" ]] || die "$APP_JAR 가 없습니다"

log "프로비저너 머신 신원 준비"
"$ROOT_DIR/scripts/provisioner-login.sh"

APP_PID=""
cleanup() {
  if [[ -n "$APP_PID" ]]; then
    kill "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
  fi
  pf_close_all
}
trap cleanup EXIT

pf_open OB "$TELOS_CTX_MGMT" telos-openbao svc/openbao 8200
pf_open HB "$TELOS_CTX_MGMT" telos-harbor svc/harbor-core 80
pf_open KC "$TELOS_CTX_MGMT" telos-keycloak svc/keycloak-keycloakx-http 80

PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
(umask 077; : > "$APP_LOG")
log "portal-app 시작 (127.0.0.1:$PORT, 로그 $APP_LOG)"
TELOS_OPENBAO_URL="$OB" TELOS_HARBOR_URL="$HB" TELOS_KEYCLOAK_URL="$KC" \
  TELOS_PROVISIONER_DIR="$OUT_DIR" TELOS_STATE_DIR="$TELOS_STATE_DIR" TELOS_PORTAL_PORT="$PORT" \
  SPRING_PROFILES_ACTIVE=local "$JAVA_BIN" -jar "$APP_JAR" >> "$APP_LOG" 2>&1 &
APP_PID=$!

ready=""
for _ in $(seq 1 90); do
  kill -0 "$APP_PID" 2>/dev/null || die "portal-app 이 시작 중에 끝났습니다. $APP_LOG 를 확인하세요"
  if curl -s -o /dev/null "http://127.0.0.1:$PORT/"; then ready=1; break; fi
  sleep 1
done
[[ -n "$ready" ]] || die "portal-app 이 90초 안에 뜨지 않았습니다. $APP_LOG 를 확인하세요"

log "대조: $TARGET (dryRun=$DRY_RUN)"
RESP="$(mktemp "$OUT_DIR/response.XXXXXX")"
code="$(curl -s -o "$RESP" -w '%{http_code}' -X POST "http://127.0.0.1:$PORT/internal/provisioner/$TARGET?dryRun=$DRY_RUN" || true)"

# 응답에는 비밀값이 없다 (단계 이름, 결과, 사람이 읽는 설명)
jq -r '
  (if has("reports") then .reports[] else . end)
  | "== \(.target) changed=\(.changed)",
    (.steps[] | "  \(.step) \(.outcome)\(if .detail then " - " + .detail else "" end)"),
    (if .failure then "  실패 \(.failure.step) \(.failure.code): \(.failure.message)" else empty end)
' "$RESP" 2>/dev/null || cat "$RESP"
rm -f "$RESP"

case "$code" in
  200) log "결과: 성공 (HTTP 200)" ;;
  422) die "결과: 실패한 대상이 있습니다 (HTTP 422). 위 실패 줄과 $APP_LOG 를 확인하세요" ;;
  *) die "결과: HTTP ${code:-없음}. $APP_LOG 를 확인하세요" ;;
esac
