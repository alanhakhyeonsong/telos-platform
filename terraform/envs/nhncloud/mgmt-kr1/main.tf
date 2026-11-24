# nhncloud 프로필의 NKS 클러스터 하나 (ADR 0024). mgmt-kr1 과 alpha-kr1 의 main.tf 는 같고 값은 terraform.tfvars 가 정한다.
# 범위: NKS, 노드그룹, Gateway 용 FIP, Telos 전용 keypair 만 만든다. LB 는 만들지 않는다 (Envoy Gateway Service 를 보고 CCM 이 만든다).
# 모든 자원 이름은 telos- 접두사다. 이름이 다른 자원이 plan 에 나오면 scripts/plan-guard.sh 가 실패시킨다.

# Default Network 는 NKS 프로젝트의 공유 자원이다. 참조만 하고 만들거나 고치지 않는다.
data "nhncloud_networking_vpc_v2" "default" {
  name = "Default Network"
}

data "nhncloud_networking_vpcsubnet_v2" "default" {
  name = "Default Network"
}

# default-worker 와 추가 노드그룹이 쓰는 flavor 를 이름으로 한 번씩 조회한다.
data "nhncloud_compute_flavor_v2" "this" {
  for_each = toset(concat([var.worker_flavor], [for v in values(var.extra_nodegroups) : v.flavor]))
  name     = each.value
}

# Telos 전용 keypair. 공개키만 등록한다. 개인키는 $HOME/.telos/nhncloud/ssh/ 에 있고 Terraform 이 읽지 않는다 (scripts/tf.sh 가 만든다).
resource "nhncloud_compute_keypair_v2" "telos" {
  name       = var.cluster_name
  public_key = trimspace(var.ssh_public_key != null ? var.ssh_public_key : file(pathexpand(var.ssh_public_key_path)))
}

module "nks" {
  source = "../../../modules/nks-cluster"

  name                          = var.cluster_name
  kube_tag                      = var.kube_tag
  network_id                    = data.nhncloud_networking_vpc_v2.default.id
  subnet_id                     = data.nhncloud_networking_vpcsubnet_v2.default.id
  flavor_id                     = data.nhncloud_compute_flavor_v2.this[var.worker_flavor].id
  node_image_id                 = var.node_image_id
  keypair                       = nhncloud_compute_keypair_v2.telos.name
  availability_zone             = var.availability_zone
  default_node_count            = var.default_node_count
  boot_volume                   = var.worker_boot_volume
  master_lb_floating_ip_enabled = var.master_api_public
  prevent_destroy               = var.prevent_destroy
  enable_nfs_csi                = var.enable_nfs_csi

  extra_nodegroups = {
    for k, v in var.extra_nodegroups : k => {
      flavor_id   = data.nhncloud_compute_flavor_v2.this[v.flavor].id
      node_count  = v.node_count
      boot_volume = v.boot_volume
    }
  }
}

# 생성 후 노드 수 조정. node_counts 에 적은 노드그룹만 맞춘다.
# 노드그룹을 이름으로 조회하므로 클러스터를 만드는 첫 apply 에서는 node_counts 를 비운다.
# depends_on = [module.nks] 는 걸지 않는다. 걸면 노드그룹을 추가할 때마다 조회가 apply 로 미뤄지고,
# nodegroup_id 가 unknown 이 되어 기존 Resize 항목이 모두 replace 로 계획된다.
module "node_count" {
  source      = "../../../modules/nks-node-count"
  cluster_id  = module.nks.cluster_id
  node_counts = var.node_counts
}

module "gateway_fip" {
  source          = "../../../modules/floating-ip"
  names           = var.gateway_fip_names
  prevent_destroy = var.prevent_destroy
}
