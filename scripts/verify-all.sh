#!/usr/bin/env bash
# 검증 스크립트 전체를 순서대로 실행하고 PASS/FAIL 요약을 낸다 (재구축 뒤 전체 검증, 약 1시간).
# 하나가 실패해도 다음으로 넘어가고, 끝에 스크립트별 결과 표를 출력한다. 하나라도 실패하면 종료 코드 1.
#   VERIFY_ONLY="stage1 tenancy"  일부만 실행 (이름은 아래 VERIFY_SCRIPTS)
# 스크립트별 전체 로그는 $TELOS_STATE_DIR/verify-all-<시각>/<이름>.log 에 남긴다.
# 부수 효과는 각 스크립트와 같다: 샘플 앱 빌드(stage3·4, provisioner), 샘플 앱 빈 커밋과 revert(stage4), 테넌트 저장소 봇 커밋,
# 테넌트 저장소 임시 브랜치와 임시 앱 progressive-probe(progressive, 끝나면 지운다).
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

guard_kubeconfig

# 실행 순서: 클러스터 → CI → 멀티테넌시 → 빌드 → 배포 → 머신 신원 → 프로비저너 → 관측 → 점진 배포 (빌드가 있는 것은 차례로 돌린다.
# 관측은 앞 단계 빌드의 Jenkins 빌드 트레이스를 본다. 점진 배포는 빌드 없이 샘플 앱 digest 를 쓰므로 맨 뒤)
readonly VERIFY_SCRIPTS=(stage1 stage2 tenancy stage3 stage4 provisioner-identity portal-identity provisioner observe progressive)
read -r -a selected <<<"${VERIFY_ONLY:-${VERIFY_SCRIPTS[*]}}"

# 이름은 실행 전에 모두 확인한다 (중간에 멈추지 않게)
for name in "${selected[@]}"; do
  case " ${VERIFY_SCRIPTS[*]} " in *" $name "*) ;; *) die "알 수 없는 검증 이름: $name (가능: ${VERIFY_SCRIPTS[*]})" ;; esac
done

logdir="$TELOS_STATE_DIR/verify-all-$(date +%Y%m%d-%H%M)"
(umask 077; mkdir -p "$logdir")

results=()
any_failed=0
for name in "${selected[@]}"; do
  script="$ROOT_DIR/scripts/verify-$name.sh"
  out="$logdir/$name.log"
  log "== verify-$name 시작 (로그 $out)"
  start=$SECONDS
  rc=0
  {
    # 프로비저너 신원 대조군은 1회용 secret_id 와 8시간 SA 토큰이 필요하다. 매번 새로 받는다
    if [[ "$name" == "provisioner-identity" ]]; then "$ROOT_DIR/scripts/provisioner-login.sh"; fi
    "$script"
  } > "$out" 2>&1 || rc=$?
  summary="$(grep -oE 'PASS [0-9]+, FAIL [0-9]+' "$out" | tail -1 || true)"
  [[ -n "$summary" ]] || summary="요약 없음 (중간에 멈춤, 로그 확인)"
  if (( rc != 0 )); then any_failed=1; fi
  results+=("$(printf '%-22s %-4s %-26s %4d분' "verify-$name" "$([[ $rc -eq 0 ]] && echo OK || echo NG)" "$summary" $(((SECONDS - start) / 60)))")
  log "== verify-$name 끝: rc=$rc, $summary"
  if (( rc != 0 )); then grep -E '\] (FAIL|ERROR)' "$out" | sed 's/^/    /' >&2 || true; fi
done

log "== 전체 결과 ($TELOS_PROFILE)"
for line in "${results[@]}"; do log "  $line"; done
(( any_failed == 0 )) || die "검증 실패가 있습니다. 로그: $logdir"
log "전체 검증 통과"
