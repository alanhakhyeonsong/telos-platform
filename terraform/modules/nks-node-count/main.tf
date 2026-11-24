# 생성 후 노드 수 조정 전용 모듈. 클러스터를 소유하지 않아도 cluster_id 만 있으면 쓸 수 있다.
#
# provider 1.0.10 cluster_resize_v1 동작 (소스 확인, platform-terraform 검증 기록):
# - create, update 모두 즉시 Resize API 를 호출하고 클러스터가 UPDATE_COMPLETE 가 될 때까지 기다린다(기본 60분).
# - destroy 는 state 에서만 빠진다. 노드는 줄지 않는다.
# - Read 는 node_count 를 다시 읽지 않는다. Resize 가 실패해도 state 에는 목표값이 남는다.
#   그래서 아래 check "node_count_drift" 로 실제 노드 수를 따로 비교한다.
#
# 쓰는 규칙
# - node_counts 에는 이미 만들어진 노드그룹만 적는다. 이름으로 조회하므로 없는 노드그룹은 plan 이 실패한다.
# - 클러스터를 만드는 첫 apply 에서는 node_counts 를 비운다.
# - 추가든 값 변경이든 한 apply 에 한 항목만. Resize 중 클러스터는 UPDATE_IN_PROGRESS 라 동시 요청이 거부될 수 있다.

# Resize 대상 ID 조회. 클러스터·노드그룹이 있으면 plan 시점에 읽는다.
data "nhncloud_kubernetes_nodegroup_v1" "this" {
  for_each = var.node_counts

  cluster_id = var.cluster_id
  name       = each.key
}

resource "nhncloud_kubernetes_cluster_resize_v1" "this" {
  for_each = var.node_counts

  cluster_id   = var.cluster_id
  nodegroup_id = data.nhncloud_kubernetes_nodegroup_v1.this[each.key].id
  node_count   = each.value
}

# 실제 노드 수·상태 확인용. Resize 에 변경이 있으면 apply 때 Resize 가 끝난 뒤 읽고,
# 변경이 없으면 plan 때 읽는다. 그래서 콘솔 변경이나 지난 Resize 실패가 다음 plan 에서 경고로 보인다.
# 한 항목이라도 바뀌는 plan 에서는 모든 키가 apply 뒤로 밀린다. 그때 뜨는
# "Check block assertion known after apply" 경고는 정상이다.
data "nhncloud_kubernetes_nodegroup_v1" "actual" {
  for_each = var.node_counts

  cluster_id = var.cluster_id
  name       = each.key

  depends_on = [nhncloud_kubernetes_cluster_resize_v1.this]
}

check "node_count_drift" {
  assert {
    condition = alltrue([
      for k, v in var.node_counts : data.nhncloud_kubernetes_nodegroup_v1.actual[k].node_count == v
    ])
    error_message = format(
      "실제 노드 수가 node_counts 와 다르다: %s. 콘솔에서 바꿨거나 지난 Resize 가 실패한 것이다.",
      join(", ", [
        for k, v in var.node_counts : "${k} 실제 ${data.nhncloud_kubernetes_nodegroup_v1.actual[k].node_count} / 목표 ${v}"
        if data.nhncloud_kubernetes_nodegroup_v1.actual[k].node_count != v
      ])
    )
  }

  assert {
    condition = alltrue([
      for k in keys(var.node_counts) : !endswith(data.nhncloud_kubernetes_nodegroup_v1.actual[k].status, "_FAILED")
    ])
    error_message = format(
      "노드그룹 상태가 실패다: %s. Resize 가 비동기로 실패했을 수 있다. 콘솔에서 상태를 확인한다.",
      join(", ", [
        for k in keys(var.node_counts) : "${k} ${data.nhncloud_kubernetes_nodegroup_v1.actual[k].status} (${data.nhncloud_kubernetes_nodegroup_v1.actual[k].status_reason})"
        if endswith(data.nhncloud_kubernetes_nodegroup_v1.actual[k].status, "_FAILED")
      ])
    )
  }
}
