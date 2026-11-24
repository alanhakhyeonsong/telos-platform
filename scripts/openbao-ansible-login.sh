#!/usr/bin/env bash
# make bootstrap·configure 앞에서 Ansible 의 OpenBao 신원을 준비한다 (ADR 0020, Runbook R5). local 프로필 전용 (Makefile 이 다른 프로필에서는 부르지 않는다).
#   1. 운영자 OpenBao 토큰(OIDC, operate)을 확인한다. 없거나 만료됐으면 브라우저 로그인(bao login -method=oidc)을 띄운다.
#      토큰은 세션(8시간) 동안 $TELOS_STATE_DIR/openbao/operator-token (0600)에 둔다. secret_id 발급 외 권한이 없다.
#   2. 그 토큰으로 AppRole telos-ansible 의 secret_id 를 응답 래핑(15분)으로 발급해 ansible-secret-id.wrap (0600)에 둔다.
#      Ansible(secrets_openbao_baseline)이 풀어 로그인하고 파일을 지운다. secret_id 는 1회용이다.
# TELOS_OPENBAO_AUTH: auto(기본) | approle | bootstrap
#   auto      telos-bootstrap 토큰이 아직 유효하면(전환 전) 그것을 쓰고 아무것도 하지 않는다. 없으면 approle
#   approle   bootstrap 토큰이 있어도 AppRole 로 한다 (전환 확인용)
#   bootstrap 아무것도 하지 않는다
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

readonly OB_DIR="$TELOS_STATE_DIR/openbao"
readonly BOOTSTRAP_TOKEN="$OB_DIR/bootstrap-token"
readonly OPERATOR_TOKEN="$OB_DIR/operator-token"
readonly WRAP_FILE="$OB_DIR/ansible-secret-id.wrap"
readonly APPROLE_ROLE="telos-ansible"
readonly WRAP_TTL="15m"
readonly BAO_VERSION="2.7.2"            # 서버와 같은 버전 (mise)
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

token_valid() { # 토큰 파일
  [[ -s "$1" ]] || return 1
  (umask 077; printf 'X-Vault-Token: %s\n' "$(tr -d '\n' < "$1")" > "$hdr")
  [[ "$(curl -s -o /dev/null -w '%{http_code}' -H @"$hdr" "$OB/v1/auth/token/lookup-self")" == "200" ]]
}

if [[ "$MODE" == "auto" ]] && token_valid "$BOOTSTRAP_TOKEN"; then
  log "OpenBao: telos-bootstrap 토큰 사용 (AppRole 전환 전, Runbook R5)"
  exit 0
fi

if token_valid "$OPERATOR_TOKEN"; then
  log "OpenBao: 운영자 세션 재사용"
else
  log "OpenBao: 운영자 OIDC 로그인 (브라우저가 열린다. Keycloak 운영자 계정, 그룹 telos-operators)"
  tmp="$(mktemp "$OB_DIR/op.XXXXXX")"
  if ! VAULT_ADDR="$OB" mise x "openbao@$BAO_VERSION" -- bao login -method=oidc -path=oidc -no-store -token-only role=operator > "$tmp"; then
    rm -f "$tmp"; die "OpenBao OIDC 로그인 실패"
  fi
  chmod 600 "$tmp" && mv "$tmp" "$OPERATOR_TOKEN"
  token_valid "$OPERATOR_TOKEN" || die "OIDC 로그인으로 받은 토큰이 유효하지 않습니다"
fi

(umask 077; { printf 'X-Vault-Token: %s\n' "$(tr -d '\n' < "$OPERATOR_TOKEN")"; printf 'X-Vault-Wrap-TTL: %s\n' "$WRAP_TTL"; } > "$hdr")
wrap="$(curl -s -X POST -H @"$hdr" "$OB/v1/auth/approle/role/$APPROLE_ROLE/secret-id" | jq -r '.wrap_info.token // empty' || true)"
[[ -n "$wrap" ]] || die "AppRole secret_id 발급 실패 (운영자 그룹 telos-operators 인지, AppRole 이 만들어졌는지 확인)"
(umask 077; printf '%s' "$wrap" > "$WRAP_FILE")
log "OpenBao: AppRole $APPROLE_ROLE secret_id 발급 (래핑 $WRAP_TTL, 1회용)"
