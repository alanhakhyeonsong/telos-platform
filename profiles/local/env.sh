# shellcheck shell=bash
# Telos 로컬 환경 프로필 변수.
# 사용: source profiles/local/env.sh   (telos-platform/ 에서)
#
# 이 Mac 의 기본 kubeconfig 에는 사내 클러스터가 있으므로, Telos 명령은
# 반드시 이 파일이 지정하는 KUBECONFIG 로만 실행한다.

export TELOS_PROFILE="local"
export TELOS_STATE_DIR="${TELOS_STATE_DIR:-$HOME/.telos/$TELOS_PROFILE}"
export KUBECONFIG="$TELOS_STATE_DIR/kubeconfig"

export TELOS_NETWORK="telos-local"

# Harbor 는 3단계에서 k3d 클러스터 밖 별도 서버로 띄운다 (ADR 0003)
export TELOS_HARBOR_HOST="harbor.telos.internal"

# 컨텍스트 이름은 telos-<프로필>-<CLUSTER_ID> (design.md §3.9.3). 제공자(k3d)가 붙인 이름을 쓰지 않는다
export TELOS_CTX_MGMT="telos-$TELOS_PROFILE-mgmt"
export TELOS_CTX_ALPHA="telos-$TELOS_PROFILE-alpha"

# helm 저장소·캐시도 프로필 상태 디렉토리에 둔다 (전역 helm 설정을 건드리지 않는다)
export HELM_CONFIG_HOME="$TELOS_STATE_DIR/helm/config"
export HELM_CACHE_HOME="$TELOS_STATE_DIR/helm/cache"
export HELM_DATA_HOME="$TELOS_STATE_DIR/helm/data"

if [[ ! -d "$TELOS_STATE_DIR" ]]; then
  mkdir -p "$TELOS_STATE_DIR"
  chmod 700 "$TELOS_STATE_DIR"
fi

# argocd CLI 도 로그인 정보를 기본 경로(~/.config/argocd)에 쓰지 않게 한다 (대화형 셸 전용)
alias argocd='command argocd --config "$TELOS_STATE_DIR/argocd/config"'
