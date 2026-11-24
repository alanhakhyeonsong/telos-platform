variable "cluster_id" {
  description = "NKS 클러스터 UUID"
  type        = string
}

variable "node_counts" {
  description = <<-EOT
    노드그룹 이름 => 목표 노드 수. 적은 노드그룹만 Terraform 이 노드 수를 맞춘다.
    이미 만들어진 노드그룹만 적는다. 추가든 값 변경이든 한 apply 에 한 항목만 바꾼다
    (Resize 중에는 클러스터가 UPDATE_IN_PROGRESS 라 동시 요청이 거부될 수 있다).
  EOT
  type        = map(number)
  default     = {}

  validation {
    condition     = alltrue([for n in values(var.node_counts) : n != null && n >= 1 && floor(n) == n])
    error_message = "node_counts 의 값은 1 이상의 정수여야 한다."
  }
}
