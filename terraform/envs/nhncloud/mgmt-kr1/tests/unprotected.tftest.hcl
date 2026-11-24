# 실행: scripts/tf.sh 와 무관하게 자격 증명 없이 돈다 (provider 를 mock 으로 바꾼다. 실제 자원은 만들지 않는다).
#   cd terraform/envs/nhncloud/mgmt-kr1 && terraform init -backend=false && terraform test
# 확인: prevent_destroy=false 면 보호 없는 자원을 만든다 (mgmt.tftest.hcl 과 state 를 나누려고 파일을 분리했다)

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

run "prevent_destroy_false_면_보호_없는_자원을_만든다" {
  command = apply
  variables { prevent_destroy = false }

  assert {
    condition     = !module.nks.destroy_protected && !module.gateway_fip.destroy_protected
    error_message = "prevent_destroy=false 분기가 동작하지 않는다"
  }
}
