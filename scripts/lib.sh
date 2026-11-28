#!/usr/bin/env bash
# 공통 상수와 가드. 다른 스크립트가 source 한다.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT_DIR
# 프로필: 셸에 source 한 profiles/<프로필>/env.sh 를 따르고, 없으면 local 이다.
# 클러스터를 만들고 지우는 스크립트는 require_profile local 로 local 전용임을 밝힌다 (nhncloud 클러스터는 Terraform 만 다룬다)
_telos_profile="${TELOS_PROFILE:-local}"
[[ "$_telos_profile" =~ ^[a-z0-9-]+$ && -f "$ROOT_DIR/profiles/$_telos_profile/env.sh" ]] \
  || { printf '[telos] ERROR: 알 수 없는 프로필입니다: %s\n' "$_telos_profile" >&2; exit 1; }
# shellcheck source=../profiles/local/env.sh
source "$ROOT_DIR/profiles/$_telos_profile/env.sh"
unset _telos_profile

# 아래 상수는 이 파일을 source 하는 스크립트에서 쓴다.
# 클러스터 인벤토리 (design.md §3.3.1). CLUSTER_ID 는 이 파일에서만 읽는다
# shellcheck disable=SC2034
readonly TELOS_INVENTORY="$ROOT_DIR/profiles/$TELOS_PROFILE/inventory.yaml"
# CLUSTER_ID 목록 (bash 3.2 호환: mapfile 대신 read)
TELOS_CLUSTERS=()
while IFS= read -r _id; do [[ -n "$_id" ]] && TELOS_CLUSTERS+=("$_id"); done < <(yq -r '.clusters[].id' "$TELOS_INVENTORY")
unset _id
readonly TELOS_CLUSTERS
# Management 와 첫 대상 클러스터의 CLUSTER_ID (local: mgmt·alpha, nhncloud: mgmt-kr1·alpha-kr1). 검증 스크립트는 id 를 적지 않고 이 값을 쓴다
TELOS_MGMT_ID="$(yq -r '[.clusters[] | select(.role == "management")][0].id // ""' "$TELOS_INVENTORY")"
TELOS_TARGET_ID="$(yq -r '[.clusters[] | select(.role == "target")][0].id // ""' "$TELOS_INVENTORY")"
# shellcheck disable=SC2034
readonly TELOS_MGMT_ID TELOS_TARGET_ID
# shellcheck disable=SC2034
readonly MIN_DOCKER_MEM_GIB=12
# shellcheck disable=SC2034
readonly MIN_DOCKER_CPUS=6

log()  { printf '[telos] %s\n' "$*" >&2; }
warn() { printf '[telos] WARN: %s\n' "$*" >&2; }
die()  { printf '[telos] ERROR: %s\n' "$*" >&2; exit 1; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "'$1' 명령이 없습니다. ${2:-}"
}

# KUBECONFIG 가 프로필 전용 경로인지 확인한다. 기본 ~/.kube/config 에는 사내 클러스터가 있다.
guard_kubeconfig() {
  local expected="$TELOS_STATE_DIR/kubeconfig"
  [[ "${KUBECONFIG:-}" == "$expected" ]] \
    || die "KUBECONFIG 가 프로필 경로가 아닙니다 (현재: ${KUBECONFIG:-<unset>}, 기대: $expected)"
}

# 프로필 인벤토리에 있는 컨텍스트에만 kubectl 을 보낸다 (design.md §3.9.3).
# 이름 접두사로 판단하지 않는다. 사내 클러스터 컨텍스트와 이름 체계가 겹칠 수 있다.
kctl() {
  local ctx="$1" allowed; shift
  allowed=" $(allowed_contexts | tr '\n' ' ')"
  [[ "$allowed" == *" $ctx "* ]] || die "프로필 '$TELOS_PROFILE' 인벤토리에 없는 컨텍스트입니다: $ctx"
  guard_kubeconfig
  kubectl --kubeconfig "$KUBECONFIG" --context "$ctx" "$@"
}

# 클러스터가 있고 API 가 응답하는지. local 은 k3d 정의, 그 밖의 프로필은 Terraform 이 만든 클러스터의 API 로 본다
cluster_exists() {
  if [[ "$TELOS_PROFILE" == "local" ]]; then
    k3d cluster get "$1" >/dev/null 2>&1
  else
    kctl "$(ctx_of "$1")" get --raw /version >/dev/null 2>&1
  fi
}
network_exists() { docker network inspect "$TELOS_NETWORK" >/dev/null 2>&1; }

# shellcheck disable=SC2034
readonly TELOS_IDENTITY_CM="telos-cluster-identity"   # kube-system 네임스페이스

