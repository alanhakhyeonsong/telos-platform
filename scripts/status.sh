#!/usr/bin/env bash
# 로컬 프로필 상태: 노드 역할·테인트, 컨테이너 자원 사용량. 읽기 전용.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_profile local   # k3d·Docker 전용. nhncloud 클러스터는 Terraform 이 만든다

require_cmd k3d "brew install k3d"
guard_kubeconfig

for cluster in "${TELOS_CLUSTERS[@]}"; do
  ctx="$(ctx_of "$cluster")"
  if ! cluster_exists "$cluster"; then
    warn "클러스터 $cluster 없음"
    continue
  fi
  log "== $ctx 노드"
  kctl "$ctx" get nodes -L workload \
    -o custom-columns='NAME:.metadata.name,STATUS:.status.conditions[-1].type,WORKLOAD:.metadata.labels.workload,TAINTS:.spec.taints[*].key,VERSION:.status.nodeInfo.kubeletVersion'
done

log "== 컨테이너 자원 사용량 (스냅샷)"
names=()
while IFS= read -r name; do
  names+=("$name")
done < <(docker ps --filter "name=k3d-" --format '{{.Names}}')   # macOS bash 3.2 호환 (mapfile 미사용)
if (( ${#names[@]} > 0 )); then
  docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' "${names[@]}"
else
  warn "실행 중인 k3d 컨테이너가 없습니다."
fi
