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
    log "클러스터 $cluster 있음 (정의 파일 변경은 반영되지 않는다. 바꾸려면 make down 후 다시 만든다)"
  else
    log "클러스터 $cluster 생성"
    k3d cluster create --config "$ROOT_DIR/profiles/local/k3d/${cluster}.yaml"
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
mv "$tmpdir/merged" "$KUBECONFIG"
rm -rf "$tmpdir"
chmod 600 "$KUBECONFIG"

# CLUSTER_ID 를 클러스터 안에 기록한다 (design.md §3.3.1). 다른 값이 이미 있으면 덮어쓰지 않는다.
for cluster in "${TELOS_CLUSTERS[@]}"; do
  ctx="k3d-${cluster}"
  id="$(inventory_field "$cluster" id)"
  env_name="$(inventory_field "$cluster" environment)"
  if [[ -z "$(kctl "$ctx" -n kube-system get configmap "$TELOS_IDENTITY_CM" -o name --ignore-not-found)" ]]; then
    log "$ctx CLUSTER_ID 기록: $id"
    kctl "$ctx" -n kube-system create configmap "$TELOS_IDENTITY_CM" \
      --from-literal=cluster-id="$id" --from-literal=environment="$env_name" >/dev/null
  else
    current="$(kctl "$ctx" -n kube-system get configmap "$TELOS_IDENTITY_CM" -o jsonpath='{.data.cluster-id}')"
    current_env="$(kctl "$ctx" -n kube-system get configmap "$TELOS_IDENTITY_CM" -o jsonpath='{.data.environment}')"
    [[ "$current" == "$id" ]] \
      || die "$ctx 의 CLUSTER_ID('${current}')가 인벤토리($id)와 다릅니다. 클러스터를 지우고 다시 만드세요."
    [[ "$current_env" == "$env_name" ]] \
      || warn "$ctx 의 environment('${current_env}')가 인벤토리($env_name)와 다릅니다. 기록은 바꾸지 않습니다."
  fi
done

"$ROOT_DIR/scripts/status.sh"
