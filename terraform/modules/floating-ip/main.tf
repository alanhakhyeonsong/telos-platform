# Gateway 용 고정 Floating IP (ADR 0024).
# LB 는 Envoy Gateway 의 Service(type=LoadBalancer)를 보고 CCM 이 만든다. 이 모듈은 FIP 만 소유하고,
# 주소는 output 으로 내보내 EnvoyProxy 의 spec.loadBalancerIP 와 DNS 앵커(dnsplus-sync)가 쓴다.
#
# FIP 리소스에는 name 인자가 없다. 소유 표시는 description 의 앞부분(telos-<이름>)이고,
# scripts/plan-guard.sh 가 이 접두사로 Telos 자원인지 판정한다.
#
# prevent_destroy 는 변수로 받을 수 없어서 같은 자원을 두 벌 둔다 (protected, unprotected).
# 둘 중 하나만 만들어지고, 인자를 고칠 때는 두 벌을 함께 고친다. 모듈 테스트가 두 경우를 모두 확인한다.

variable "names" {
  description = "용도 이름 집합. telos- 접두사를 뺀 이름 (예: [\"mgmt-kr1-public\", \"mgmt-kr1-ops\"]). output 키로 그대로 쓴다."
  type        = set(string)
}

variable "description_suffix" {
  description = "FIP description 의 소유 표시. 형식은 ramos-poc (<클러스터 ID 목록>)."
  type        = string
  default     = "ramos-poc (mgmt-kr1, alpha-kr1)"
}

variable "pool" {
  type    = string
  default = "Public Network"
}

variable "prevent_destroy" {
  description = "true 면 destroy 를 막는다. FIP 가 바뀌면 DNS 앵커와 Service 설정이 함께 깨진다. 내릴 수 있게 둘 환경(alpha-kr1)만 false."
  type        = bool
  default     = true
}

resource "nhncloud_networking_floatingip_v2" "protected" {
  for_each = var.prevent_destroy ? var.names : toset([])

  pool        = var.pool
  description = "telos-${each.key} ${var.description_suffix}"

  lifecycle {
    prevent_destroy = true
  }
}

resource "nhncloud_networking_floatingip_v2" "unprotected" {
  for_each = var.prevent_destroy ? toset([]) : var.names

  pool        = var.pool
  description = "telos-${each.key} ${var.description_suffix}"
}

locals {
  fips = merge(
    nhncloud_networking_floatingip_v2.protected,
    nhncloud_networking_floatingip_v2.unprotected,
  )
}

output "addresses" {
  description = "이름(telos- 접두사 없음) => FIP 주소"
  value       = { for k, v in local.fips : k => v.address }
}

output "ids" {
  value = { for k, v in local.fips : k => v.id }
}

output "descriptions" {
  description = "이름 => description (plan-guard 가 telos- 접두사를 판정하는 값)"
  value       = { for k, v in local.fips : k => v.description }
}

output "destroy_protected" {
  value = length(nhncloud_networking_floatingip_v2.protected) == length(var.names)
}
