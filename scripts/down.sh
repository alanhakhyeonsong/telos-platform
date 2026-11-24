#!/usr/bin/env bash
# 로컬 프로필의 클러스터, 네트워크, kubeconfig 를 지운다.
# 로컬 프로필 리소스(k3d-mgmt, k3d-alpha, telos-local)만 대상으로 한다.
# Harbor 가 telos-local 네트워크에 붙어 있으면 네트워크는 남긴다.
#
# 사용: scripts/down.sh --yes
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_profile local   # k3d·Docker 전용. nhncloud 클러스터는 Terraform 이 만든다

confirmed=false
for arg in "$@"; do
  case "$arg" in
    --yes) confirmed=true ;;
    *) die "알 수 없는 인자: $arg" ;;
  esac
done

$confirmed || die "삭제하려면 --yes 를 붙이세요. 대상: 클러스터 ${TELOS_CLUSTERS[*]}, 네트워크 $TELOS_NETWORK"

for cluster in "${TELOS_CLUSTERS[@]}"; do
  if cluster_exists "$cluster"; then
    log "클러스터 $cluster 삭제"
    k3d cluster delete "$cluster"
  fi
done

if docker inspect "$TELOS_EDGE_CONTAINER" >/dev/null 2>&1; then
  log "엣지 프록시 삭제: $TELOS_EDGE_CONTAINER"
  docker rm -f "$TELOS_EDGE_CONTAINER" >/dev/null
fi

if network_exists; then
  attached="$(docker network inspect "$TELOS_NETWORK" --format '{{range .Containers}}{{.Name}} {{end}}')"
  if [[ -n "${attached// /}" ]]; then
    warn "네트워크 $TELOS_NETWORK 에 남은 컨테이너가 있어 유지합니다: $attached"
  else
    log "네트워크 $TELOS_NETWORK 삭제"
    docker network rm "$TELOS_NETWORK" >/dev/null
  fi
fi

if [[ -f "$KUBECONFIG" ]]; then
  log "로컬 kubeconfig 삭제: $KUBECONFIG"
  rm -f "$KUBECONFIG"
fi
log "정리 완료"
