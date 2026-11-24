# 신규 NKS 클러스터 전용 모듈 (처음부터 Terraform 으로 만든다. 기존 클러스터 import 는 provider 결함으로 재생성 plan 이 나온다).
#
# prevent_destroy 는 변수로 받을 수 없어서 클러스터를 두 벌 둔다 (protected, unprotected).
# 둘 중 하나만 만들어지고, 인자를 고칠 때는 두 벌을 함께 고친다. 공통 인자는 locals 로 모았다.
# 노드그룹은 prevent_destroy 를 두지 않는다. 삭제·재생성은 plan-guard 가 막고, 클러스터 보호가 우선한다.

locals {
  ca_disabled = {
    ca_enable = "False"
  }

  # availability_zone label 은 provider 가 필수로 요구한다. 빈 값이면 plan 에 null 로 보이고 임의의 가용성 영역이 된다
  cluster_labels = merge(local.ca_disabled, {
    kube_tag                      = var.kube_tag
    availability_zone             = var.availability_zone
    node_image                    = var.node_image_id
    boot_volume_size              = tostring(var.boot_volume.size)
    boot_volume_type              = var.boot_volume.type
    cert_manager_api              = "True"
    master_lb_floating_ip_enabled = var.master_lb_floating_ip_enabled ? "True" : "False"
    strict_sg_rules               = "False"
    user_script_v2                = var.user_script
  })

  addons = concat(
    var.addons,
    var.enable_nfs_csi ? [{ name = "nfs_csi_plugin", version = null, options = {} }] : [],
  )
}

resource "nhncloud_kubernetes_cluster_v1" "protected" {
  count = var.prevent_destroy ? 1 : 0

  name                = var.name
  cluster_template_id = "iaas_console"
  fixed_network       = var.network_id
  fixed_subnet        = var.subnet_id
  flavor_id           = var.flavor_id
  keypair             = var.keypair
  node_count          = var.default_node_count
  labels              = local.cluster_labels

  dynamic "addons" {
    for_each = local.addons
    content {
      name    = addons.value.name
      version = addons.value.version
      options = addons.value.options
    }
  }

  lifecycle {
    # addons 는 생성 후 콘솔이 관리한다(변경 시 재생성).
    # 노드 수는 cluster_resize_v1, 버전은 콘솔 업그레이드가 소유한다.
    ignore_changes  = [node_count, labels["kube_tag"], addons]
    prevent_destroy = true
  }
}

resource "nhncloud_kubernetes_cluster_v1" "unprotected" {
  count = var.prevent_destroy ? 0 : 1

  name                = var.name
  cluster_template_id = "iaas_console"
  fixed_network       = var.network_id
  fixed_subnet        = var.subnet_id
  flavor_id           = var.flavor_id
  keypair             = var.keypair
  node_count          = var.default_node_count
  labels              = local.cluster_labels

  dynamic "addons" {
    for_each = local.addons
    content {
      name    = addons.value.name
      version = addons.value.version
      options = addons.value.options
    }
  }

  lifecycle {
    ignore_changes = [node_count, labels["kube_tag"], addons]
  }
}

# 객체 전체를 local 로 모으면 sensitive 인 kubeconfig 때문에 모든 output 이 sensitive 가 된다. 필요한 속성만 꺼낸다
locals {
  cluster_uuid = one(concat(
    nhncloud_kubernetes_cluster_v1.protected[*].uuid,
    nhncloud_kubernetes_cluster_v1.unprotected[*].uuid,
  ))
  cluster_api_address = one(concat(
    nhncloud_kubernetes_cluster_v1.protected[*].api_address,
    nhncloud_kubernetes_cluster_v1.unprotected[*].api_address,
  ))
}

resource "nhncloud_kubernetes_nodegroup_v1" "extra" {
  for_each = var.extra_nodegroups

  cluster_id = local.cluster_uuid
  name       = each.key
  node_count = each.value.node_count
  flavor_id  = each.value.flavor_id
  image_id   = var.node_image_id

  labels = merge(local.ca_disabled, {
    availability_zone = var.availability_zone
    boot_volume_size  = tostring(each.value.boot_volume.size)
    boot_volume_type  = each.value.boot_volume.type
    user_script_v2    = var.user_script
  })

  lifecycle {
    ignore_changes = [node_count, version]
  }
}
