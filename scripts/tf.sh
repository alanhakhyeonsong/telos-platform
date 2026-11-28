#!/usr/bin/env bash
# nhncloud 프로필 Terraform 래퍼 (ADR 0006, 0024). Makefile 의 tf-init, tf-plan, tf-apply 가 부른다.
# 사용: scripts/tf.sh <init|plan|apply|drift> <PROFILE> <ENV>      예: scripts/tf.sh plan nhncloud mgmt-kr1
#
# - state 는 저장소 밖 $HOME/.telos/<프로필>/terraform/<ENV>/terraform.tfstate (디렉토리 0700, 파일 0600).
#   backend "local" 은 경로를 HCL 에 적을 수 없어 init 의 -backend-config=path=... 로 넘긴다.
# - plan 은 저장한 plan 파일(같은 디렉토리, 0600)을 plan-guard 에 통과시킨다. 삭제·재생성, telos- 밖 이름이면 실패한다.
# - apply 는 CONFIRM=yes 가 있어야 하고, 방금 plan-guard 를 통과한 저장 plan 만 적용한다.
#   적용 전에 state 를 history/ 에 시각별로 복사한다(0600, 최근 STATE_HISTORY_KEEP 개). 로컬 state 를 잃거나 apply 가
#   중간에 끊겨 state 가 어긋났을 때 되돌릴 기준이다 (design.md §6.4 "인프라 자원(Terraform)").
# - drift 는 읽기 전용이다. plan 을 만들어 state·코드·실제 인프라의 차이를 분류해 보이고(scripts/tf-drift-report.sh) plan 은 지운다.
#   plan 은 state 를 고치지 않는다. 종료 코드 0 할 일 없음, 1 처리할 차이, 2 오류.
# - 자격 증명은 profiles/<프로필>/env.sh 가 환경변수로 export 한다. 값을 출력하지 않고 인자로 넘기지 않는다.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TERRAFORM="${TERRAFORM:-terraform}"

log()  { printf '[telos] %s\n' "$*" >&2; }
die()  { printf '[telos] ERROR: %s\n' "$*" >&2; exit "${DIE_CODE:-1}"; }

action="${1:-}"
profile="${2:-}"
env_id="${3:-}"
# drift 의 종료 코드 1 은 "처리할 차이" 라서, 점검 자체의 오류는 2 로 끝낸다
if [[ "$action" == "drift" ]]; then DIE_CODE=2; fi
[[ "$action" =~ ^(init|plan|apply|drift)$ ]] || die "사용: $0 <init|plan|apply|drift> <PROFILE> <ENV>"
[[ "$profile" == "nhncloud" ]] || die "Terraform 은 PROFILE=nhncloud 만 지원합니다 (현재: ${profile:-<비어 있음>})"
# ENV 는 인벤토리에 있는 CLUSTER_ID 만 받는다 (경로 조작 방지)
[[ "$env_id" =~ ^(mgmt-kr1|alpha-kr1)$ ]] || die "ENV 는 mgmt-kr1 또는 alpha-kr1 이어야 합니다 (현재: ${env_id:-<비어 있음>})"

# mise 가 mise.toml 의 terraform 버전을 고르도록 저장소 루트에서 실행한다
cd "$ROOT_DIR"
# shellcheck source=../profiles/nhncloud/env.sh
source "$ROOT_DIR/profiles/$profile/env.sh"

env_dir="$ROOT_DIR/terraform/envs/$profile/$env_id"
[[ -d "$env_dir" ]] || die "env 디렉토리가 없습니다: $env_dir"
command -v "$TERRAFORM" >/dev/null 2>&1 || die "terraform 이 없습니다. mise install 로 설치하세요 (mise.toml 에 버전 고정)"

state_dir="$TELOS_STATE_DIR/terraform/$env_id"
state_file="$state_dir/terraform.tfstate"
plan_file="$state_dir/plan.bin"
drift_plan="$state_dir/drift-plan.bin"
history_dir="$state_dir/history"
STATE_HISTORY_KEEP="${STATE_HISTORY_KEEP:-20}"
ssh_dir="$TELOS_STATE_DIR/ssh"
ssh_key="$ssh_dir/telos-nhncloud"

mkdir -p "$state_dir" "$ssh_dir"
chmod 700 "$TELOS_STATE_DIR" "$TELOS_STATE_DIR/terraform" "$state_dir" "$ssh_dir"

