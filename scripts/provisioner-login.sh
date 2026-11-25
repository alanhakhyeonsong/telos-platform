#!/usr/bin/env bash
# 프로비저너 로컬 실행(5-4) 직전에 머신 신원을 준비한다 (ADR 0022, design.md §3.14.1).
#   1. 발급 신원을 고른다 (ADR 0028): 운영자 OpenBao 세션(OIDC, operate)이 유효하면 그것, 없으면 기반 설정 토큰(telos-bootstrap,
#      make bootstrap 이 쓰는 같은 토큰, 운영자 Mac 0600)이 유효하면 그것, 둘 다 없을 때만 운영자 OIDC 브라우저 로그인을 띄운다.
#      새 환경의 make bootstrap → make provision 이 사람 입력 없이 끝나게 하려는 것이다 (2026-11-25 재검증)
#   2. 그 신원으로 AppRole telos-provisioner 의 secret_id 를 응답 래핑(15분, 1회용)으로 발급한다
#   3. 클러스터마다 ServiceAccount telos-portal/telos-provisioner 의 짧은 토큰(TokenRequest)을 받아 프로비저너 전용 kubeconfig 를 만든다
# 결과는 $TELOS_STATE_DIR/provisioner/ (0700) 아래 0600 파일이다. 값은 화면·로그·프로세스 인자에 남기지 않는다.
#   openbao-secret-id.wrap   래핑 토큰. 프로비저너가 풀어 로그인하고 지운다
#   kubeconfig               컨텍스트 telos-<프로필>-<CLUSTER_ID>, 사용자는 프로비저너 SA 토큰
# PROVISIONER_TOKEN_TTL: SA 토큰 수명 (기본 8h, OpenBao 로그인 토큰 최대값과 같다)
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd yq "brew install yq"
require_cmd jq "brew install jq"
guard_kubeconfig

readonly OB_DIR="$TELOS_STATE_DIR/openbao"
readonly OPERATOR_TOKEN="$OB_DIR/operator-token"
readonly BOOTSTRAP_TOKEN="$OB_DIR/bootstrap-token"
readonly OUT_DIR="$TELOS_STATE_DIR/provisioner"
readonly WRAP_FILE="$OUT_DIR/openbao-secret-id.wrap"
readonly KUBECONFIG_OUT="$OUT_DIR/kubeconfig"
readonly APPROLE_ROLE="telos-provisioner"
readonly WRAP_TTL="15m"
readonly BAO_VERSION="2.7.2"
readonly SA_NS="telos-portal"
readonly SA_NAME="telos-provisioner"
readonly TOKEN_TTL="${PROVISIONER_TOKEN_TTL:-8h}"

[[ -d "$OB_DIR" ]] || die "OpenBao 상태 디렉토리가 없습니다 ($OB_DIR). make configure 를 먼저 실행하세요"
(umask 077; mkdir -p "$OUT_DIR")
chmod 700 "$OUT_DIR"

hdr="$(mktemp "$OUT_DIR/hdr.XXXXXX")"
tmpcfg="$(mktemp "$OUT_DIR/kubeconfig.XXXXXX")"
cleanup() { rm -f "$hdr" "$tmpcfg" "$tmpcfg".tok; pf_close_all; }
trap cleanup EXIT

pf_open OB "$TELOS_CTX_MGMT" telos-openbao svc/openbao 8200

token_valid() { # 토큰 파일
  [[ -s "$1" ]] || return 1
  (umask 077; printf 'X-Vault-Token: %s\n' "$(tr -d '\n' < "$1")" > "$hdr")
  [[ "$(curl -s -o /dev/null -w '%{http_code}' -H @"$hdr" "$OB/v1/auth/token/lookup-self")" == "200" ]]
}

ISSUER_TOKEN="$OPERATOR_TOKEN"
if token_valid "$OPERATOR_TOKEN"; then
  log "OpenBao: 운영자 세션 재사용"
