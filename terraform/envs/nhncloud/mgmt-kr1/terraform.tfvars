# mgmt-kr1: Management 클러스터 (ADR 0024). Argo CD, Harbor, Jenkins, 포털이 올라간다.
cluster_name = "telos-mgmt-kr1"

# default-worker (platform) 3대. 합계 12 vCPU, 24 GB 메모리 (계획서 "초기 사이징")
worker_flavor      = "m2.c4m8"
default_node_count = 3
worker_boot_volume = { size = 100, type = "General SSD" }

# 빌드 전용 노드그룹 (BuildKit 캐시). 테인트 workload=ci-build 는 부트스트랩에서 건다
extra_nodegroups = {
  ci-build = {
    flavor      = "m2.c8m16"
    node_count  = 1
    boot_volume = { size = 200, type = "General SSD" }
  }
}

# K8s API 공개, 접근 제어 없음 (N-D6). 보호 수단은 kubeconfig 인증서뿐이다
master_api_public = true
prevent_destroy   = true

# Gateway(public, ops) 마다 FIP 하나. LB 는 CCM 이 만든다
gateway_fip_names = ["mgmt-kr1-public", "mgmt-kr1-ops"]

# kube_tag 는 기본값(v1.34.3, 팀 클러스터와 같음). 애드온 기본값: calico, coredns, cinder_csi_plugin, metrics_server
# enable_nfs_csi = true  # RWX 가 필요할 때만 (노드 user_script_v2 의 rpcbind 재시작은 이미 들어 있다)

# NKS 노드 이미지: NHN Cloud 공개 이미지 "Rocky Linux 9.7 - Container (2026.03.10)" (2026-11-25 이미지 API 확인,
# 같은 프로젝트 기존 NKS 클러스터와 같은 이미지·kube_tag v1.34.3). 바꾸면 노드그룹이 재생성된다 (ForceNew)
node_image_id = "5c29fbbd-73a8-40a7-a0c2-bcca790e49fa"

# 생성 후 노드 수 조정. 첫 apply 에서는 비우고, 그다음부터 한 항목씩 현재 수로 넣는다.
# node_counts = {
#   default-worker = 3
# }
