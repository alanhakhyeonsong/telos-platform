variable "name" {
  description = "NKS 클러스터 이름 (telos-<CLUSTER_ID>). 바꾸면 클러스터가 재생성된다."
  type        = string

  validation {
    condition     = startswith(var.name, "telos-")
    error_message = "클러스터 이름은 telos- 접두사로 시작해야 한다 (ADR 0024, 팀 자원과 구분)."
  }
}

variable "kube_tag" {
  description = <<-EOT
    생성 시 K8s 버전. 이후 업그레이드는 콘솔에서 하고 이 값은 무시된다.
    지원 버전 확인: 콘솔 NKS 클러스터 생성 화면의 Kubernetes 버전 목록, 또는
    clustertemplate 조회(data.nhncloud_kubernetes_clustertemplate_v1)의 labels.kube_tag 후보.
  EOT
  type        = string
}

variable "network_id" {
  description = "VPC ID. Default Network 는 공유 자원이라 data source 로 넘긴다."
  type        = string
}

variable "subnet_id" {
  description = "서브넷 ID"
  type        = string
}

variable "keypair" {
  description = "노드 접속용 keypair 이름 (Telos 전용, telos- 접두사)."
  type        = string
}

variable "flavor_id" {
  description = "default-worker 노드 flavor ID. 생성 후 바꾸면 클러스터가 재생성된다(ForceNew)."
  type        = string
}

variable "node_image_id" {
  description = "NKS 노드 이미지 ID (Rocky 9.x). 하드코딩하지 않고 env 에서 이름으로 조회해 넘긴다."
  type        = string
}

variable "availability_zone" {
  description = "빈 값이면 콘솔의 '임의의 가용성 영역'과 같다."
  type        = string
  default     = ""
}

variable "default_node_count" {
  description = "default-worker 노드 수 (생성 시 값). 생성 후 조정은 nks-node-count 모듈."
  type        = number
  default     = 1
}

variable "boot_volume" {
  description = "default-worker 부트 볼륨"
  type = object({
    size = number
    type = string
  })
  default = {
    size = 100
    type = "General SSD"
  }
}

variable "master_lb_floating_ip_enabled" {
  description = "true 면 K8s API 를 공개 FIP 로 연다 (mgmt-kr1). false 면 사설 (alpha-kr1). 생성 후 바꾸면 재생성된다(labels ForceNew)."
  type        = bool
}

variable "prevent_destroy" {
  description = "true 면 클러스터 destroy 를 막는다 (mgmt-kr1). alpha-kr1 은 false 로 내릴 수 있게 둔다."
  type        = bool
  default     = true
}

variable "user_script" {
  description = <<-EOT
    노드 부팅 스크립트(user_script_v2). 모든 노드그룹이 같은 값을 쓴다 (사용자 지정, 팀 클러스터와 동일).
    nfs-csi 의 NFS 마운트에 rpcbind 재시작이 필요하다. labels 는 ForceNew 라 생성 시점에 고정된다.
  EOT
  type        = string
  default     = "#!/bin/bash\nsystemctl restart rpcbind"
}

variable "enable_nfs_csi" {
  description = "true 면 nfs_csi_plugin 애드온을 추가한다. 기본은 끈다 (Harbor 등은 cinder-csi 블록 PVC)."
  type        = bool
  default     = false
}

variable "addons" {
  description = <<-EOT
    생성 시 설치할 애드온. addons 를 지정하면 기본 애드온 자동 설치를 대신하므로 필요한 것을 모두 적는다.
    nfs_csi_plugin 은 enable_nfs_csi 로 덧붙인다. version 을 비우면 API 가 호환되는 최신 버전을 고른다.
    생성 후 바꾸면 클러스터가 재생성되므로 버전 변경은 콘솔에서 한다.
    애드온 이름 표기는 platform-terraform 실측(calico, coredns, cinder_csi_plugin, metrics_server, nfs_csi_plugin)을 따르며 첫 생성 때 재확인한다.
  EOT
  type = list(object({
    name    = string
    version = optional(string)
    options = optional(map(string), {})
  }))
  default = [
    { name = "calico", options = { mode = "vxlan" } },
    { name = "coredns" },
    { name = "cinder_csi_plugin" },
    { name = "metrics_server" },
  ]
}

variable "extra_nodegroups" {
  description = "default-worker 외 추가 노드그룹 (mgmt-kr1 의 ci-build). flavor_id 는 조회한 ID."
  type = map(object({
    flavor_id   = string
    node_count  = number
    boot_volume = object({ size = number, type = string })
  }))
  default = {}
}