# Telos 전용 keypair. 이미 있으면 재사용한다. 개인키는 저장소 밖 0600, Terraform 에는 공개키만 넘어간다
ensure_ssh_key() {
  if [[ -f "$ssh_key" && -f "$ssh_key.pub" ]]; then
    # NHN Cloud keypair API 는 ed25519 공개키를 받지 않는다 (2026-11-25 실측: "failed to generate fingerprint"). RSA 만 쓴다
    grep -q '^ssh-rsa ' "$ssh_key.pub" || die "$ssh_key.pub 가 RSA 키가 아닙니다. NHN Cloud 는 RSA 공개키만 받습니다. 키를 옮겨 두고 다시 실행하세요"
    return 0
  fi
  [[ ! -e "$ssh_key" ]] || die "$ssh_key 만 있고 공개키가 없습니다. 확인 후 직접 정리하세요"
  command -v ssh-keygen >/dev/null 2>&1 || die "ssh-keygen 이 없습니다"
  ssh-keygen -q -t rsa -b 4096 -N '' -C "telos-nhncloud" -f "$ssh_key"
  log "Telos 전용 keypair 를 만들었습니다: $ssh_dir (개인키는 저장소에 넣지 않습니다)"
}

secure_files() {
  local f
  for f in "$state_file" "$state_file.backup" "$plan_file" "$drift_plan" "$ssh_key"; do
    if [[ -f "$f" ]]; then chmod 600 "$f"; fi
  done
}

require_credentials() {
  [[ -n "${OS_USER_ID:-}" && -n "${OS_PASSWORD:-}" && -n "${OS_TENANT_ID:-}" ]] \
    || die "NHN Cloud 자격 증명이 없습니다. \$HOME/.telos/$profile/uak.env, instance.env (0600) 를 확인하세요"
}

tf() { "$TERRAFORM" -chdir="$env_dir" "$@"; }

do_init() {
  tf init -input=false -backend-config="path=$state_file"
  secure_files
}

do_plan() {
  require_credentials
  ensure_ssh_key
  [[ -d "$env_dir/.terraform" ]] || die "먼저 make tf-init PROFILE=$profile ENV=$env_id 를 실행하세요"
  rm -f "$plan_file"
  tf plan -input=false -lock-timeout=60s -out="$plan_file"
  secure_files
  "$ROOT_DIR/scripts/plan-guard.sh" "$env_dir" "$plan_file"
}

# apply 직전 state 사본. 로컬 backend 의 terraform.tfstate.backup 은 한 세대뿐이라 따로 남긴다
snapshot_state() {
  [[ -s "$state_file" ]] || return 0
  [[ "$STATE_HISTORY_KEEP" =~ ^[1-9][0-9]*$ ]] || die "STATE_HISTORY_KEEP 는 1 이상의 정수입니다"
  local snap old n=0
  mkdir -p "$history_dir"
  chmod 700 "$history_dir"
  snap="$history_dir/terraform.tfstate.$(date -u +%Y%m%dT%H%M%SZ)"
  (umask 077 && cp -p "$state_file" "$snap")
  chmod 600 "$snap"
  log "적용 전 state 사본: $snap"
  # 이름이 시각순이라 역순 정렬 뒤 KEEP 개를 넘는 것만 지운다
  while IFS= read -r old; do
    n=$((n + 1))
    if [[ "$n" -gt "$STATE_HISTORY_KEEP" ]]; then rm -f "$old"; fi
  done < <(find "$history_dir" -maxdepth 1 -type f -name 'terraform.tfstate.*' | sort -r)
}

do_drift() {
  require_credentials
  ensure_ssh_key
  [[ -d "$env_dir/.terraform" ]] || die "먼저 make tf-init PROFILE=$profile ENV=$env_id 를 실행하세요"
  rm -f "$drift_plan"
  trap 'rm -f "$drift_plan"' EXIT
  log "드리프트 점검 (읽기 전용 plan): $env_id"
  # 사람이 읽는 plan 출력은 버린다. 분류는 JSON 으로 하고 값은 내보내지 않는다
  if ! tf plan -input=false -lock-timeout=60s -out="$drift_plan" >/dev/null; then
    exit 2
  fi
  secure_files
  local rc=0
  "$ROOT_DIR/scripts/tf-drift-report.sh" "$env_dir" "$drift_plan" || rc=$?
  exit "$rc"
}

do_apply() {
  [[ "${CONFIRM:-}" == "yes" ]] || die "apply 는 CONFIRM=yes 가 필요합니다 (make tf-apply PROFILE=$profile ENV=$env_id CONFIRM=yes)"
  do_plan
  snapshot_state
  log "plan-guard 를 통과한 plan 을 적용합니다: $env_id"
  tf apply -input=false -lock-timeout=60s "$plan_file"
  secure_files
  rm -f "$plan_file"
}

case "$action" in
  init)  do_init ;;
  plan)  do_plan ;;
  apply) do_apply ;;
  drift) do_drift ;;
esac
