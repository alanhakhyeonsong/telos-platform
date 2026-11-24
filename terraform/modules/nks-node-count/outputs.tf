output "node_counts" {
  description = "Terraform 이 맞추는 노드그룹별 목표 노드 수"
  value       = { for k, v in nhncloud_kubernetes_cluster_resize_v1.this : k => v.node_count }
}
