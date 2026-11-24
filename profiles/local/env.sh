# shellcheck shell=bash
# Telos 로컬 환경 프로필 변수.
# 사용: source profiles/local/env.sh   (telos-platform/ 에서)
#
# 이 Mac 의 기본 kubeconfig 에는 사내 클러스터가 있으므로, Telos 명령은
# 반드시 이 파일이 지정하는 KUBECONFIG 로만 실행한다.

export TELOS_PROFILE="local"
# 같은 셸에서 다른 프로필(nhncloud)을 source 한 적이 있어도 그 상태 디렉토리를 물려받지 않는다.
# 물려받으면 make down·make cluster 가 다른 프로필의 kubeconfig 를 지우거나 덮어쓴다 (2026-11-25 점검)
export TELOS_STATE_DIR="$HOME/.telos/$TELOS_PROFILE"
export KUBECONFIG="$TELOS_STATE_DIR/kubeconfig"
# nhncloud 프로필이 남긴 자격 증명·경로를 지운다 (Terraform 자격 증명, 프로필 helm 디렉토리)
unset OS_USER_ID OS_PASSWORD OS_TENANT_ID NHN_UAK_ID NHN_UAK_SECRET NHN_INSTANCE_APPKEY HELM_CONFIG_HOME HELM_CACHE_HOME HELM_DATA_HOME

export TELOS_NETWORK="telos-local"
# 네트워크 대역과 엣지 프록시 주소를 고정한다. 노드·Pod 가 *.telos.internal 을 이 주소로 찾는다 (design.md §6.1.1)
export TELOS_NETWORK_SUBNET="172.30.0.0/16"
export TELOS_EDGE_IP="172.30.255.250"
export TELOS_EDGE_CONTAINER="telos-local-edge"
export TELOS_DOMAIN="telos.internal"
# 노드·Pod 가 엣지로 찾을 이름 (k3d --host-alias). 브라우저용 이름은 Mac /etc/hosts 에 따로 넣는다
export TELOS_HOST_ALIASES="harbor.telos.internal argocd.ops.telos.internal jenkins.ops.telos.internal sso.telos.internal portal.telos.internal openbao.ops.telos.internal"

# Harbor 는 Management 클러스터 안에서 ops Gateway 뒤에 노출한다 (ADR 0011)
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
