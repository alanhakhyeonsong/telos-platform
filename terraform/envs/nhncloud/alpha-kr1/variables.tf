variable "cluster_name" {
  description = "NKS 클러스터 이름. telos-<CLUSTER_ID>. 바꾸면 재생성된다."
  type        = string

  validation {
    condition     = startswith(var.cluster_name, "telos-")
    error_message = "cluster_name 은 telos- 접두사로 시작해야 한다 (ADR 0024)."
  }
}

variable "kube_tag" {
  description = <<-EOT
    생성 시 K8s 버전 (팀 클러스터와 같은 v1.34.3). 생성 후 업그레이드는 콘솔이 소유하고 Terraform 은 무시한다.
    지원 버전 확인: 콘솔 NKS 클러스터 생성 화면의 버전 목록. 목록에 없으면 생성이 실패한다 (첫 apply 전에 콘솔로 확인).
  EOT
  type        = string
  default     = "v1.34.3"
}

variable "worker_flavor" {
  description = <<-EOT
    default-worker flavor 이름. 클러스터 생성 후 바꾸면 클러스터 전체가 재생성된다(ForceNew).
    prevent_destroy 와 plan-guard 가 막는다. 노드 스펙을 바꾸려면 extra_nodegroups 에 새 노드그룹을 추가해 옮긴다.
  EOT
  type        = string
}

variable "worker_boot_volume" {
  description = "default-worker 부트 볼륨 (GB, 타입)"
  type = object({
    size = number
    type = string
  })
}

variable "default_node_count" {
  description = "default-worker 노드 수 (생성 시 값, 1~2대). 2대는 노드 장애 시험용. 생성 후 조정은 node_counts."
  type        = number

  validation {
    condition     = var.default_node_count >= 1 && var.default_node_count <= 2
    error_message = "alpha-kr1 default-worker 는 1~2대다 (계획서 초기 사이징)."
  }
}

variable "extra_nodegroups" {
  description = <<-EOT
    default-worker 외 노드그룹 (mgmt-kr1 의 ci-build). flavor 는 이름이다.
    node_count 는 생성 시 값이고 생성 후 노드 수는 node_counts 로 바꾼다.
    flavor, boot_volume 은 생성 후 바꾸면 그 노드그룹이 재생성된다. 스펙 변경은 새 키를 추가해 옮긴 뒤 옛 키를 지운다.
    ci-build 의 테인트(workload=ci-build)는 클러스터 생성 후 부트스트랩 단계에서 건다.
  EOT
  type = map(object({
    flavor      = string
    node_count  = number
    boot_volume = object({ size = number, type = string })
  }))
  default = {}
}

variable "node_counts" {
  description = <<-EOT
    생성 후 노드 수 조정. 노드그룹 이름(default-worker 포함) => 목표 노드 수.
    클러스터를 만드는 첫 apply 에서는 비운다. 이미 만들어진 노드그룹만 적는다.
    처음 넣을 때는 현재 노드 수와 같은 값으로 넣는다. 추가든 값 변경이든 한 apply 에 한 항목만 바꾼다.
  EOT
  type        = map(number)
  default     = {}
}

variable "master_api_public" {
  description = "true 면 K8s API 를 공개 FIP 로 연다 (mgmt-kr1, 접근 제어 없음 ADR 0024). false 면 사설. mgmt-kr1·alpha-kr1 모두 true (ADR 0024). 생성 후 바꾸면 재생성된다."
  type        = bool
}

variable "prevent_destroy" {
  description = "true 면 클러스터와 Gateway FIP 의 destroy 를 막는다. mgmt-kr1 은 true, alpha-kr1 은 내릴 수 있게 false."
  type        = bool
}

variable "enable_nfs_csi" {
  description = "true 면 nfs_csi_plugin 애드온을 추가한다. 기본 애드온은 calico, coredns, cinder_csi_plugin, metrics_server."
  type        = bool
  default     = false
}

variable "availability_zone" {
  description = "빈 값이면 임의의 가용성 영역"
  type        = string
  default     = ""
}

variable "gateway_fip_names" {
  description = "Gateway 용 FIP 이름 집합. telos- 접두사를 뺀 이름이며 output gateway_fips 의 키가 된다 (dns.toml 의 from_output 과 맞춘다)."
  type        = set(string)
}

variable "node_image_id" {
  description = <<-EOT
    NKS 노드 이미지 UUID (Rocky 9.x). terraform.tfvars 에 적는다 (NHN Cloud 공개 이미지 ID). TF_VAR_node_image_id 로 덮어쓸 수 있다.
    이름으로 조회하는 data source(nhncloud_images_image_v2, nhncloud_images_image_ids_v2)는 provider 1.0.10 에서
    KR1 이미지 API 응답을 해석하지 못해(json: cannot unmarshal string into Go struct field .images of type bool) 쓰지 않는다.
    조회 방법 (읽기 전용)
      1. 콘솔 NKS 클러스터 생성 화면의 노드 이미지 목록에서 Rocky 9.x 를 확인하고 이미지 ID 를 복사한다.
      2. 또는 IaaS 토큰으로 GET https://kr1-api-image-infrastructure.nhncloudservice.com/v2/images 를 호출해
         이름이 "Rocky Linux 9.x - Container" 인 항목의 id 를 고른다 (후보. NKS 가 받는 이미지인지는 콘솔 목록으로 대조한다).
  EOT
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.node_image_id))
    error_message = "node_image_id 는 UUID 여야 한다. terraform.tfvars 의 node_image_id 를 확인한다."
  }
}

variable "ssh_public_key_path" {
  description = "Telos 전용 keypair 의 공개키 파일. 개인키는 같은 디렉토리에 두고 저장소에 넣지 않는다 (scripts/tf.sh 가 ssh-keygen 으로 만든다)."
  type        = string
  default     = "~/.telos/nhncloud/ssh/telos-nhncloud.pub"
}

variable "ssh_public_key" {
  description = "공개키 내용 직접 지정 (테스트용). null 이면 ssh_public_key_path 를 읽는다."
  type        = string
  default     = null
}
