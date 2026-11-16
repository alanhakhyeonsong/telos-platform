#!/usr/bin/env bash
# 네트워크와 mgmt / alpha 클러스터를 만든다. 이미 있으면 건너뛴다 (멱등).
# Harbor 는 3단계에서 별도로 띄운다 (ADR 0003).
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

"$ROOT_DIR/scripts/preflight.sh"

if network_exists; then
  log "네트워크 $TELOS_NETWORK 있음"
else
  log "네트워크 $TELOS_NETWORK 생성"
  docker network create "$TELOS_NETWORK" >/dev/null
fi

for cluster in "${TELOS_CLUSTERS[@]}"; do
  if cluster_exists "$cluster"; then
    log "클러스터 $cluster 있음"
  else
    log "클러스터 $cluster 생성"
    k3d cluster create --config "$ROOT_DIR/lab/k3d/${cluster}.yaml"
  fi
done

log "실습 kubeconfig 갱신: $KUBECONFIG"
umask 077
tmp="$(mktemp "$TELOS_LAB_DIR/kubeconfig.XXXXXX")"
k3d kubeconfig get "${TELOS_CLUSTERS[@]}" > "$tmp"
mv "$tmp" "$KUBECONFIG"
chmod 600 "$KUBECONFIG"

"$ROOT_DIR/scripts/status.sh"
