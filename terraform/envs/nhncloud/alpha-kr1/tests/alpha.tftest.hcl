# 실행: scripts/tf.sh 와 무관하게 자격 증명 없이 돈다 (provider 를 mock 으로 바꾼다. 실제 자원은 만들지 않는다).
#   cd terraform/envs/nhncloud/alpha-kr1 && terraform init -backend=false && terraform test
# 확인: user_script_v2, Gateway FIP output 키 형식(dns.toml from_output), API 공개(ADR 0024), 내릴 수 있는 구성(prevent_destroy 끔)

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

run "default_worker_가_user_script_v2_를_갖는다" {
  command = apply

  assert {
    condition     = module.nks.cluster_labels["user_script_v2"] == "#!/bin/bash\nsystemctl restart rpcbind"
    error_message = "default-worker(cluster labels) 에 user_script_v2 가 없거나 다르다"
  }
}

run "gateway_fips_키는_telos_접두사가_없는_이름이다" {
  command = apply

  assert {
    condition     = toset(keys(output.gateway_fips)) == toset(["alpha-kr1-public"])
    error_message = "gateway_fips 키가 dns.toml from_output 형식(alpha-kr1-public)과 다르다"
  }

  assert {
    condition     = module.gateway_fip.descriptions["alpha-kr1-public"] == "telos-alpha-kr1-public ramos-poc (mgmt-kr1, alpha-kr1)"
    error_message = "FIP description 이 telos-<이름> ramos-poc (...) 형식이 아니다"
  }
}

run "alpha_API_는_공개다" {
  command = apply

  assert {
    condition     = module.nks.cluster_labels["master_lb_floating_ip_enabled"] == "True"
    error_message = "alpha-kr1 API 가 공개(True)가 아니다 (ADR 0024)"
  }
}

run "alpha_는_내릴_수_있고_노드는_1대_50GB_이다" {
  command = apply

  assert {
    condition     = !module.nks.destroy_protected && !module.gateway_fip.destroy_protected
    error_message = "alpha-kr1 에 prevent_destroy 가 걸려 있다"
  }

  assert {
    condition     = var.default_node_count == 1 && module.nks.cluster_labels["boot_volume_size"] == "50" && length(module.nks.nodegroup_ids) == 0
    error_message = "default-worker 1대, 50GB, 추가 노드그룹 없음이 아니다"
  }
}

run "default_node_count_는_1_2_대만_받는다" {
  command = plan
  variables { default_node_count = 3 }

  expect_failures = [var.default_node_count]
}

run "클러스터_이름이_telos_접두사가_아니면_거부한다" {
  command = plan
  variables { cluster_name = "alpha-kr1" }

  expect_failures = [var.cluster_name]
}
