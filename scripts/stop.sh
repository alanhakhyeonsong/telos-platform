#!/usr/bin/env bash
# 로컬 프로필: 클러스터와 엣지 프록시를 멈춘다. 데이터(볼륨, PVC, 상태 디렉토리)는 그대로 둔다. 다시 켤 때는 make start.
# 대상 클러스터(alpha)를 먼저, Management 를 나중에 멈춘다 (Argo CD 가 대상에 반쯤 동기화한 채 끊기지 않게).
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_profile local   # k3d·Docker 전용. nhncloud 클러스터는 Terraform 이 만든다

order=()
for cluster in "${TELOS_CLUSTERS[@]}"; do [[ "$cluster" == mgmt ]] || order+=("$cluster"); done
order+=(mgmt)

for cluster in "${order[@]}"; do
  if cluster_exists "$cluster"; then
    log "클러스터 $cluster 중지"
    k3d cluster stop "$cluster" >/dev/null
  else
    log "클러스터 $cluster 없음 (건너뜀)"
  fi
done

if docker inspect "$TELOS_EDGE_CONTAINER" >/dev/null 2>&1; then
  log "엣지 프록시 중지: $TELOS_EDGE_CONTAINER"
  docker stop "$TELOS_EDGE_CONTAINER" >/dev/null
fi

log "중지 완료. OpenBao 는 다음 기동 때 봉인된 상태로 올라오며 make start 가 푼다"
