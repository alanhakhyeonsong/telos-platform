# 이 output 만 Ansible, dnsplus-sync 가 읽는다 (ADR 0006). kubeconfig, 클러스터 CA 는 내보내지 않는다 (state, 로그 노출 방지).
# kubeconfig 는 scripts/nks-kubeconfig.sh 로 따로 수집한다 (N3).

output "cluster_uuid" {
  value = module.nks.cluster_id
}

output "api_address" {
  value = module.nks.api_address
}

# 키는 telos- 접두사를 뺀 이름. profiles/nhncloud/dns.toml 의 from_output "<env>.gateway_fips[<키>]" 와 맞춘다.
output "gateway_fips" {
  value = module.gateway_fip.addresses
}
