# 0006. 인프라는 Terraform, 호스트 구성과 공통 부트스트랩은 Ansible, 클러스터 안은 Argo CD

- 상태: 채택
- 날짜: 2026-11-16

## 배경

지금은 로컬 프로필 하나를 셸 스크립트와 Makefile로 다룬다. 앞으로는 VM 참조 구성(`reference-vm`)과 실제 배포 대상(`target`)이 생기고, 대상은 NHN Cloud NKS나 AWS EKS 같은 관리형 Kubernetes일 수 있다. 셸만으로는 환경이 늘 때 멱등성, 재사용, 상태 추적이 어렵다.

Terraform, Ansible, Argo CD는 모두 "클러스터에 무언가를 설치"할 수 있어서, 경계를 정하지 않으면 같은 리소스를 두 도구가 관리하게 된다.

## 결정

| 계층 | 도구 | 범위 |
|---|---|---|
| 인프라 자원 | Terraform | 관리형 Kubernetes의 네트워크, 클러스터, 노드 그룹, LB·DNS·스토리지 등 클라우드 자원 |
| 호스트 구성, 공통 부트스트랩 | Ansible | VM 위 Kubernetes 설치, 모든 프로필 공통의 CLUSTER_ID 기록·초기 비밀값·Argo CD 최초 설치·클러스터 등록 |
| 클러스터 안 상태 | Argo CD | 부트스트랩 이후 모든 도구와 앱 |
| 진입점 | Makefile | 프로필을 받아 위 도구를 호출하는 래퍼 |

- Terraform은 클러스터 안 애플리케이션을 설치하지 않는다.
- Ansible은 Argo CD가 관리하는 리소스를 지속적으로 바꾸지 않는다. 부트스트랩이 만든 Argo CD도 이후에는 Argo CD 자신이 관리한다.
- Terraform과 Ansible은 `terraform output -json` 으로만 연결한다.
- 로컬 k3d 생성은 셸을 유지하고, 공통 부트스트랩부터 Ansible로 쓴다.

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| 셸 + Makefile 유지 | 프로필이 늘면 분기와 멱등성 처리가 스크립트에 쌓인다. 호스트 구성(VM)을 다루기 어렵다 |
| Terraform으로 클러스터 안까지 (`helm_release`) | GitOps와 소유권이 겹친다. 드리프트가 Terraform plan과 Argo CD 양쪽에 나타난다 |
| Ansible로 클라우드 자원까지 | 클라우드 자원의 상태 추적과 삭제 계획(plan)이 약하다 |
| Cluster API, Crossplane | 관리 클러스터가 또 하나 필요하다. 지금 규모에는 과하다 |

## 결과

- 얻는 것: 로컬에서 검증한 부트스트랩을 대상 환경에서 같은 코드로 실행한다. 도구마다 소유 리소스가 분명해 드리프트 원인을 좁힐 수 있다.
- 잃는 것: 도구가 셋으로 늘어 버전 고정(mise), 정적 검사(ansible-lint, terraform validate·fmt), 상태 백엔드 운영이 추가된다. Terraform state에 민감 정보가 남을 수 있어 백엔드 보안을 따로 관리해야 한다.
- 다시 검토할 조건: 관리할 클러스터 수가 많아져 클러스터 생성 자체를 선언형으로 운영해야 할 때(Cluster API, Crossplane 재검토).
