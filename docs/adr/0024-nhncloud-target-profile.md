# 0024. 첫 대상 프로필은 NHN Cloud NKS 두 클러스터이고, 공유 프로젝트 안에서 접두사와 소유 경계로 분리한다

- 상태: 채택
- 날짜: 2026-11-25
- 관계: ADR 0006(Terraform·Ansible·Argo CD 계층)을 대상 프로필에 적용한다. ADR 0010(Gateway API)의 외부 노출 계약을 그대로 쓴다. 인증서 발급 경로는 ADR 0025

## 배경

- 지금까지는 로컬 프로필(k3d) 하나로 1~5단계를 검증했다. design.md §3.9 의 `target` 프로필은 [미결정] 이었다.
- 대상 환경은 NHN Cloud(KR1)의 기존 사내 프로젝트 두 곳이다. DNS Plus zone 은 팀 프로젝트(이하 DNS 프로젝트)에, NKS 는 NKS 쿼터 여유가 있는 개발 프로젝트(이하 NKS 프로젝트)에 둔다. 두 프로젝트 모두 다른 팀원의 NKS·LB·VM 이 함께 있다.
- DNS 프로젝트의 NKS 클러스터 쿼터는 남은 1개였다 (2026-11-25 실측). NKS 프로젝트는 NKS 3개, CPU 128 vCore, LB 5개가 남아 있다.
- NHN Cloud Terraform provider(`nhn-cloud/nhncloud` 1.0.x)는 NKS·노드그룹·FIP·보안그룹은 다루지만 DNS Plus 는 다루지 않는다. 기존 NKS 를 import 하면 labels 결함으로 재생성 plan 이 나온다.
- NKS 는 `type: LoadBalancer` Service 를 보고 CCM 이 NHN LB 를 만든다. Service annotation 으로 리스너·프록시 프로토콜·FIP 를 정하지만, LB IP 접근 제어는 annotation 이 없다.
- 공식 문서상 노드그룹은 클러스터를 만든 사용자만 만들 수 있고, S3 자격 증명은 발급 멤버가 프로젝트에서 빠지면 만료된다.

## 결정