# (local) k3d 정의 파일에 고정한 k3s 이미지 → kubelet 버전 표기 (rancher/k3s:v1.35.5-k3s1 → v1.35.5+k3s1)
pinned_k3s_version() {
  local image
  image="$(yq -r '.image // ""' "$ROOT_DIR/profiles/local/k3d/$1.yaml")"
  [[ "$image" == *:v* ]] || return 1
  image="${image##*:}"
  echo "${image/-k3s/+k3s}"
}

# 이 스크립트가 돌 수 있는 프로필인지 확인한다. 사용: require_profile local [다른 프로필 ...]
require_profile() {
  local p
  for p in "$@"; do [[ "$TELOS_PROFILE" == "$p" ]] && return 0; done
  die "$(basename "$0") 는 프로필 $* 전용입니다 (현재 TELOS_PROFILE=$TELOS_PROFILE)"
}

# Management 공개 이름(openbao.ops, harbor, sso)의 TLS 를 검증하는 CA 번들 파일 (공개 인증서만, N6 계약).
#   certificate-issuer profile-ca(기본)   : 프로필 CA (scripts/local-pki.sh)
#   certificate-issuer acme-dnsplus       : Let's Encrypt 루트 (make bootstrap·configure 가 telos-gitops 원본에서 만든다)
trust_ca_file() {
  local issuer
  issuer="$(yq -r '.capabilities."certificate-issuer".provider // "profile-ca"' "$ROOT_DIR/profiles/$TELOS_PROFILE/capabilities.yaml")"
  if [[ "$issuer" == "profile-ca" ]]; then
    echo "$TELOS_STATE_DIR/pki/ca.crt"
  else
    echo "$TELOS_STATE_DIR/pki/letsencrypt-roots.pem"
  fi
}

# 빌드 Pod 가 SSL_CERT_FILE 로 쓰는 CA 번들 (프로비저너 설정 ca-cert-file). 시스템 루트를 대체하므로 acme-dnsplus 는 공개 루트 전체를 담는다
build_ca_file() {
  local f
  f="$(trust_ca_file)"
  if [[ "$f" == */pki/ca.crt ]]; then echo "$f"; else echo "$TELOS_STATE_DIR/pki/build-ca-bundle.pem"; fi
}

# 공개 이름(harbor, *.ops, *.apps)으로 가는 curl 의 주소 고정.
# local 은 공개 DNS 가 없어 엣지 프록시(127.0.0.1:443)로 고정하고, 그 밖의 프로필은 공개 DNS 를 그대로 쓴다
#   edge_curl <호스트> <curl 인자...>  → 그 호스트만 고정해 curl 실행
#   edge_resolve_conf <호스트...>     → curl -K 설정 파일 줄 (resolve = "h:443:127.0.0.1")
edge_curl() {
  local host="$1"; shift
  if [[ "$TELOS_PROFILE" == "local" ]]; then
    curl --resolve "$host:443:127.0.0.1" "$@"
  else
    curl "$@"
  fi
}
# 주어진 CA 파일만으로 서버 인증서를 검증한다 (0 이면 통과). macOS 기본 curl(SecureTransport)은 --cacert 를 줘도
# 키체인 시스템 루트를 함께 믿어 CA 를 가려내지 못한다 (2026-11-26 실측). 그래서 openssl 로 기본 경로를 끄고 본다
tls_verify() { # 호스트 CA파일
  local addr="$1"
  [[ "$TELOS_PROFILE" == "local" ]] && addr="127.0.0.1"
  openssl s_client -connect "$addr:443" -servername "$1" -CAfile "$2" -no-CApath -no-CAstore -verify_return_error \
    </dev/null 2>/dev/null | grep -q '^ *Verify return code: 0 (ok)'
}
edge_resolve_conf() {
  [[ "$TELOS_PROFILE" == "local" ]] || return 0
  local h; for h in "$@"; do printf 'resolve = "%s:443:127.0.0.1"\n' "$h"; done
}

# CLUSTER_ID → 컨텍스트 이름 telos-<프로필>-<CLUSTER_ID> (로컬은 k3d 이름과 CLUSTER_ID 가 같다)
ctx_of() { echo "telos-$TELOS_PROFILE-$1"; }

# 이 프로필에서 허용하는 컨텍스트 목록 (인벤토리 기준)
allowed_contexts() {
  local cluster
  for cluster in "${TELOS_CLUSTERS[@]}"; do ctx_of "$cluster"; done
}

# CLUSTER_ID → 인벤토리 필드 값. 없으면 빈 문자열.
inventory_field() {
  local id="$1" field="$2"
  ID="$id" yq -r ".clusters[] | select(.id == strenv(ID)) | .${field} // \"\"" "$TELOS_INVENTORY"
}

