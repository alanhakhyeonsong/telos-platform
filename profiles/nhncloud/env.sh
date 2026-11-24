# shellcheck shell=bash
# Telos nhncloud 프로필 변수 (NHN Cloud NKS, ADR 0024).
# 사용: source profiles/nhncloud/env.sh   (telos-platform/ 에서)
#
# 이 Mac 의 기본 kubeconfig 에는 사내 클러스터(nks_*)가 있으므로, Telos 명령은
# 반드시 이 파일이 지정하는 KUBECONFIG 로만 실행한다.
# 자격 증명은 값을 화면·로그·프로세스 인자에 남기지 않는다. 이 파일도 값을 출력하지 않는다.

export TELOS_PROFILE="nhncloud"
# 같은 셸에서 다른 프로필(local)을 source 한 적이 있어도 그 상태 디렉토리를 물려받지 않는다 (state, 자격 증명 경로가 섞이면 안 된다)
export TELOS_STATE_DIR="$HOME/.telos/$TELOS_PROFILE"
# 로컬 프로필 전용 변수가 남아 있으면 지운다 (k3d 네트워크, 엣지 프록시)
unset TELOS_NETWORK TELOS_NETWORK_SUBNET TELOS_EDGE_IP TELOS_EDGE_CONTAINER TELOS_HOST_ALIASES TELOS_HARBOR_HOST
export KUBECONFIG="$TELOS_STATE_DIR/kubeconfig"

export TELOS_DOMAIN="telos-srep.cloud"

# 컨텍스트 이름은 telos-<프로필>-<CLUSTER_ID> (design.md §3.9.3). 제공자가 붙인 이름을 쓰지 않는다
export TELOS_CTX_MGMT="telos-$TELOS_PROFILE-mgmt-kr1"
export TELOS_CTX_ALPHA="telos-$TELOS_PROFILE-alpha-kr1"

# helm 저장소·캐시도 프로필 상태 디렉토리에 둔다 (전역 helm 설정을 건드리지 않는다)
export HELM_CONFIG_HOME="$TELOS_STATE_DIR/helm/config"
export HELM_CACHE_HOME="$TELOS_STATE_DIR/helm/cache"
export HELM_DATA_HOME="$TELOS_STATE_DIR/helm/data"

if [[ ! -d "$TELOS_STATE_DIR" ]]; then
  mkdir -p "$TELOS_STATE_DIR"
  chmod 700 "$TELOS_STATE_DIR"
fi

# 파일 권한 (8진수). BSD(macOS) stat 을 먼저, GNU stat 을 대체로 쓴다
_telos_mode() {
  stat -f '%Lp' "$1" 2>/dev/null || stat -c '%a' "$1" 2>/dev/null
}

# KEY=VALUE 파일 하나를 읽어 export 한다. 권한이 600/400 이 아니거나 없으면 실패한다 (값은 출력하지 않는다)
_telos_load_secret_env() {
  local f="$1" mode
  if [[ ! -r "$f" ]]; then
    echo "env.sh: $f 을 읽을 수 없습니다" >&2
    return 1
  fi
  mode="$(_telos_mode "$f")"
  if [[ "$mode" != "600" && "$mode" != "400" ]]; then
    echo "env.sh: $f 권한이 ${mode:-알 수 없음} 입니다. chmod 600 하세요" >&2
    return 1
  fi
  set -a
  # shellcheck disable=SC1090
  source "$f"
  set +a
}

# Terraform provider 인증: UAK(OS_USER_ID/OS_PASSWORD) + NKS 프로젝트 Instance appkey(OS_TENANT_ID)
# 파일이 없으면 Terraform 을 쓰지 않는 명령(kubectl 등)을 막지 않도록 경고만 하고 넘어간다
if _telos_load_secret_env "$TELOS_STATE_DIR/uak.env" && _telos_load_secret_env "$TELOS_STATE_DIR/instance.env"; then
  if [[ -n "${NHN_UAK_ID:-}" && -n "${NHN_UAK_SECRET:-}" && -n "${NHN_INSTANCE_APPKEY:-}" ]]; then
    export OS_USER_ID="$NHN_UAK_ID"
    export OS_PASSWORD="$NHN_UAK_SECRET"
    export OS_TENANT_ID="$NHN_INSTANCE_APPKEY"
  else
    echo "env.sh: uak.env 또는 instance.env 에 필요한 키(NHN_UAK_ID, NHN_UAK_SECRET, NHN_INSTANCE_APPKEY)가 없습니다" >&2
  fi
else
  echo "env.sh: NHN Cloud 자격 증명을 읽지 못했습니다 (Terraform 은 쓸 수 없고 kubectl 은 가능)" >&2
fi
unset -f _telos_load_secret_env _telos_mode

# argocd CLI 도 로그인 정보를 기본 경로(~/.config/argocd)에 쓰지 않게 한다 (대화형 셸 전용)
alias argocd='command argocd --config "$TELOS_STATE_DIR/argocd/config"'
