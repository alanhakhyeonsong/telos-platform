#!/usr/bin/env bash
# 대상 클러스터 플랫폼 애드온 드리프트를 운영자 Mac 에서 바로 본다 (계획 infra-solver-backup-drift D, design.md §6.4).
# 클러스터 안 CronJob(telos-drift/telos-addon-drift)과 같은 판정 코드(ansible/roles/target_platform_addons/files/addon-drift.py)를
# 운영자 kubeconfig 로 돌린다. 읽기 전용이다. 설정은 마지막 `make configure` 가 남긴 $TELOS_STATE_DIR/addon-drift-config-<id>.json,
# 목록은 그 클러스터의 ConfigMap telos-drift/telos-addon-drift-inventory 다.
# 예외(CLAUDE.md §2 "kctl 만"): 판정 스크립트(Python)가 kubectl 을 직접 부른다. 컨텍스트는 인벤토리에서 오고 guard_kubeconfig 를 거친다.
# 경보가 남아 있으면 ADR 0034 Runbook(관리자 기록 지우기)을 본다
#
# 사용: scripts/drift-check.sh [check|report]   (기본 check)
#   check   드리프트 목록. 종료 코드 0 없음, 1 드리프트, 2 오류
#   report  관리자(field manager) 이름별 개수. 허용 목록(target_platform_addons_drift_allowed_managers)을 맞출 때 쓴다
# 되돌리기: make configure PROFILE=<프로필> ADDON_RECONCILE=true
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd python3
guard_kubeconfig

readonly MODE="${1:-check}"
[[ "$MODE" == "check" || "$MODE" == "report" ]] || die "모드는 check 또는 report 입니다 (입력: $MODE)"
readonly SCRIPT="$ROOT_DIR/ansible/roles/target_platform_addons/files/addon-drift.py"
readonly DRIFT_NS="telos-drift"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

rc=0
checked=0
while IFS= read -r id; do
  [[ -n "$id" ]] || continue
  config="$TELOS_STATE_DIR/addon-drift-config-$id.json"
  if [[ ! -f "$config" ]]; then
    warn "$id: $config 가 없습니다 (make configure 를 먼저 실행). 건너뜀"
    continue
  fi
  ctx="$(ctx_of "$id")"
  args=("$MODE" --config "$config" --kubectl-context "$ctx")
  if [[ "$MODE" == "check" ]]; then
    if kctl "$ctx" -n "$DRIFT_NS" get configmap telos-addon-drift-inventory -o jsonpath='{.data.inventory\.json}' \
      > "$WORK/inventory-$id.json" 2>/dev/null && [[ -s "$WORK/inventory-$id.json" ]]; then
      args+=(--inventory "$WORK/inventory-$id.json")
    else
      warn "$id: 오브젝트 목록 ConfigMap 이 없어 삭제(missing)는 보지 않습니다"
    fi
  fi
  log "$id ($MODE)"
  code=0
  python3 "$SCRIPT" "${args[@]}" || code=$?
  checked=$((checked + 1))
  if [[ "$code" -gt "$rc" ]]; then rc=$code; fi
done < <(yq -r '.clusters[] | select(.role == "target") | .id' "$TELOS_INVENTORY")

[[ "$checked" -gt 0 ]] || die "점검한 대상 클러스터가 없습니다"
if [[ "$MODE" == "check" && "$rc" -eq 1 ]]; then
  log "드리프트가 있습니다. 원인을 확인한 뒤 make configure PROFILE=$TELOS_PROFILE ADDON_RECONCILE=true 로 되돌립니다"
fi
exit "$rc"
