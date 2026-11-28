#!/usr/bin/env bash
# terraform plan 결과를 검사해 위험한 계획이면 실패한다. apply 전에 scripts/tf.sh 가 항상 거친다.
# 사용: scripts/plan-guard.sh <env 디렉토리> <plan 파일>
#
# 실패 조건 (terraform show -json 으로 판정, jq 사용)
#   1. 삭제 또는 재생성(delete 를 포함한 actions)이 있다. 의도한 삭제라면 ALLOW_DESTROY=1 로 우회한다.
#      Terraform 밖에서 지워진 자원을 다시 만드는 create 도 같이 본다(resource_drift 가 삭제). FIP 는 주소가 바뀌어
#      DNS 앵커와 Gateway Service 가 함께 깨지고, 클러스터는 빈 클러스터가 된다. 의도했다면 ALLOW_DESTROY=1.
#   2. 변경 대상 자원의 이름이 telos- 접두사가 아니다 (ADR 0024: 팀 자원과 섞이지 않게). 우회 수단 없음.
#      - 이름 필드가 있는 자원은 name, FIP 는 name 이 없어 description 앞부분(telos-<이름>)을 본다.
#      - 노드그룹, Resize, 보안그룹 규칙은 부모(클러스터, 보안그룹)에 매달린 자원이라 이름 판정에서 뺀다.
#        부모가 telos- 이어야 plan 에 함께 나오므로 부모 검사로 충분하다.
#   3. Telos 가 만들기로 한 종류가 아닌 자원이 있다 (LB 는 CCM 이 만든다, ADR 0024).
set -euo pipefail

dir="${1:?env 디렉토리}"
plan="${2:?plan 파일}"
prefix="telos-"
# Telos 가 소유하는 자원 종류 (이 밖의 종류가 plan 에 나오면 실패)
allowed_types='["nhncloud_kubernetes_cluster_v1","nhncloud_kubernetes_nodegroup_v1","nhncloud_kubernetes_cluster_resize_v1","nhncloud_networking_floatingip_v2","nhncloud_compute_keypair_v2","nhncloud_networking_secgroup_v2","nhncloud_networking_secgroup_rule_v2"]'
# 이름 대신 부모를 따라가는 자원 종류
child_types='["nhncloud_kubernetes_nodegroup_v1","nhncloud_kubernetes_cluster_resize_v1","nhncloud_networking_secgroup_rule_v2"]'

plan_json="$(terraform -chdir="$dir" show -json "$plan")"

# 변경이 있는 자원만 (no-op, read 제외)
jq_common='
  def changed: .resource_changes // [] | map(select((.change.actions | . == ["no-op"] or . == ["read"]) | not));
'

danger="$(jq -r "$jq_common"'
  ([.resource_drift // [] | .[] | select(.change.after == null) | .address]) as $gone
  | changed[]
  | if (.change.actions | index("delete")) then
      "\(.change.actions | join("/"))\t\(.address)\treplace_paths=\(.change.replace_paths // [] | tostring)"
    elif ((.change.actions | index("create")) and (.address as $a | $gone | index($a))) then
      "외부 삭제 뒤 재생성\t\(.address)\t새 자원(FIP 는 새 주소)"
    else empty end' <<<"$plan_json")"

foreign="$(jq -r --arg prefix "$prefix" --argjson allowed "$allowed_types" --argjson child "$child_types" "$jq_common"'
  changed[]
  | . as $r
  | if ($allowed | index($r.type)) == null then
      "허용하지 않는 자원 종류\t\($r.address)\t\($r.type)"
    elif ($child | index($r.type)) != null then
      empty
    else
      ( if $r.type == "nhncloud_networking_floatingip_v2"
        then [($r.change.before // {}), ($r.change.after // {})] | map(.description // empty)
        else [($r.change.before // {}), ($r.change.after // {})] | map(.name // empty)
        end ) as $ids
      | if ($ids | length) == 0 then "이름을 확인할 수 없음\t\($r.address)\t\($r.type)"
        elif ($ids | map(startswith($prefix)) | all) then empty
        else "접두사 \($prefix) 아님\t\($r.address)\t\($ids | join(","))"
        end
    end' <<<"$plan_json")"

fail=0
if [[ -n "$foreign" ]]; then
  echo "plan-guard: Telos 자원이 아닌 변경이 포함되어 있습니다 (우회 불가)" >&2
  echo "$foreign" >&2
  fail=1
fi

if [[ -n "$danger" ]]; then
  echo "plan-guard: 삭제 또는 재생성이 포함되어 있습니다" >&2
  echo "$danger" >&2
  if [[ "${ALLOW_DESTROY:-0}" == "1" ]]; then
    echo "plan-guard: ALLOW_DESTROY=1 이라 삭제 검사는 통과시킵니다" >&2
  else
    fail=1
  fi
fi

if [[ "$fail" -eq 0 ]]; then
  echo "plan-guard: 삭제·재생성 없음, 변경 대상은 모두 ${prefix} 자원"
fi
exit "$fail"