# port-forward 로 클러스터 안 Service 에 붙는다 (5-3c: ops Gateway 는 브라우저 전용이라 관리·검증 API 는 이 경로로 쓴다).
# 사용: pf_open <변수 이름> <컨텍스트> <네임스페이스> <대상(svc/x)> <원격 포트>  → 변수에 http://127.0.0.1:<빈 포트>
#       끝날 때 pf_close_all (trap 정리 함수에서 부른다)
PF_PIDS=()
pf_open() {
  local var="$1" ctx="$2" ns="$3" target="$4" rport="$5" log port="" _
  log="$(mktemp "$TELOS_STATE_DIR/pf.XXXXXX")"
  kctl "$ctx" -n "$ns" port-forward "$target" ":$rport" > "$log" 2>&1 &
  PF_PIDS+=("$!")
  for _ in $(seq 1 30); do
    port="$(sed -nE 's/^Forwarding from 127\.0\.0\.1:([0-9]+) .*/\1/p' "$log" | head -1)"
    [[ -n "$port" ]] && break
    sleep 1
  done
  [[ -n "$port" ]] || { local msg; msg="$(cat "$log")"; rm -f "$log"; die "port-forward 실패 ($ns/$target): $msg"; }
  rm -f "$log"
  printf -v "$var" 'http://127.0.0.1:%s' "$port"
}
pf_close_all() {
  local p
  for p in ${PF_PIDS[@]+"${PF_PIDS[@]}"}; do kill "$p" 2>/dev/null || true; done
  PF_PIDS=()
}

# OpenBao 가 초기화됐고 봉인이 풀렸는가 (sys/seal-status 는 인증 없이 읽힌다). 인자: OpenBao 주소
openbao_ready() {
  local st
  st="$(curl -s "$1/v1/sys/seal-status" | jq -r '"\(.initialized) \(.sealed)"' 2>/dev/null || true)"
  [[ "$st" == "true false" ]]
}

# 운영자 OpenBao 세션(OIDC, 8시간)을 확보한다. 토큰 파일이 유효하면 그대로, 아니면 브라우저 OIDC 로그인을 띄운다.
# 사용: openbao_operator_session <OpenBao 주소> <토큰 파일(0600)>. 실패하면 멈춘다
readonly OPENBAO_CLI_VERSION="2.7.2"   # 서버와 같은 버전 (mise)
openbao_operator_session() {
  local ob="$1" file="$2" hdr tmp
  hdr="$(mktemp "$(dirname "$file")/hdr.XXXXXX")"
  if [[ -s "$file" ]]; then
    (umask 077; printf 'X-Vault-Token: %s\n' "$(tr -d '\n' < "$file")" > "$hdr")
    if [[ "$(curl -s -o /dev/null -w '%{http_code}' -H @"$hdr" "$ob/v1/auth/token/lookup-self" || true)" == "200" ]]; then
      rm -f "$hdr"; log "OpenBao: 운영자 세션 재사용"; return 0
    fi
  fi
  rm -f "$hdr"
  log "OpenBao: 운영자 OIDC 로그인 (브라우저가 열린다. Keycloak 운영자 계정, 그룹 telos-operators)"
  tmp="$(mktemp "$(dirname "$file")/op.XXXXXX")"
  if ! VAULT_ADDR="$ob" mise x "openbao@$OPENBAO_CLI_VERSION" -- bao login -method=oidc -path=oidc -no-store -token-only role=operator > "$tmp"; then
    rm -f "$tmp"; die "OpenBao OIDC 로그인 실패"
  fi
  chmod 600 "$tmp" && mv "$tmp" "$file"
}

