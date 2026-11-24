output "cluster_id" {
  value = local.cluster_uuid
}

output "api_address" {
  value = local.cluster_api_address
}

output "nodegroup_ids" {
  value = { for k, v in nhncloud_kubernetes_nodegroup_v1.extra : k => v.uuid }
}

# 아래 값은 비밀이 아니다. 테스트(terraform test)가 plan 없이 설정을 확인하는 데 쓴다.
output "cluster_labels" {
  description = "default-worker(클러스터)에 들어가는 labels"
  value       = local.cluster_labels
}

output "nodegroup_labels" {
  description = "추가 노드그룹별 labels"
  value       = { for k, v in nhncloud_kubernetes_nodegroup_v1.extra : k => v.labels }
}

output "addon_names" {
  value = [for a in local.addons : a.name]
}

output "destroy_protected" {
  description = "클러스터에 prevent_destroy 가 걸려 있는지"
  value       = length(nhncloud_kubernetes_cluster_v1.protected) == 1
}
