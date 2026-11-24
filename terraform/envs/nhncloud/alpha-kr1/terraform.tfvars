# alpha-kr1: 대상(target) 클러스터, 환경 development (ADR 0024). 테넌트 앱이 올라간다.
cluster_name = "telos-alpha-kr1"

# default-worker 1대. 노드 장애 시험이 필요하면 default_node_count 를 2 로, flavor 는 m2.c4m8 로 바꾼다 (생성 전에만, 생성 후 flavor 는 ForceNew)
worker_flavor      = "m2.c2m4"
default_node_count = 1
worker_boot_volume = { size = 50, type = "General SSD" }

# K8s API 공개, 접근 제어 없음 (2026-11-25 변경, ADR 0024). 운영자 Mac 의 프로비저너·Ansible·검증 스크립트가 직접 닿아야 한다.
# 앱 외부 노출(Gateway LB·FIP)과는 무관하다. 내릴 수 있게 prevent_destroy 를 끈다
master_api_public = true
prevent_destroy   = false

# Gateway(public) 하나
gateway_fip_names = ["alpha-kr1-public"]

# enable_nfs_csi = true  # RWX 가 필요할 때만

# NKS 노드 이미지: NHN Cloud 공개 이미지 "Rocky Linux 9.7 - Container (2026.03.10)" (2026-11-25 이미지 API 확인,
# 같은 프로젝트 기존 NKS 클러스터와 같은 이미지·kube_tag v1.34.3). 바꾸면 노드그룹이 재생성된다 (ForceNew)
node_image_id = "5c29fbbd-73a8-40a7-a0c2-bcca790e49fa"

# 생성 후 노드 수 조정. 첫 apply 에서는 비우고, 그다음부터 한 항목씩 현재 수로 넣는다.
# node_counts = {
#   default-worker = 1
# }