# 운영자 Mac 스크립트가 OpenBao KV 를 읽을 토큰 헤더 파일을 만든다 (ADR 0020, Runbook R5).
#   기반 설정 토큰(telos-bootstrap)이 유효하면 그것. 폐기한 뒤(R5 4번)에는 운영자 세션으로 AppRole telos-ansible secret_id 를
#   래핑 발급(scripts/openbao-ansible-login.sh, 세션이 없으면 브라우저 OIDC 로그인)해 로그인한 짧은 토큰을 쓴다.
# 사용: openbao_token_header <OpenBao 주소(pf_open 결과)> <헤더 파일 경로> [approle]
#   세 번째 인자 approle 이면 기반 설정 토큰이 있어도 AppRole 로 받는다 (폐기 전 확인용, scripts/openbao-bootstrap-revoke.sh)
#   헤더 파일은 0600 "X-Vault-Token: ..." 한 줄. AppRole 토큰이면 OPENBAO_TOKEN_REVOKE=1 이고, 끝날 때 openbao_token_revoke 로 폐기한다
OPENBAO_TOKEN_REVOKE=0
openbao_token_header() {
  local ob="$1" hdr="$2" force="${3:-}" dir="$TELOS_STATE_DIR/openbao" secret token tmp
  if [[ "$force" != "approle" && -s "$dir/bootstrap-token" ]]; then
    (umask 077; printf 'X-Vault-Token: %s\n' "$(tr -d '\n' < "$dir/bootstrap-token")" > "$hdr")
    if [[ "$(curl -s -o /dev/null -w '%{http_code}' -H @"$hdr" "$ob/v1/auth/token/lookup-self" || true)" == "200" ]]; then
      return 0
    fi
  fi
  log "OpenBao: 기반 설정 토큰이 없거나 폐기됐다. 운영자 세션으로 AppRole telos-ansible 토큰을 받는다"
  # 래핑 파일은 Ansible 이 쓰는 이름과 다르게 둔다 (make configure 와 동시에 돌아도 서로 가져가지 않게)
  local wrapfile
  wrapfile="$(mktemp "$dir/verify-wrap.XXXXXX")"
  TELOS_OPENBAO_AUTH=approle TELOS_OPENBAO_WRAP_FILE="$wrapfile" "$ROOT_DIR/scripts/openbao-ansible-login.sh" \
    || { rm -f "$wrapfile"; die "AppRole secret_id 발급 실패"; }
  [[ -s "$wrapfile" ]] || { rm -f "$wrapfile"; die "AppRole secret_id 래핑 파일이 없습니다"; }
  tmp="$(mktemp "$dir/unwrap.XXXXXX")"
  (umask 077; printf 'X-Vault-Token: %s\n' "$(tr -d '\n' < "$wrapfile")" > "$tmp")
  rm -f "$wrapfile"
  secret="$(curl -s -X POST -H @"$tmp" "$ob/v1/sys/wrapping/unwrap" | jq -r '.data.secret_id // empty' || true)"
  rm -f "$tmp"
  [[ -n "$secret" ]] || die "AppRole secret_id 풀기 실패"
  # secret_id 는 프로세스 인자에 두지 않는다: 셸 내장 printf 로 0600 파일에 쓰고 curl 이 파일에서 읽는다 (secret_id 는 base64·UUID 문자만)
  [[ "$secret" =~ ^[A-Za-z0-9-]+$ ]] || die "AppRole secret_id 형식이 예상과 다릅니다"
  tmp="$(mktemp "$dir/login.XXXXXX")"
  (umask 077; printf '{"role_id":"telos-ansible","secret_id":"%s"}' "$secret" > "$tmp")
  unset secret
  token="$(curl -s -X POST --data @"$tmp" "$ob/v1/auth/approle/login" | jq -r '.auth.client_token // empty' || true)"
  rm -f "$tmp"
  [[ -n "$token" ]] || die "AppRole telos-ansible 로그인 실패"
  (umask 077; printf 'X-Vault-Token: %s\n' "$token" > "$hdr")
  unset token
  OPENBAO_TOKEN_REVOKE=1
}
# openbao_token_header 가 AppRole 토큰을 만들었으면 폐기한다 (trap 정리 함수에서 부른다)
openbao_token_revoke() {
  local ob="$1" hdr="$2"
  if [[ "$OPENBAO_TOKEN_REVOKE" == "1" && -s "$hdr" ]]; then
    curl -s -o /dev/null -X POST -H @"$hdr" "$ob/v1/auth/token/revoke-self" || true
    OPENBAO_TOKEN_REVOKE=0
  fi
}

# portal-app 은 JDK 25 로 빌드·실행한다 (5-5, 가상 스레드). TELOS_JAVA_HOME > macOS java_home -v 25 > PATH 의 java 순서.
# java 실행 파일 경로를 출력한다. 25 미만이면 멈춘다
java25_bin() {
  local home="${TELOS_JAVA_HOME:-}" bin major
  if [[ -z "$home" && -x /usr/libexec/java_home ]]; then
    home="$(/usr/libexec/java_home -v 25 2>/dev/null || true)"
  fi
  if [[ -n "$home" ]]; then bin="$home/bin/java"; else bin="$(command -v java || true)"; fi
  [[ -n "$bin" && -x "$bin" ]] || die "JDK 25 를 찾지 못했습니다. 설치하거나 TELOS_JAVA_HOME 을 지정하세요"
  major="$("$bin" -XshowSettings:properties -version 2>&1 | sed -n 's/^ *java.specification.version = //p')"
  [[ "${major:-0}" -ge 25 ]] 2>/dev/null || die "JDK 25 이상이 필요합니다 ($bin: ${major:-알 수 없음})"
  echo "$bin"
}
