#!/usr/bin/env bash
# plan-guard.sh 판정 시험. terraform 을 가짜(스텁)로 바꿔 plan JSON 을 직접 넣는다. 자격 증명, 네트워크 불필요.
# 사용: scripts/tests/test-plan-guard.sh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# terraform show -json <plan> 호출을 $PLAN_JSON 파일 내용으로 대체한다
mkdir -p "$tmp/bin"
cat > "$tmp/bin/terraform" <<'STUB'
#!/usr/bin/env bash
cat "$PLAN_JSON"
STUB
chmod +x "$tmp/bin/terraform"

pass=0
fail=0

# check <이름> <기대 종료 코드> <plan JSON> [환경변수=값 ...]
check() {
  local name="$1" want="$2" json="$3" rc=0
  shift 3
  printf '%s' "$json" > "$tmp/plan.json"
  env PATH="$tmp/bin:$PATH" PLAN_JSON="$tmp/plan.json" "$@" "$ROOT_DIR/scripts/plan-guard.sh" "$tmp" "$tmp/plan.bin" >/dev/null 2>&1 || rc=$?
  if [[ "$rc" -eq "$want" ]]; then
    pass=$((pass + 1)); echo "PASS $name"
  else
    fail=$((fail + 1)); echo "FAIL $name (종료 코드 $rc, 기대 $want)"
  fi
}

create_cluster='{"resource_changes":[{"address":"a","type":"nhncloud_kubernetes_cluster_v1","change":{"actions":["create"],"before":null,"after":{"name":"telos-mgmt-kr1"}}}]}'
create_fip='{"resource_changes":[{"address":"f","type":"nhncloud_networking_floatingip_v2","change":{"actions":["create"],"before":null,"after":{"description":"telos-mgmt-kr1-ops ramos-poc (mgmt-kr1, alpha-kr1)"}}}]}'
create_ng='{"resource_changes":[{"address":"n","type":"nhncloud_kubernetes_nodegroup_v1","change":{"actions":["create"],"before":null,"after":{"name":"ci-build"}}}]}'
noop_foreign='{"resource_changes":[{"address":"x","type":"nhncloud_kubernetes_cluster_v1","change":{"actions":["no-op"],"before":{"name":"team-cluster"},"after":{"name":"team-cluster"}}}]}'
delete_cluster='{"resource_changes":[{"address":"a","type":"nhncloud_kubernetes_cluster_v1","change":{"actions":["delete","create"],"before":{"name":"telos-mgmt-kr1"},"after":{"name":"telos-mgmt-kr1"}}}]}'
foreign_update='{"resource_changes":[{"address":"x","type":"nhncloud_kubernetes_cluster_v1","change":{"actions":["update"],"before":{"name":"team-cluster"},"after":{"name":"team-cluster"}}}]}'
foreign_fip='{"resource_changes":[{"address":"f","type":"nhncloud_networking_floatingip_v2","change":{"actions":["create"],"before":null,"after":{"description":"team ingress"}}}]}'
renamed='{"resource_changes":[{"address":"a","type":"nhncloud_compute_keypair_v2","change":{"actions":["update"],"before":{"name":"telos-x"},"after":{"name":"team-x"}}}]}'
lb='{"resource_changes":[{"address":"l","type":"nhncloud_lb_loadbalancer_v2","change":{"actions":["create"],"before":null,"after":{"name":"telos-lb"}}}]}'
no_name='{"resource_changes":[{"address":"a","type":"nhncloud_compute_keypair_v2","change":{"actions":["create"],"before":null,"after":{}}}]}'

check "빈 plan 은 통과" 0 '{}'
check "telos- 클러스터 생성은 통과" 0 "$create_cluster"
check "FIP 는 description 접두사로 판정해 통과" 0 "$create_fip"
check "노드그룹은 부모를 따라가므로 이름 판정에서 뺀다" 0 "$create_ng"
check "no-op 은 팀 자원 이름이어도 통과" 0 "$noop_foreign"
check "삭제·재생성은 실패" 1 "$delete_cluster"
check "ALLOW_DESTROY=1 이면 삭제 검사는 통과" 0 "$delete_cluster" ALLOW_DESTROY=1
check "telos- 아닌 이름의 변경은 실패" 1 "$foreign_update"
check "telos- 아닌 이름은 ALLOW_DESTROY=1 로도 우회 불가" 1 "$foreign_update" ALLOW_DESTROY=1
check "telos- 아닌 FIP description 은 실패" 1 "$foreign_fip"
check "이름이 telos- 밖으로 바뀌면 실패" 1 "$renamed"
check "허용하지 않는 자원 종류(LB)는 실패" 1 "$lb"
check "이름을 알 수 없으면 실패" 1 "$no_name"

echo "PASS $pass, FAIL $fail"
[[ "$fail" -eq 0 ]]
