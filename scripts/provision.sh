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
# Spring 프로필은 local(관리 API, provisioner 묶음)과 provisioner-<프로필>(클러스터·도메인·CA 파일 등 프로필 값)이다 (N6 계약)
# 적용 잠금 (ADR 0033): 클러스터 안 프로비저너와 같은 Lease(Management app-platform-portal-provisioner/telos-provisioner-apply)를
#   portal-app 이 잡고 놓는다. 이 스크립트는 켜기 여부와 보유자 이름만 넘긴다. 다른 보유자가 있으면 409 와 보유자를 보이고 멈춘다
#   TELOS_PROVISIONER_LEASE: true 면 적용(DRY_RUN=false) 때 Lease 를 잡는다 (기본 false. Lease 권한이 생긴 뒤 켠다, ADR 0033 활성화 순서)
#   TELOS_PROVISIONER_LEASE_HOLDER: 보유자 이름 (기본 local:<로그인 이름>. 클러스터 안은 pod:<Pod 이름>)
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd jq "brew install jq"
guard_kubeconfig

JAVA_BIN="$(java25_bin)"
readonly JAVA_BIN

readonly TARGET="${1:-all}"
readonly DRY_RUN="${2:-true}"
PORTAL_DIR="${TELOS_PORTAL_DIR:-$ROOT_DIR/../telos-portal}"
readonly PORTAL_DIR
readonly OUT_DIR="$TELOS_STATE_DIR/provisioner"
readonly APP_LOG="$OUT_DIR/portal-app.log"
readonly LEASE_ON="${TELOS_PROVISIONER_LEASE:-false}"
# Lease holderIdentity 는 클러스터 오브젝트에 남는다. 이름에 쓸 수 있는 문자만 남긴다
LEASE_HOLDER="${TELOS_PROVISIONER_LEASE_HOLDER:-local:$(id -un | tr -c 'a-zA-Z0-9._-' '-' | cut -c1-40)}"
readonly LEASE_HOLDER

[[ "$TARGET" =~ ^(all|tenants/[a-z0-9-]+|tenants/[a-z0-9-]+/apps/[a-z0-9-]+)$ ]] \
  || die "대상은 all, tenants/<tenant>, tenants/<tenant>/apps/<app> 중 하나입니다 (입력: $TARGET)"
[[ "$DRY_RUN" == "true" || "$DRY_RUN" == "false" ]] || die "드라이런은 true 또는 false 입니다 (입력: $DRY_RUN)"
[[ "$LEASE_ON" == "true" || "$LEASE_ON" == "false" ]] || die "TELOS_PROVISIONER_LEASE 는 true 또는 false 입니다 (입력: $LEASE_ON)"
[[ "$LEASE_HOLDER" =~ ^local:[a-zA-Z0-9._-]+$ ]] || die "TELOS_PROVISIONER_LEASE_HOLDER 는 local:<이름> 형식입니다 (입력: $LEASE_HOLDER)"
[[ -x "$PORTAL_DIR/gradlew" ]] || die "telos-portal 작업 사본이 없습니다 ($PORTAL_DIR). TELOS_PORTAL_DIR 로 지정하세요"
# 프로비저너 설정 ca-cert-file 이 가리키는 파일 (빌드 네임스페이스 ConfigMap 의 ca.crt). 없으면 대조가 실행 중에 실패한다
CA_FILE="$(build_ca_file)"
readonly CA_FILE
[[ -s "$CA_FILE" ]] || die "신뢰 CA 번들이 없습니다 ($CA_FILE). make bootstrap 또는 make configure 를 먼저 실행하세요"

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
log "portal-app 시작 (127.0.0.1:$PORT, 로그 $APP_LOG, 적용 잠금 Lease=$LEASE_ON)"
TELOS_PROVISIONER_LEASE="$LEASE_ON" TELOS_PROVISIONER_LEASE_HOLDER="$LEASE_HOLDER" \
  TELOS_OPENBAO_URL="$OB" TELOS_HARBOR_URL="$HB" TELOS_KEYCLOAK_URL="$KC" \
  TELOS_PROVISIONER_DIR="$OUT_DIR" TELOS_STATE_DIR="$TELOS_STATE_DIR" TELOS_PORTAL_PORT="$PORT" \
  SPRING_PROFILES_ACTIVE="local,provisioner-$TELOS_PROFILE" "$JAVA_BIN" -jar "$APP_JAR" >> "$APP_LOG" 2>&1 &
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

# 응답에는 비밀값이 없다 (단계 이름, 결과, 사람이 읽는 설명). 409 는 보고서가 아니라 오류 응답(code, detail 에 보유자)이다
if [[ "$code" == "409" ]]; then
  msg="$(jq -r '"\(.code // "") \(.detail // "")"' "$RESP" 2>/dev/null || cat "$RESP")"
  rm -f "$RESP"
  die "결과: 다른 대조 적용이 진행 중입니다 (HTTP 409). $msg"
fi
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

# 적용(전체 대상)이 성공했으면 이미지가 레지스트리에 없는 앱의 첫 빌드를 건다 (재검증 작업 2). TELOS_FIRST_BUILD=false 면 건너뛴다
if [[ "$DRY_RUN" == "false" && "$TARGET" == "all" && "${TELOS_FIRST_BUILD:-true}" == "true" ]]; then
  pf_close_all
  "$ROOT_DIR/scripts/ci-first-build.sh" false
fi