elif token_valid "$BOOTSTRAP_TOKEN"; then
  ISSUER_TOKEN="$BOOTSTRAP_TOKEN"
  log "OpenBao: 운영자 세션이 없어 기반 설정 토큰(telos-bootstrap)으로 발급한다 (ADR 0028)"
else
  log "OpenBao: 운영자 OIDC 로그인 (브라우저가 열린다. Keycloak 운영자 계정, 그룹 telos-operators)"
  tmp="$(mktemp "$OB_DIR/op.XXXXXX")"
  if ! VAULT_ADDR="$OB" mise x "openbao@$BAO_VERSION" -- bao login -method=oidc -path=oidc -no-store -token-only role=operator > "$tmp"; then
    rm -f "$tmp"; die "OpenBao OIDC 로그인 실패"
  fi
  chmod 600 "$tmp" && mv "$tmp" "$OPERATOR_TOKEN"
  token_valid "$OPERATOR_TOKEN" || die "OIDC 로그인으로 받은 토큰이 유효하지 않습니다"
fi

readonly ISSUER_TOKEN
(umask 077; { printf 'X-Vault-Token: %s\n' "$(tr -d '\n' < "$ISSUER_TOKEN")"; printf 'X-Vault-Wrap-TTL: %s\n' "$WRAP_TTL"; } > "$hdr")
wrap="$(curl -s -X POST -H @"$hdr" "$OB/v1/auth/approle/role/$APPROLE_ROLE/secret-id" | jq -r '.wrap_info.token // empty' || true)"
[[ -n "$wrap" ]] || die "AppRole $APPROLE_ROLE secret_id 발급 실패 (운영자 그룹 telos-operators 인지, 기반 설정 토큰 정책 telos-bootstrap 인지, make configure 로 AppRole 이 만들어졌는지 확인)"
(umask 077; printf '%s' "$wrap" > "$WRAP_FILE")
unset wrap
log "OpenBao: AppRole $APPROLE_ROLE secret_id 발급 (래핑 $WRAP_TTL, 1회용) → $WRAP_FILE"

# 프로비저너 전용 kubeconfig: 서버·CA 는 프로필 kubeconfig 에서, 사용자는 SA 토큰. 토큰은 파일로만 옮긴다
: > "$tmpcfg"
for cluster in "${TELOS_CLUSTERS[@]}"; do
  ctx="$(ctx_of "$cluster")"
  kctl "$ctx" -n "$SA_NS" get serviceaccount "$SA_NAME" >/dev/null 2>&1 \
    || die "$ctx 에 $SA_NS/$SA_NAME 이 없습니다. make configure 를 먼저 실행하세요"
  (umask 077; kctl "$ctx" -n "$SA_NS" create token "$SA_NAME" --duration="$TOKEN_TTL" | tr -d '\n' > "$tmpcfg.tok")
  [[ -s "$tmpcfg.tok" ]] || die "$ctx SA 토큰 발급 실패"
  cluster_json="$(kubectl --kubeconfig "$KUBECONFIG" config view --raw --minify --context "$ctx" -o json | jq -c '.clusters[0].cluster')"
  CTX="$ctx" CL="$cluster_json" TOKFILE="$tmpcfg.tok" yq -i '
    .apiVersion = "v1" | .kind = "Config" |
    .clusters += [{"name": strenv(CTX), "cluster": (strenv(CL) | from_json)}] |
    .users += [{"name": strenv(CTX), "user": {"token": load_str(strenv(TOKFILE))}}] |
    .contexts += [{"name": strenv(CTX), "context": {"cluster": strenv(CTX), "user": strenv(CTX)}}]
  ' "$tmpcfg"
  rm -f "$tmpcfg.tok"
  log "Kubernetes: $ctx SA $SA_NS/$SA_NAME 토큰 ($TOKEN_TTL)"
done
chmod 600 "$tmpcfg" && mv "$tmpcfg" "$KUBECONFIG_OUT"
log "프로비저너 kubeconfig → $KUBECONFIG_OUT (current-context 없음, 컨텍스트를 명시해 쓴다)"
