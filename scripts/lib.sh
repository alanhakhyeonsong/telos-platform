#!/usr/bin/env bash
# 공통 상수와 가드. 다른 스크립트가 source 한다.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT_DIR
# shellcheck source=../lab/env.sh
source "$ROOT_DIR/lab/env.sh"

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

# KUBECONFIG 가 실습 전용 경로인지 확인한다. 기본 ~/.kube/config 에는 사내 클러스터가 있다.
guard_kubeconfig() {
  local expected="$TELOS_LAB_DIR/kubeconfig"
  [[ "${KUBECONFIG:-}" == "$expected" ]] \
    || die "KUBECONFIG 가 실습 경로가 아닙니다 (현재: ${KUBECONFIG:-<unset>}, 기대: $expected)"
}

# k3d- 컨텍스트에만 kubectl 을 보낸다.
kctl() {
  local ctx="$1"; shift
  [[ "$ctx" == k3d-* ]] || die "실습 컨텍스트가 아닙니다: $ctx"
  guard_kubeconfig
  kubectl --kubeconfig "$KUBECONFIG" --context "$ctx" "$@"
}

cluster_exists() { k3d cluster get "$1" >/dev/null 2>&1; }
network_exists() { docker network inspect "$TELOS_NETWORK" >/dev/null 2>&1; }