| 항목 | 내용 |
|---|---|
| 프로필 | `nhncloud`. 정의는 `profiles/nhncloud/`. 클러스터 `mgmt-kr1`(Management), `alpha-kr1`(대상). 로컬 `mgmt`·`alpha` 와 ID 를 나눈다 (§3.3.1 재사용 금지, GitOps `clusters/<CLUSTER_ID>/` 충돌 방지) |
| 프로젝트 분리 | NKS·노드그룹·CCM 이 만드는 LB·Gateway 용 FIP·보안그룹은 **NKS 프로젝트**. CCM 은 클러스터와 같은 프로젝트에 LB 를 만들므로 LB·FIP 는 NKS 를 따라간다. DNS zone 만 **DNS 프로젝트**에 둔다 (레코드는 공인 FIP 를 가리키므로 프로젝트가 달라도 된다) |
| 도메인 | `telos-srep.cloud`. DNS 는 DNS 프로젝트의 DNS Plus zone 이고, 레코드 원본은 `profiles/nhncloud/dns.toml`, 동기화는 `scripts/dnsplus-sync.py`(plan·apply·export, 삭제 없음, zone 허용 목록) |
| Terraform 범위 | `telos-platform/terraform/`, provider 범위는 NKS 프로젝트. NKS·노드그룹·Gateway 용 FIP·보안그룹만 만든다. NKS 프로젝트의 공유 Default Network 는 data source 로 참조만 하고 고치지 않는다. 그 밖의 팀 자원은 참조하지 않는다. 자원 이름은 `telos-` 접두사, 설명은 `ramos-poc (...)` 표기 |
| state | 로컬 (`$HOME/.telos/nhncloud/terraform/<env>/`, 0600) 로 시작한다. IaC 계정으로 바꿀 때 Object Storage(버저닝)로 옮긴다 |
| 외부 노출 | Gateway(`public`, `ops`)마다 Envoy Gateway Service 가 CCM 으로 LB 를 만든다 (TCP 443, 프록시 프로토콜, shared). Terraform 은 FIP 만 소유하고 `spec.loadBalancerIP` 와 `keep-floatingip` 로 고정한다. TLS 는 Envoy 가 cert-manager 인증서로 종단한다. LB `TERMINATED_HTTPS` 는 쓰지 않는다. `ops` 출발지 제한은 Envoy `SecurityPolicy` 로 GitOps 에 둔다. NKS CCM 은 LB 주소를 `ipMode: VIP` 로 알려 클러스터 안에서 FIP 로 가는 연결은 kube-proxy 가 Envoy 로 바로 보내고 PROXY 헤더가 없으므로, Envoy 는 PROXY 헤더를 **선택**으로 받는다 (`proxyProtocol.optional`, 2026-11-25). 클러스터 안 Pod 는 가짜 헤더로 출발지 IP 를 속일 수 있으므로 출발지 IP 제한은 클러스터 밖 요청에만 의미가 있다. 대상 클러스터(`alpha-kr1`)의 `public` Gateway 는 프로비저너가 테넌트 리스너와 함께 만들므로, NHN LB 설정(고정 FIP `loadBalancerIP`, LB 이름 `telos-alpha-kr1-public`, annotation)은 Gateway 가 아니라 GatewayClass `telos` 의 `parametersRef`(EnvoyProxy `gatewayclass`, telos-gateway 차트 `gatewayClass.envoyProxy`)로 연결해 모든 Gateway 가 물려받게 한다. PROXY 헤더 선택 수신은 Gateway `public` 을 가리키는 ClientTrafficPolicy 로 둔다 (2026-11-25, N6 계약 D4) |
| API 엔드포인트 | `mgmt-kr1`·`alpha-kr1` 모두 공개이고 접근 제어 없이 시작한다. 운영자 Mac 에서 도는 프로비저너·Ansible·검증 스크립트가 대상 클러스터 API 에 직접 닿아야 하기 때문이다 (2026-11-25, 처음에는 alpha 를 사설로 만들었다가 다시 만들었다). 보호 수단은 kubeconfig 인증서이므로 운영자 Mac 의 0600 파일로만 둔다. 앱 외부 노출(Gateway LB·FIP)은 API 공개 여부와 무관하다. **Argo CD 의 대상 클러스터 등록은 VPC 안 사설 주소**(API LB 사설 IP, TLS 서버 이름은 NKS 가 준 API 호스트 이름)로 한다 (design.md §6.1 Management → Alpha 사설 경로 유지) |
| 자격 증명 | 운영자 개인 계정의 Telos 전용 User Access Key 로 시작한다 (운영자의 다른 작업용 키와 분리). IaaS 토큰은 UAK 와 NKS 프로젝트의 Instance appkey(project id 자리)로 받는다. DNS 는 DNS 프로젝트의 DNS Plus appkey 를 쓴다. 모두 `$HOME/.telos/nhncloud/*.env` (0600) |
| 저장소 | Harbor 는 블록 PVC(cinder-csi). 클러스터에 프로젝트 전체 S3 자격 증명을 두지 않는다 |

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| 별도 개인 프로젝트 | 사내 프로젝트에 구축하기로 했다. 대신 접두사·소유 경계·zone 허용 목록으로 다른 자원과 섞이지 않게 한다 |
| 모든 자원을 DNS 프로젝트 하나에 | NKS 클러스터 쿼터가 남은 1개라 조정 신청을 기다려야 한다. DNS 와 NKS 를 나눠도 레코드가 공인 FIP 를 가리키므로 결합이 약하다 |
| 전용 VPC | 분리는 확실하지만 준비가 늘어난다. Default Network 를 참조만 하고 보안그룹으로 구분한다 |
| Terraform 이 LB 를 직접 생성 (`nhncloud_lb_*`) | NodePort 멤버를 노드 교체 때마다 맞춰야 한다. Gateway 수명과 LB 수명이 어긋난다 |
| LB 에서 TLS 종단 | 인증서를 annotation PEM(개인키가 Git 으로) 또는 Certificate Manager 로 넣어야 하고, 테넌트 와일드카드 인증서가 늘 때마다 LB 를 바꾼다 |
| 처음부터 IaC 전용 IAM 계정 | 권장안이었으나 구축 속도를 우선했다. 아래 "다시 검토할 조건" |
| API 에 운영자 IP 접근 제어 | 권장안이었으나 처음에는 열어 둔다. 아래 "다시 검토할 조건" |
| 대상 클러스터 API 사설 | 노출은 줄지만 운영자 Mac 의 도구가 닿지 않아, 작업마다 임시 FIP 를 붙이거나 mgmt 안 실행 경로를 따로 만들어야 한다 |

## 결과

- 얻는 것: 로컬에서 검증한 부트스트랩과 GitOps 정의를 프로필 값만 바꿔 대상 환경에 올린다. 팀 자원과의 경계가 이름·코드(허용 목록, plan-guard)로 드러난다.
- 잃는 것:
  - 개인 UAK 로 만든 클러스터의 노드그룹 작업은 그 사람만 할 수 있다. 감사 기록이 개인 이름으로 남는다.
  - `mgmt-kr1`·`alpha-kr1` API 가 인터넷에 열려 있다.
  - Default Network 를 공유하므로 대역·라우팅을 Telos 가 고를 수 없다.
  - DNS Plus 는 Terraform 밖이라 레코드 drift 를 스크립트 plan 으로만 본다.
- 다시 검토할 조건:
  - 다른 사람이 노드그룹을 다뤄야 하거나 state 를 원격으로 옮길 때 IaC 계정으로 바꾼다 (클러스터 재생성이 필요할 수 있다).
  - 운영 데이터가 올라가기 전, 또는 6단계 정리 시점에 두 클러스터의 API 접근 제어(운영자 IP 허용)를 켠다.
  - 팀 자원과 대역·보안그룹 충돌이 생기면 전용 VPC 로 옮긴다.
