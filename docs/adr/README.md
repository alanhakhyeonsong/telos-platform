# ADR

되돌리기 어렵거나 나중에 "왜 이렇게 했지?"가 나올 결정을 남긴다. 결정이 바뀌면 기존 ADR을 지우지 않고 상태를 `대체됨`으로 바꾸고 새 ADR을 쓴다.

| 번호 | 제목 | 상태 |
|---|---|---|
| [0001](0001-local-lab-on-k3d.md) | 로컬 검증 환경으로 k3d 사용 | 채택 |
| [0002](0002-three-local-repositories.md) | 작업 공간을 세 저장소로 나누고 설계 원본은 telos-platform 에 둔다 | 채택 |
| [0003](0003-harbor-placement-on-arm64-lab.md) | arm64 로컬 환경에서 Harbor는 클러스터 밖 별도 서버로 둔다 | 대체됨 (→ 0011) |
| [0004](0004-helm-as-default-packaging.md) | 클러스터 배포 정의는 Helm 차트를 기본으로 한다 | 채택 |
| [0005](0005-single-credential-central-policy-iam.md) | 사용자는 자격 증명 하나로 Telos API만 쓰고, 권한은 중앙 정책으로 제어한다 | 채택 (0017 이 보완) |
| [0006](0006-terraform-ansible-gitops-layers.md) | 인프라는 Terraform, 호스트 구성과 공통 부트스트랩은 Ansible, 클러스터 안은 Argo CD | 채택 |
| [0007](0007-tool-lifecycle-and-config-ownership.md) | 도구 설치는 Argo CD, 도구 내부 설정은 Ansible(기반)과 Telos 프로비저너(팀 단위)가 소유한다 | 채택 |
| [0008](0008-tenant-isolation-and-namespace-convention.md) | 테넌트 단위 격리와 네임스페이스 규칙 | 채택 |
| [0009](0009-capability-provider-model.md) | 플랫폼은 도구가 아니라 역할(capability)에 의존한다 | 채택 |
| [0010](0010-gateway-api-with-envoy-gateway.md) | 외부 노출은 Gateway API, 구현체는 Envoy Gateway | 채택 |
| [0011](0011-registry-placement-and-tenant-pull-secrets.md) | 레지스트리 배치는 프로필이 고르고, 대상 클러스터 pull 은 테넌트별 imagePullSecret 으로 한다 | 채택 |
| [0012](0012-tenant-gitops-repositories-and-pipeline-standard.md) | 사용자 앱 GitOps 는 테넌트별 저장소, 파이프라인은 pull 방식 CD 표준 | 채택 |
| [0013](0013-image-tag-policy.md) | 이미지 태그는 빌드 태그와 배포 태그(불변), 배포 기준은 digest | 채택 |
| [0014](0014-standard-app-chart-contract.md) | 표준 앱 차트 계약: 유형 하나의 차트, 플랫폼 주입 값, 고정된 보안 기본값 | 채택 |
| [0015](0015-build-cache-layers.md) | 빌드 캐시: 의존성은 PVC 와 프록시 둘 다, 레이어 캐시는 테넌트 캐시 전용 프로젝트 | 채택 |
| [0016](0016-machine-auth-and-publish-credential-path.md) | 머신의 OpenBao 인증은 JWT auth, 게시 자격 증명은 Jenkins Controller 가 SCM head 로 판정해 넘긴다 | 채택 (0020 이 AppRole 예외) |
| [0017](0017-tool-access-model.md) | OSS 도구 권한은 공통 권한 수준과 주체 분류로 맞추고, 개발자 조회는 정책에서 파생한 확장 슬롯으로만 연다 | 채택 |
| [0018](0018-portal-stack-and-scm-ports.md) | 포털은 React·TypeScript, Kotlin·Spring Boot 4.1, 헥사고날 Port & Adapter 로 만들고 Git 벤더 중립을 지킨다 | 채택 |
| [0019](0019-single-organization-tenancy.md) | 테넌트 범위는 단일 조직이고, 여러 조직 전환 여지는 테넌트 정의 필드와 Port 로 남긴다 | 채택 |
| [0020](0020-ansible-openbao-approle.md) | Ansible 기반 설정은 OpenBao AppRole 로 하고, secret_id 는 운영자가 실행마다 발급한다 | 채택 |
| [0021](0021-postgresql-and-keycloak-packaging.md) | PostgreSQL 은 CloudNativePG, Keycloak 은 keycloakx 차트로 올린다 | 채택 |
| [0022](0022-provisioner-machine-identity-and-github-app.md) | 프로비저너는 전용 머신 신원으로 로컬에서 먼저 돌고, GitHub 는 저장소별로 설치한 App 으로 연결한다 | 채택 (0033 이 클러스터 안 신원 보완) |
| [0023](0023-portal-api-response-conventions.md) | 포털 API 오류는 RFC 9457 problem+json 하나로 답하고, 성공 응답은 봉투 없이 리소스를 그대로 준다 | 채택 |
| [0024](0024-nhncloud-target-profile.md) | 첫 대상 프로필은 NHN Cloud NKS 두 클러스터이고, 공유 프로젝트 안에서 접두사와 소유 경계로 분리한다 | 채택 |
| [0025](0025-dns01-solver-for-dnsplus.md) | 대상 프로필의 와일드카드 인증서는 직접 작성한 DNS Plus DNS-01 솔버로 발급하고, 솔버를 격리한다 | 채택 |
| [0026](0026-phased-bootstrap-order.md) | 부트스트랩은 Ansible 이 단계 목록 순서대로 도구를 배포하고, 단계마다 준비를 확인한다 | 채택 |
| [0027](0027-portal-verify-policy-key-by-provisioner.md) | Management 포털 서명 검증 정책의 공개키는 프로비저너가 맞추고, 정책 본문은 GitOps 가 갖는다 | 채택 |
| [0028](0028-provisioner-secret-id-without-operator-session.md) | 운영자 세션이 없으면 프로비저너 secret_id 를 기반 설정 토큰으로 발급한다 | 채택 |
| [0029](0029-observability-first-stack.md) | 관측 1차 스택은 Management 에 Prometheus·Loki·Grafana 를 두고, 대상 클러스터는 Alloy 가 ops Gateway 로 보낸다 | 채택 |
| [0030](0030-observability-second-stack.md) | 관측 2차는 앱 신호를 OTLP 로 같은 클러스터 Alloy 에 받고, Tempo 와 Alertmanager 를 Management 에 더한다 | 채택 |
| [0031](0031-trn-logical-environment.md) | TRN 의 환경 부분은 논리 환경(mgmt, alpha, beta, prod)이고, CLUSTER_ID 는 물리 식별에만 쓴다 | 채택 |
| [0032](0032-portal-platform-catalog-pull-requests.md) | 포털은 플랫폼 카탈로그(telos-gitops)에 팀 등록 PR 만 연다. 포털 App 설치, `portal/*` 브랜치, 병합은 사람 | 채택 |
| [0033](0033-in-cluster-provisioner-identity.md) | 프로비저너는 Management 에서 별도 워크로드로 돌고, 신원은 자기 SA 토큰에서 시작한다 | 채택 |
| [0034](0034-target-addon-drift-detection.md) | 대상 클러스터 애드온 드리프트는 managedFields 로 읽기 전용 점검하고, 복구는 사람이 플래그로 한다 | 채택 |
| [0035](0035-progressive-delivery-with-argo-rollouts.md) | 점진 배포(카나리·블루그린)는 Argo Rollouts 와 Gateway API 플러그인으로 하고, 표준 앱 차트의 전략 값 하나로 고른다 | 채택 |

## 형식

```markdown
# NNNN. 제목

- 상태: 제안 | 채택 | 대체됨 (→ NNNN)
- 날짜: YYYY-MM-DD

## 배경
## 결정
## 검토한 대안
## 결과 (얻는 것, 잃는 것, 다시 검토할 조건)
```
