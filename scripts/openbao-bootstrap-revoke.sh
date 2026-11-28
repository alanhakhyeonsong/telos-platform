#!/usr/bin/env bash
# 기반 설정 토큰(telos-bootstrap) 폐기 (ADR 0020, Runbook R5 4번, 계획 infra-solver-backup-drift A).
# 전제: 운영자가 `TELOS_OPENBAO_AUTH=approle make configure PROFILE=<프로필>` 을 두 번 돌려 두 번째가 changed=0 인 것을 확인했다.
#       unseal 키 조각의 보관 위치와 수를 확인했다. 폐기 뒤 OpenBao 를 고치는 길은 운영자 OIDC(Keycloak)와 generate-root(R5 5번)뿐이다.
#       Keycloak 이 고장 나면 configure 로 Keycloak 을 고칠 수 없으므로 generate-root 에 unseal 키가 필요하다
# 순서
#   1. 운영자 세션으로 AppRole telos-ansible 에 실제로 로그인되는지 확인한다 (세션이 없으면 브라우저 OIDC 로그인). 받은 토큰은 바로 폐기
#   2. 기반 설정 토큰으로 자기 자신을 폐기(revoke-self)하고, 폐기됐는지(lookup-self 403) 확인한 뒤 파일을 지운다
# 폐기 뒤: make bootstrap·configure 는 운영자 세션 → AppRole 로 돈다(scripts/openbao-ansible-login.sh). make provision 은
# 운영자 세션이 필요하다(ADR 0028 의 무입력 경로가 사라진다. 일상 대조는 클러스터 안 프로비저너, ADR 0033).
# 재설치(make bootstrap 이 OpenBao 를 새로 초기화)는 새 기반 설정 토큰을 만든다. 재설치 뒤 이 절차를 다시 한다.
# 폐기한 클러스터에서 make bootstrap 단계 재개는 시작 검사가 막는다(AppRole 토큰 수명이 단계 전체보다 짧다). make configure 를 쓴다.
# 사용: CONFIRM=yes scripts/openbao-bootstrap-revoke.sh   (make openbao-bootstrap-revoke PROFILE=<프로필> CONFIRM=yes)
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd jq "brew install jq"
guard_kubeconfig
[[ "${CONFIRM:-}" == "yes" ]] || die "기반 설정 토큰을 폐기합니다. AppRole 로 configure 두 번째 실행이 changed=0 인 것을 확인한 뒤 CONFIRM=yes 로 실행하세요"

readonly TOKEN_FILE="$TELOS_STATE_DIR/openbao/bootstrap-token"
if [[ ! -s "$TOKEN_FILE" ]]; then
  log "기반 설정 토큰 파일이 없습니다. 이미 폐기된 상태입니다"
  exit 0
fi

WORK="$(mktemp -d "$TELOS_STATE_DIR/openbao/revoke.XXXXXX")"
cleanup() { openbao_token_revoke "${OB:-}" "$WORK/approle.hdr"; pf_close_all; rm -rf "$WORK"; }
trap cleanup EXIT

pf_open OB "$TELOS_CTX_MGMT" telos-openbao svc/openbao 8200
(umask 077; printf 'X-Vault-Token: %s\n' "$(tr -d '\n' < "$TOKEN_FILE")" > "$WORK/bootstrap.hdr")
if [[ "$(curl -s -o /dev/null -w '%{http_code}' -H @"$WORK/bootstrap.hdr" "$OB/v1/auth/token/lookup-self" || true)" != "200" ]]; then
  log "기반 설정 토큰이 이미 무효입니다(만료 또는 폐기). 파일만 지웁니다"
  rm -f "$TOKEN_FILE"
  exit 0
fi

# 1. AppRole 경로 확인
openbao_token_header "$OB" "$WORK/approle.hdr" approle
policies="$(curl -s -H @"$WORK/approle.hdr" "$OB/v1/auth/token/lookup-self" | jq -r '.data.policies // [] | join(",")' || true)"
[[ ",$policies," == *",telos-ansible,"* ]] || die "AppRole 토큰 정책이 telos-ansible 이 아닙니다 (받음: ${policies:-없음}). 폐기하지 않습니다"
log "AppRole telos-ansible 로그인 확인 (정책 $policies)"
openbao_token_revoke "$OB" "$WORK/approle.hdr"

# 2. 기반 설정 토큰 폐기
code="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H @"$WORK/bootstrap.hdr" "$OB/v1/auth/token/revoke-self" || true)"
[[ "$code" == "204" || "$code" == "200" ]] || die "기반 설정 토큰 폐기 실패 (HTTP ${code:-없음})"
after="$(curl -s -o /dev/null -w '%{http_code}' -H @"$WORK/bootstrap.hdr" "$OB/v1/auth/token/lookup-self" || true)"
[[ "$after" == "403" ]] || die "폐기 뒤에도 토큰 조회가 $after 입니다. 확인이 필요합니다 (파일은 남겨 둡니다)"
rm -f "$TOKEN_FILE"
log "기반 설정 토큰을 폐기하고 파일을 지웠습니다. 이후 make configure 는 운영자 세션 → AppRole 로 돕니다"
