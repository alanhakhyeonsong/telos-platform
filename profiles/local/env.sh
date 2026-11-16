# shellcheck shell=bash
# Telos 로컬 환경 프로필 변수.
# 사용: source profiles/local/env.sh   (telos-platform/ 에서)
#
# 이 Mac 의 기본 kubeconfig 에는 사내 클러스터가 있으므로, Telos 명령은
# 반드시 이 파일이 지정하는 KUBECONFIG 로만 실행한다.

export TELOS_STATE_DIR="${TELOS_STATE_DIR:-$HOME/.telos/local}"
export KUBECONFIG="$TELOS_STATE_DIR/kubeconfig"

export TELOS_NETWORK="telos-local"

# Harbor 는 3단계에서 k3d 클러스터 밖 별도 서버로 띄운다 (ADR 0003)
export TELOS_HARBOR_HOST="harbor.telos.internal"

export TELOS_CTX_MGMT="k3d-mgmt"
export TELOS_CTX_ALPHA="k3d-alpha"

if [[ ! -d "$TELOS_STATE_DIR" ]]; then
  mkdir -p "$TELOS_STATE_DIR"
  chmod 700 "$TELOS_STATE_DIR"
fi

# argocd CLI 도 로그인 정보를 기본 경로(~/.config/argocd)에 쓰지 않게 한다 (대화형 셸 전용)
alias argocd='command argocd --config "$TELOS_STATE_DIR/argocd/config"'
