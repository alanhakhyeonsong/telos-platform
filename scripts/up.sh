#!/usr/bin/env bash
# 로컬 프로필: 네트워크와 mgmt / alpha 클러스터를 만들고 kubeconfig 를 쓴다. 이미 있으면 건너뛴다 (멱등).
# Harbor 는 3단계에서 별도로 띄운다 (ADR 0003).
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_profile local   # k3d·Docker 전용. nhncloud 클러스터는 Terraform 이 만든다

"$ROOT_DIR/scripts/preflight.sh"
"$ROOT_DIR/scripts/local-pki.sh"

if network_exists; then
  log "네트워크 $TELOS_NETWORK 있음"
else
  log "네트워크 $TELOS_NETWORK 생성"
  docker network create --subnet "$TELOS_NETWORK_SUBNET" "$TELOS_NETWORK" >/dev/null
fi

for cluster in "${TELOS_CLUSTERS[@]}"; do
  if cluster_exists "$cluster"; then
    log "클러스터 $cluster 있음 (정의 파일 변경은 반영되지 않는다. 바꾸려면 make down 후 다시 만든다)"
  else
    log "클러스터 $cluster 생성"
    alias_args=()
    for h in $TELOS_HOST_ALIASES; do alias_args+=(--host-alias "${TELOS_EDGE_IP}:${h}"); done
    k3d cluster create --config "$ROOT_DIR/profiles/local/k3d/${cluster}.yaml" \
      --registry-config "$ROOT_DIR/profiles/local/k3d/registries.yaml" \
      --volume "$TELOS_STATE_DIR/pki/ca.crt:/etc/telos/ca.crt@server:*;agent:*" \
      "${alias_args[@]}"
  fi
done

log "로컬 kubeconfig 갱신: $KUBECONFIG"
umask 077
# k3d kubeconfig get 에 클러스터를 여럿 주면 YAML 문서가 이어 붙어 나오고 kubectl 은 첫 문서만 읽는다.
# 클러스터별로 받아 kubectl 로 합친다. current-context 는 비워 --context 없는 명령이 실패하게 한다.
tmpdir="$(mktemp -d "$TELOS_STATE_DIR/kubeconfig.XXXXXX")"
trap 'rm -rf "$tmpdir"' EXIT      # 실패해도 클라이언트 키 사본을 남기지 않는다
parts=()
for cluster in "${TELOS_CLUSTERS[@]}"; do
  k3d kubeconfig get "$cluster" > "$tmpdir/$cluster"
  parts+=("$tmpdir/$cluster")
done
(IFS=:; KUBECONFIG="${parts[*]}" kubectl config view --flatten) > "$tmpdir/merged"
kubectl --kubeconfig "$tmpdir/merged" config unset current-context >/dev/null
# k3d 가 붙인 컨텍스트 이름(k3d-<이름>)을 telos-<프로필>-<CLUSTER_ID> 로 바꾼다
for cluster in "${TELOS_CLUSTERS[@]}"; do
  kubectl --kubeconfig "$tmpdir/merged" config rename-context "k3d-${cluster}" "$(ctx_of "$cluster")" >/dev/null
done
mv "$tmpdir/merged" "$KUBECONFIG"
rm -rf "$tmpdir"
chmod 600 "$KUBECONFIG"

# CLUSTER_ID 기록, 초기 비밀값, Argo CD 부트스트랩은 공통 부트스트랩(Ansible)이 한다 (make bootstrap, ADR 0006)

# 운영 도구 이름 해석과 Docker 재시작 뒤 에이전트 복구 (재시작 뒤에는 make cluster 로 다시 맞춘다)
"$ROOT_DIR/scripts/cluster-hosts.sh"

"$ROOT_DIR/scripts/local-edge.sh"

"$ROOT_DIR/scripts/status.sh"
