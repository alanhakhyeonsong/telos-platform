#!/usr/bin/env bash
# 클러스터 생성 전 점검. 아무것도 바꾸지 않는다 (상태 디렉토리 생성 제외).
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_profile local   # k3d·Docker 전용. nhncloud 클러스터는 Terraform 이 만든다

failures=0
check() {
  local name="$1"; shift
  if "$@"; then
    log "OK   $name"
  else
    log "FAIL $name"
    failures=$((failures + 1))
  fi
}

require_cmd docker  "Docker Desktop 을 설치하고 실행하세요."
require_cmd k3d     "brew install k3d"
require_cmd kubectl ""
require_cmd yq      "brew install yq (mikefarah/yq v4)"

docker_running() { docker info >/dev/null 2>&1; }
check "Docker 데몬 응답" docker_running
docker_running || die "Docker Desktop 이 실행 중이 아닙니다."

docker_mem_ok() {
  local bytes gib
  bytes="$(docker info --format '{{.MemTotal}}')"
  gib=$((bytes / 1024 / 1024 / 1024))
  log "     Docker 메모리 ${gib}GiB (최소 ${MIN_DOCKER_MEM_GIB}GiB)"
  (( gib >= MIN_DOCKER_MEM_GIB ))
}
check "Docker 메모리" docker_mem_ok

docker_cpu_ok() {
  local cpus
  cpus="$(docker info --format '{{.NCPU}}')"
  log "     Docker CPU ${cpus} (최소 ${MIN_DOCKER_CPUS})"
  (( cpus >= MIN_DOCKER_CPUS ))
}
check "Docker CPU" docker_cpu_ok

# 스크립트는 profiles/local/env.sh 로 KUBECONFIG 를 직접 지정한다. 여기서는 그 파일에
# 로컬 프로필 외 컨텍스트(사내 클러스터 등)가 섞여 들어오지 않았는지 본다.
kubeconfig_only_local_contexts() {
  [[ -f "$KUBECONFIG" ]] || return 0
  local foreign
  foreign="$(kubectl --kubeconfig "$KUBECONFIG" config get-contexts -o name | grep -vxF -f <(allowed_contexts) || true)"
  if [[ -n "$foreign" ]]; then
    log "     로컬 프로필 외 컨텍스트: $(echo "$foreign" | tr '\n' ' ')"
    return 1
  fi
}
check "로컬 kubeconfig 에 인벤토리 컨텍스트만 존재" kubeconfig_only_local_contexts

# kubectl 클라이언트와 k3s 서버(정의 파일의 고정 이미지) 버전 차이를 ±1 마이너 안에 둔다.
kubectl_skew_ok() {
  local pinned server_minor client_minor
  pinned="$(pinned_k3s_version mgmt)" || { log "     profiles/local/k3d/mgmt.yaml 에 k3s 이미지 고정값이 없음"; return 1; }
  server_minor="$(cut -d. -f2 <<<"$pinned")"
  client_minor="$(kubectl version --client -o json | yq -p json -r '.clientVersion.minor' | tr -dc '0-9')"
  if [[ ! "$server_minor" =~ ^[0-9]+$ || ! "$client_minor" =~ ^[0-9]+$ ]]; then
    log "     버전 파싱 실패: kubectl='${client_minor}' k3s='${pinned}'"
    return 1
  fi
  log "     kubectl 1.${client_minor}, k3s ${pinned}"
  (( client_minor - server_minor <= 1 && server_minor - client_minor <= 1 ))
}
check "kubectl 버전 차이 ±1 마이너" kubectl_skew_ok

# 두 정의 파일의 k3s 이미지가 같은지 본다.
k3s_image_same() {
  [[ "$(yq -r '.image' "$ROOT_DIR/profiles/local/k3d/mgmt.yaml")" == "$(yq -r '.image' "$ROOT_DIR/profiles/local/k3d/alpha.yaml")" ]]
}
check "mgmt / alpha k3s 이미지 동일" k3s_image_same

inventory_ok() {
  local cluster id env_name dup
  for cluster in "${TELOS_CLUSTERS[@]}"; do
    id="$(inventory_field "$cluster" id)"
    env_name="$(inventory_field "$cluster" environment)"
    [[ "$id" =~ ^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]] || { log "     인벤토리 id 없음 또는 형식 오류: $cluster → '${id}'"; return 1; }
    [[ -n "$env_name" ]] || { log "     인벤토리 environment 없음: $cluster"; return 1; }
  done
  dup="$(yq -r '.clusters[].id' "$TELOS_INVENTORY" | sort | uniq -d)"
  [[ -z "$dup" ]] || { log "     인벤토리 id 중복: $dup"; return 1; }
}
check "인벤토리 CLUSTER_ID (RFC 1123, 중복 없음)" inventory_ok

# 엣지 프록시가 쓸 호스트 443 포트. 이미 엣지가 쓰고 있으면 통과
host_443_free() {
  local owner
  owner="$(lsof -nP -iTCP:443 -sTCP:LISTEN 2>/dev/null | awk 'NR==2{print $1}')"
  [[ -z "$owner" ]] && return 0
  docker ps --format '{{.Names}} {{.Ports}}' | grep -q "^$TELOS_EDGE_CONTAINER .*:443->" && return 0
  log "     호스트 443 사용 중: $owner"
  return 1
}
check "호스트 443 포트 (엣지 프록시)" host_443_free

state_dir_private() {
  [[ "$(stat -f '%Lp' "$TELOS_STATE_DIR")" == "700" ]]
}
check "상태 디렉토리 권한 0700" state_dir_private


if (( failures > 0 )); then
  die "점검 실패 ${failures}건. 위 FAIL 항목을 해결한 뒤 다시 실행하세요."
fi
log "preflight 통과"
