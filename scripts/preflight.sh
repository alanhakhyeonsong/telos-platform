#!/usr/bin/env bash
# 클러스터 생성 전 점검. 아무것도 바꾸지 않는다 (실습 디렉토리 생성 제외).
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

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

# 스크립트는 lab/env.sh 로 KUBECONFIG 를 직접 지정한다. 여기서는 그 파일에
# 실습 외 컨텍스트(사내 클러스터 등)가 섞여 들어오지 않았는지 본다.
kubeconfig_only_lab_contexts() {
  [[ -f "$KUBECONFIG" ]] || return 0
  local foreign
  foreign="$(kubectl --kubeconfig "$KUBECONFIG" config get-contexts -o name | grep -v '^k3d-' || true)"
  if [[ -n "$foreign" ]]; then
    log "     실습 외 컨텍스트: $(echo "$foreign" | tr '\n' ' ')"
    return 1
  fi
}
check "실습 kubeconfig 에 k3d- 컨텍스트만 존재" kubeconfig_only_lab_contexts

lab_dir_private() {
  [[ "$(stat -f '%Lp' "$TELOS_LAB_DIR")" == "700" ]]
}
check "실습 디렉토리 권한 0700" lab_dir_private


if (( failures > 0 )); then
  die "점검 실패 ${failures}건. 위 FAIL 항목을 해결한 뒤 다시 실행하세요."
fi
log "preflight 통과"
