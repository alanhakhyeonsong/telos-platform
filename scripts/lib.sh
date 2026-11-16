#!/usr/bin/env bash
# 공통 상수와 가드. 다른 스크립트가 source 한다.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT_DIR
# shellcheck source=../profiles/local/env.sh
source "$ROOT_DIR/profiles/local/env.sh"

# 아래 상수는 이 파일을 source 하는 스크립트에서 쓴다.
# shellcheck disable=SC2034
readonly TELOS_CLUSTERS=(mgmt alpha)
# shellcheck disable=SC2034
readonly MIN_DOCKER_MEM_GIB=12
# shellcheck disable=SC2034
readonly MIN_DOCKER_CPUS=6

log()  { printf '[telos] %s\n' "$*" >&2; }
warn() { printf '[telos] WARN: %s\n' "$*" >&2; }
die()  { printf '[telos] ERROR: %s\n' "$*" >&2; exit 1; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "'$1' 명령이 없습니다. ${2:-}"
}

# KUBECONFIG 가 로컬 프로필 전용 경로인지 확인한다. 기본 ~/.kube/config 에는 사내 클러스터가 있다.
guard_kubeconfig() {
  local expected="$TELOS_STATE_DIR/kubeconfig"
  [[ "${KUBECONFIG:-}" == "$expected" ]] \
    || die "KUBECONFIG 가 로컬 프로필 경로가 아닙니다 (현재: ${KUBECONFIG:-<unset>}, 기대: $expected)"
}

# 프로필 인벤토리에 있는 컨텍스트에만 kubectl 을 보낸다 (design.md §3.9.3).
# 이름 접두사로 판단하지 않는다. 사내 클러스터 컨텍스트와 이름 체계가 겹칠 수 있다.
kctl() {
  local ctx="$1" allowed; shift
  allowed=" $(allowed_contexts | tr '\n' ' ')"
  [[ "$allowed" == *" $ctx "* ]] || die "프로필 '$TELOS_PROFILE' 인벤토리에 없는 컨텍스트입니다: $ctx"
  guard_kubeconfig
  kubectl --kubeconfig "$KUBECONFIG" --context "$ctx" "$@"
}

cluster_exists() { k3d cluster get "$1" >/dev/null 2>&1; }
network_exists() { docker network inspect "$TELOS_NETWORK" >/dev/null 2>&1; }

# 클러스터 인벤토리 (design.md §3.3.1). CLUSTER_ID 는 이 파일에서만 읽는다.
# shellcheck disable=SC2034
readonly TELOS_INVENTORY="$ROOT_DIR/profiles/local/inventory.yaml"
# shellcheck disable=SC2034
readonly TELOS_IDENTITY_CM="telos-cluster-identity"   # kube-system 네임스페이스

# k3d 정의 파일에 고정한 k3s 이미지 → kubelet 버전 표기 (rancher/k3s:v1.35.5-k3s1 → v1.35.5+k3s1)
pinned_k3s_version() {
  local image
  image="$(yq -r '.image // ""' "$ROOT_DIR/profiles/local/k3d/$1.yaml")"
  [[ "$image" == *:v* ]] || return 1
  image="${image##*:}"
  echo "${image/-k3s/+k3s}"
}

# 클러스터(k3d 이름) → 컨텍스트 이름 telos-<프로필>-<CLUSTER_ID>
ctx_of() { echo "telos-$TELOS_PROFILE-$(inventory_field "$1" id)"; }

# 이 프로필에서 허용하는 컨텍스트 목록 (인벤토리 기준)
allowed_contexts() {
  local cluster
  for cluster in "${TELOS_CLUSTERS[@]}"; do ctx_of "$cluster"; done
}

# k3d 클러스터 이름 → 인벤토리 필드 값. 없으면 빈 문자열.
inventory_field() {
  local k3d_name="$1" field="$2"
  K3D="$k3d_name" yq -r ".clusters[] | select(.k3d == strenv(K3D)) | .${field} // \"\"" "$TELOS_INVENTORY"
}
