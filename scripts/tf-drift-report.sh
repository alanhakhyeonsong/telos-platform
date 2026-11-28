#!/usr/bin/env bash
# 저장한 terraform plan 에서 state 와 실제 인프라의 차이(드리프트)를 분류해 보여 준다. scripts/tf.sh drift 가 부른다.
# 사용: scripts/tf-drift-report.sh <env 디렉토리> <plan 파일>
#
# plan JSON 의 resource_drift(Terraform 밖에서 바뀐 것), resource_changes(apply 하면 할 일), checks(check 블록)를 합쳐 판정한다.
# 값은 출력하지 않는다. state 에는 kubeconfig 같은 민감한 값이 있으므로 바뀐 속성 이름만 보인다.
#
# 분류 (Runbook 은 design.md §6.4 "인프라 자원(Terraform)")
#   외부 삭제        Terraform 밖에서 지워졌다. apply 하면 새로 만든다(FIP 는 주소가 바뀐다). plan-guard 가 막는다
#   외부 변경·되돌림  Terraform 밖에서 바뀌었고 apply 하면 코드 값으로 되돌린다(재생성이면 plan-guard 가 막는다)
#   외부 변경·기록만  ignore_changes 필드(노드 수, kube_tag, 애드온) 등 코드가 소유하지 않는 변경. apply 할 일은 없다
#   코드 미적용      코드(tfvars·모듈)가 바뀌었는데 apply 하지 않았다
#   check 실패       check 블록(예: node_count_drift) 이 실패했다
# 종료 코드: 0 할 일 없음(기록만인 변경은 0), 1 처리할 드리프트·미적용·check 실패, 2 오류
set -euo pipefail

dir="${1:?env 디렉토리}"
plan="${2:?plan 파일}"

plan_json="$(terraform -chdir="$dir" show -json "$plan")" || exit 2

# 한 줄에 하나: <분류>\t<주소>\t<설명>. 값은 넣지 않는다
report="$(jq -r '
  # 최상위 속성 중 값이 바뀐 것의 이름. 맵·객체는 한 단계 아래 키까지 (labels.kube_tag 처럼)
  def changed_keys($b; $a):
    ([($b // {} | keys[]), ($a // {} | keys[])] | unique) as $ks
    | [ $ks[] as $k
        | select(($b[$k]) != ($a[$k]))
        | if ((($b[$k]) | type) == "object") and ((($a[$k]) | type) == "object") then
            ([(($b[$k]) | keys[]), (($a[$k]) | keys[])] | unique) as $sub
            | [ $sub[] as $s | select(($b[$k][$s]) != ($a[$k][$s])) | "\($k).\($s)" ]
            | if length == 0 then [$k] else . end | .[]
          else $k end ];
  (.resource_changes // [] | map(select(.mode != "data")) | map({key: .address, value: .change.actions}) | from_entries) as $planned
  | (.resource_drift // [] | map(select(.mode != "data"))) as $drift
  | ($drift | map(.address)) as $drifted
  | (
      ( $drift[]
        | . as $d
        | ($planned[$d.address] // ["no-op"]) as $act
        | if ($d.change.after == null) then
            "외부 삭제\t\($d.address)\tapply 계획: \($act | join("/"))"
          else
            (changed_keys($d.change.before; $d.change.after) | join(",")) as $keys
            | if ($act == ["no-op"] or $act == ["read"]) then
                "외부 변경·기록만\t\($d.address)\t속성: \($keys)"
              else
                "외부 변경·되돌림\t\($d.address)\t속성: \($keys), apply 계획: \($act | join("/"))"
              end
          end ),
      ( .resource_changes // [] | map(select(.mode != "data"))[]
        | select((.change.actions == ["no-op"] or .change.actions == ["read"]) | not)
        | select(.address as $a | ($drifted | index($a)) == null)
        | "코드 미적용\t\(.address)\tapply 계획: \(.change.actions | join("/"))" ),
      ( .checks // [] | .[] | select(.status == "fail" or .status == "error")
        | .address.to_display as $c
        | ( [.instances[]?.problems[]?.message] | if length == 0 then ["(메시지 없음)"] else . end )[]
        | "check 실패\t\($c)\t\(.)" )
    )
' <<<"$plan_json")" || exit 2

if [[ -z "$report" ]]; then
  echo "tf-drift: 드리프트 없음 (state, 코드, 실제 인프라가 같다)"
  exit 0
fi

printf '%s\n' "$report" | column -t -s $'\t' >&2 || printf '%s\n' "$report" >&2
if grep -qv '^외부 변경·기록만' <<<"$report"; then
  echo "tf-drift: 처리할 차이가 있습니다. design.md §6.4 \"인프라 자원(Terraform)\" Runbook 으로 분류별로 처리합니다" >&2
  exit 1
fi
echo "tf-drift: 코드가 소유하지 않는 필드의 외부 변경만 있습니다(기록만: CCM 의 FIP 연결, 상태 필드, 노드 수·kube_tag 등). 할 일 없음. 버전이 바뀌었으면 tfvars kube_tag 를 맞춰 기록합니다" >&2
exit 0
