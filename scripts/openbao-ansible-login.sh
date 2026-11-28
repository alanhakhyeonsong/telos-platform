#!/usr/bin/env bash
# make bootstrap·configure 앞에서 Ansible 의 OpenBao 신원을 준비한다 (ADR 0020, Runbook R5). 모든 프로필 (2026-11-28 nhncloud 도 켬).
# 운영자 OIDC 로그인은 port-forward 주소로 하고 콜백은 http://localhost:8250/oidc/callback 이다 (secrets_openbao_baseline oidc.yml 허용 목록).
#   1. 운영자 OpenBao 토큰(OIDC, operate)을 확인한다. 없거나 만료됐으면 브라우저 로그인(bao login -method=oidc)을 띄운다.
#      토큰은 세션(8시간) 동안 $TELOS_STATE_DIR/openbao/operator-token (0600)에 둔다. secret_id 발급 외 권한이 없다.
#   2. 그 토큰으로 AppRole telos-ansible 의 secret_id 를 응답 래핑(15분)으로 발급해 ansible-secret-id.wrap (0600)에 둔다.
#      Ansible(secrets_openbao_baseline)이 풀어 로그인하고 파일을 지운다. secret_id 는 1회용이다.
# TELOS_OPENBAO_LOGIN_FOR: bootstrap 이면(make bootstrap) 기반 설정 토큰을 폐기한 OpenBao 에서 멈춘다. AppRole 토큰(30분, 최대 1시간)과
#   래핑 secret_id(15분)는 단계 부트스트랩 전체보다 짧아 중간 단계에서 끊긴다. 도구 설정은 make configure, 처음부터는 정리 뒤 재설치
#   (OpenBao 를 새로 초기화하며 새 기반 설정 토큰을 만든다)
# TELOS_OPENBAO_AUTH: auto(기본) | approle | bootstrap
#   auto      telos-bootstrap 토큰이 아직 유효하면(전환 전) 그것을 쓰고 아무것도 하지 않는다. 없으면 approle
#   approle   bootstrap 토큰이 있어도 AppRole 로 한다 (전환 확인용)
#   bootstrap 아무것도 하지 않는다
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

readonly OB_DIR="$TELOS_STATE_DIR/openbao"
readonly BOOTSTRAP_TOKEN="$OB_DIR/bootstrap-token"
readonly OPERATOR_TOKEN="$OB_DIR/operator-token"
# 래핑 파일 경로. Ansible 이 이 이름을 읽는다. 검증 스크립트는 TELOS_OPENBAO_WRAP_FILE 로 따로 받는다 (lib.sh openbao_token_header)
readonly WRAP_FILE="${TELOS_OPENBAO_WRAP_FILE:-$OB_DIR/ansible-secret-id.wrap}"
readonly APPROLE_ROLE="telos-ansible"
readonly WRAP_TTL="15m"
MODE="${TELOS_OPENBAO_AUTH:-auto}"

caps="$ROOT_DIR/profiles/$TELOS_PROFILE/capabilities.yaml"
if [[ "$(yq -r '.capabilities.secrets.enabled // false' "$caps")" != "true" || "$(yq -r '.capabilities.secrets.provider // ""' "$caps")" != "openbao" ]]; then
  exit 0
fi
[[ "$MODE" == "bootstrap" ]] && exit 0
[[ -d "$OB_DIR" ]] || exit 0             # OpenBao 초기화 전 (첫 make configure): bootstrap 경로
# make bootstrap 이 OpenBao(P3) 배포 전에도 이 스크립트를 부른다 (ADR 0026). 클러스터를 다시 만들면 상태 디렉토리만 남아 있을 수 있다
if ! kctl "$TELOS_CTX_MGMT" -n telos-openbao get svc openbao >/dev/null 2>&1; then
  log "OpenBao: 아직 배포 전이라 건너뜀 (부트스트랩 P3 가 초기화·기반 설정 토큰을 만든다)"
  exit 0
fi

hdr="$(mktemp "$OB_DIR/hdr.XXXXXX")"     # 토큰은 헤더 파일로만 curl 에 넘긴다 (프로세스 인자에 남기지 않는다)
cleanup() { rm -f "$hdr"; pf_close_all; }
trap cleanup EXIT

pf_open OB "$TELOS_CTX_MGMT" telos-openbao svc/openbao 8200
# 초기화·unseal 전이면 부트스트랩(P3 이후)이 초기화·unseal 하고 기반 설정 토큰을 만든다. 낡은 토큰 파일로 로그인을 시도하지 않는다
if ! openbao_ready "$OB"; then
  log "OpenBao: 아직 초기화·unseal 전이라 건너뜀 (부트스트랩이 처리한다)"
  exit 0
fi

token_valid() { # 토큰 파일
  [[ -s "$1" ]] || return 1
  (umask 077; printf 'X-Vault-Token: %s\n' "$(tr -d '\n' < "$1")" > "$hdr")
  [[ "$(curl -s -o /dev/null -w '%{http_code}' -H @"$hdr" "$OB/v1/auth/token/lookup-self")" == "200" ]]
}

if [[ "$MODE" == "auto" ]] && token_valid "$BOOTSTRAP_TOKEN"; then
  log "OpenBao: telos-bootstrap 토큰 사용 (AppRole 전환 전, Runbook R5)"
  exit 0
fi
if [[ "${TELOS_OPENBAO_LOGIN_FOR:-}" == "bootstrap" ]] && ! token_valid "$BOOTSTRAP_TOKEN"; then
  die "기반 설정 토큰을 폐기한 OpenBao 입니다. 단계 부트스트랩 재개는 AppRole 토큰 수명보다 길어 지원하지 않습니다. 도구 설정은 make configure, 처음부터는 클러스터 정리 뒤 make bootstrap (Runbook R5)"
fi

openbao_operator_session "$OB" "$OPERATOR_TOKEN"
token_valid "$OPERATOR_TOKEN" || die "운영자 세션 토큰이 유효하지 않습니다"

(umask 077; { printf 'X-Vault-Token: %s\n' "$(tr -d '\n' < "$OPERATOR_TOKEN")"; printf 'X-Vault-Wrap-TTL: %s\n' "$WRAP_TTL"; } > "$hdr")
wrap="$(curl -s -X POST -H @"$hdr" "$OB/v1/auth/approle/role/$APPROLE_ROLE/secret-id" | jq -r '.wrap_info.token // empty' || true)"
[[ -n "$wrap" ]] || die "AppRole secret_id 발급 실패 (운영자 그룹 telos-operators 인지, AppRole 이 만들어졌는지 확인)"
(umask 077; printf '%s' "$wrap" > "$WRAP_FILE")
log "OpenBao: AppRole $APPROLE_ROLE secret_id 발급 (래핑 $WRAP_TTL, 1회용)"
