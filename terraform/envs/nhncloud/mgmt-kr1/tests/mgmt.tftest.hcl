# 실행: scripts/tf.sh 와 무관하게 자격 증명 없이 돈다 (provider 를 mock 으로 바꾼다. 실제 자원은 만들지 않는다).
#   cd terraform/envs/nhncloud/mgmt-kr1 && terraform init -backend=false && terraform test
# 확인: 노드그룹 user_script_v2, Gateway FIP output 키 형식(dns.toml from_output), API 공개, prevent_destroy 분기

mock_provider "nhncloud" {
  mock_data "nhncloud_networking_vpc_v2" {
    defaults = { id = "00000000-0000-0000-0000-00000000000a" }
  }
  mock_data "nhncloud_networking_vpcsubnet_v2" {
    defaults = { id = "00000000-0000-0000-0000-00000000000b" }
  }
  mock_data "nhncloud_compute_flavor_v2" {
    defaults = { id = "00000000-0000-0000-0000-00000000000c" }
  }
  mock_data "nhncloud_kubernetes_nodegroup_v1" {
    defaults = { id = "ng-id", node_count = 1, status = "UPDATE_COMPLETE", status_reason = "" }
  }
  mock_resource "nhncloud_kubernetes_cluster_v1" {
    defaults = { uuid = "00000000-0000-0000-0000-0000000000c1", api_address = "https://api.example.invalid:6443" }
  }
  mock_resource "nhncloud_kubernetes_nodegroup_v1" {
    defaults = { uuid = "00000000-0000-0000-0000-0000000000e1" }
  }
  mock_resource "nhncloud_networking_floatingip_v2" {
    defaults = { address = "203.0.113.10" }
  }
}

variables {
  node_image_id  = "00000000-0000-0000-0000-00000000000d"
  ssh_public_key = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQtestonlytestonlytestonlytestonly telos-test"
}

run "default_worker_와_ci_build_모두_user_script_v2_를_갖는다" {
  command = apply

  assert {
    condition     = module.nks.cluster_labels["user_script_v2"] == "#!/bin/bash\nsystemctl restart rpcbind"
    error_message = "default-worker(cluster labels) 에 user_script_v2 가 없거나 다르다"
  }

  assert {
    condition     = module.nks.nodegroup_labels["ci-build"]["user_script_v2"] == "#!/bin/bash\nsystemctl restart rpcbind"
    error_message = "ci-build 노드그룹에 user_script_v2 가 없거나 다르다"
  }
}

run "gateway_fips_키는_telos_접두사가_없는_이름이다" {
  command = apply

  assert {
    condition     = toset(keys(output.gateway_fips)) == toset(["mgmt-kr1-public", "mgmt-kr1-ops"])
    error_message = "gateway_fips 키가 dns.toml from_output 형식(mgmt-kr1-public, mgmt-kr1-ops)과 다르다"
  }

  assert {
    condition     = alltrue([for k, v in output.gateway_fips : !startswith(k, "telos-")])
    error_message = "gateway_fips 키에 telos- 접두사가 남아 있다"
  }
}

run "FIP_description_은_telos_접두사와_소유_표시를_갖는다" {
  command = apply

  assert {
    condition     = module.gateway_fip.ids != null && nhncloud_compute_keypair_v2.telos.name == "telos-mgmt-kr1"
    error_message = "keypair 이름이 telos- 접두사가 아니다"
  }

  assert {
    condition     = module.gateway_fip.descriptions["mgmt-kr1-ops"] == "telos-mgmt-kr1-ops ramos-poc (mgmt-kr1, alpha-kr1)"
    error_message = "FIP description 이 telos-<이름> ramos-poc (...) 형식이 아니다"
  }
}

run "mgmt_는_API_공개이고_클러스터와_FIP_destroy_를_막는다" {
  command = apply

  assert {
    condition     = module.nks.cluster_labels["master_lb_floating_ip_enabled"] == "True"
    error_message = "mgmt-kr1 API 가 공개(True)가 아니다"
  }

  assert {
    condition     = module.nks.destroy_protected && module.gateway_fip.destroy_protected
    error_message = "mgmt-kr1 에 prevent_destroy 를 끈 자원이 만들어진다"
  }
}

run "노드_구성은_계획서_값이다" {
  command = apply

  assert {
    condition     = var.default_node_count == 3 && length(module.nks.nodegroup_ids) == 1
    error_message = "default-worker 3대, ci-build 1대가 아니다"
  }

  assert {
    condition     = module.nks.cluster_labels["boot_volume_size"] == "100" && module.nks.nodegroup_labels["ci-build"]["boot_volume_size"] == "200"
    error_message = "부트 볼륨 크기가 100GB, 200GB 가 아니다"
  }
}

run "애드온은_기본_네_개이고_nfs_csi_는_변수로_켠다" {
  command = apply

  assert {
    condition     = toset(module.nks.addon_names) == toset(["calico", "coredns", "cinder_csi_plugin", "metrics_server"])
    error_message = "기본 애드온이 calico, coredns, cinder_csi_plugin, metrics_server 가 아니다"
  }
}

run "enable_nfs_csi_를_켜면_nfs_csi_plugin_이_추가된다" {
  command = apply
  variables { enable_nfs_csi = true }

  assert {
    condition     = contains(module.nks.addon_names, "nfs_csi_plugin")
    error_message = "enable_nfs_csi=true 인데 nfs_csi_plugin 이 없다"
  }
}

run "클러스터_이름이_telos_접두사가_아니면_거부한다" {
  command = plan
  variables { cluster_name = "mgmt-kr1" }

  expect_failures = [var.cluster_name]
}
