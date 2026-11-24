# 0026. 부트스트랩은 Ansible 이 단계 목록 순서대로 도구를 배포하고, 단계마다 준비를 확인한다

- 상태: 채택
- 날짜: 2026-11-25
- 관계: ADR 0006(Terraform·Ansible·Argo CD 계층), ADR 0007(도구 기반 설정은 Ansible)을 구체화한다. ADR 0004(Argo CD 루트 Application)는 부트스트랩이 끝난 뒤의 상시 경로로 유지한다

## 배경

- 지금까지 부트스트랩은 Argo CD 와 루트 Application(app-of-apps)만 적용하고, 하위 Application 순서는 sync-wave 와 재시도에 맡겼다.
- Argo CD 는 기본 설정에서 하위 Application 의 health 를 판단하지 않는다. 그래서 루트는 wave 순서로 Application 을 만들기만 하고 앞 단계가 준비되기를 기다리지 않는다. wave 값도 실제 의존과 어긋나 있었다 (Argo CD 가 ESO 보다 먼저 ExternalSecret 을, Jenkins 가 OpenBao 보다 먼저 비밀값을 기다린다).
- OpenBao 초기화·unseal, Keycloak realm 같은 Ansible 작업이 도구 배포 중간에 끼어 있어 Argo CD 만으로는 순서를 끝까지 강제할 수 없다.
- 2026-11-25 `mgmt-kr1` 첫 부트스트랩에서 CRD 없음, 동기화 작업 정지(PostgreSQL), 비밀값 없음으로 인한 대기가 한꺼번에 나타나 원인을 가르기 어려웠다.

## 결정

| 항목 | 내용 |
|---|---|
| 순서 원본 | `telos-platform/ansible/bootstrap-phases.yml` 의 단계 목록 하나. 단계마다 Argo CD Application(디렉토리 이름), 배포 전 Ansible 작업, 배포 후 Ansible 작업, 준비 조건을 둔다 |
| 실행 | `make bootstrap` 이 단계를 순서대로 실행한다. 단계마다 그 단계의 Application 정의만 적용하고, 모두 Synced/Healthy 이며 준비 조건을 만족할 때까지 기다린 뒤 다음 단계로 간다. 시간 초과는 단계 이름과 기다린 대상을 남기고 멈춘다 |
| 상시 경로 | 마지막 단계 뒤 루트 Application `root-<Management CLUSTER_ID>` 를 적용한다. 루트는 이미 있는 Application 을 그대로 넘겨받고, 이후 변경은 GitOps 로만 한다 |
| 누락 방지 | `clusters/<id>/*/application.yaml` 의 모든 Application 은 정확히 한 단계에 있어야 한다. 부트스트랩이 시작할 때 검사하고 어긋나면 멈춘다 |
| 비밀값 이관 | `secrets_handoff` 는 큐에 쌓인 비밀값을 단계마다 KV·ExternalSecret 으로 넘긴다 (뒤 단계가 쓰는 값이 먼저 있어야 한다) |
| 재실행 | 모든 단계는 멱등이다. 중간에 멈추면 같은 명령으로 다시 실행하고, 끝난 단계는 확인만 하고 지나간다. `make configure` 는 도구 기반 설정만 다시 맞추는 용도로 남긴다 |

## 단계 (Management)

| 단계 | 배포 전 Ansible | Application | 배포 후 Ansible | 준비 조건 |
|---|---|---|---|---|
| P0 바탕 | 가드, CLUSTER_ID, 노드 역할·StorageClass, 초기 비밀값, Argo CD 설치, AppProject | (argocd 는 helm 으로 설치) | | Argo CD Ready |
| P1 CRD·연산자 | | gateway-crds, cert-manager, external-secrets(Synced 만), cloudnative-pg, kyverno, envoy-gateway | | 모두 Healthy |
| P2 인증서·진입점 | | 인증서 발급자(프로필별), gateway(적용만) | | Gateway 인증서 Ready, LB 주소가 프로필 값과 같음 |
| P3 비밀값 저장소 | | openbao(Synced 만) | OpenBao 초기화·unseal·KV·ESO 인증, ClusterSecretStore Valid 대기, 비밀값 이관 | ClusterSecretStore Valid, openbao·external-secrets Healthy |
| P4 데이터 | | postgresql | | CNPG Cluster healthy |
| P5 신원 | | keycloak | Keycloak realm·client·운영자, OpenBao OIDC, 비밀값 이관 | |
| P6 도구 | CI 공유 라이브러리 저장소 키와 그 이관, Harbor CA 번들(프로필 CA 일 때) | argocd(자기 관리), harbor, build-namespaces, jenkins | Harbor 기반 설정, 차트 저장소, 비밀값 이관 | gateway Healthy |
| P7 테넌시·포털 | | projects, tenant-gitops(Synced 만), portal(Synced 만) | 대상 클러스터 애드온(values 있는 대상만)·등록, 프로비저너 신원, 비밀값 이관 | 루트 Application Synced |

- 준비 조건은 배포 후 작업 뒤에 확인한다 (OpenBao Ready 처럼 Ansible 작업이 끝나야 성립하는 조건이 있다).
- "Synced 만" 은 health 가 뒤 단계 작업에 묶인 앱이다. 그 단계에서는 동기화만 기다리고 Healthy 는 뒤 단계 준비 조건에서 본다.
- "적용만" 은 동기화도 뒤 단계에 묶인 앱이다. gateway 의 ops SSO 정책은 P3·P6 앱이 만드는 라우트를 가리켜, 그 전에는 Argo CD 동기화가 다음 wave 로 넘어가지 못한다 (2026-11-25 실측). 이 단계는 준비 조건으로 판정한다.

세부 목록은 `bootstrap-phases.yml` 이 원본이고, 이 표는 그 요약이다.

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| Argo CD wave 강제 (Application health 판정 켜기, wave 정정) | 순서 원본이 GitOps 에 있어 평상시에도 같은 순서를 지킨다는 장점이 있다. 그러나 OpenBao 초기화처럼 중간에 Ansible 이 해야 하는 일 때문에 흐름이 Argo CD 와 Ansible 두 곳으로 나뉘고, 실패 지점이 루트 Application 의 "대기 중" 하나로만 보인다 |
| 둘 다 (wave 정정 + Ansible 단계) | 순서 정의가 두 곳이 되어 일치 검사를 따로 둬야 한다. 재해 복구도 부트스트랩을 다시 실행하는 경로로 충분하다 |
| 지금처럼 재시도에 맡기기 | 결국 수렴하더라도 언제, 왜 막혔는지 알 수 없다. 대상 환경에서 원인 분리 비용이 컸다 |

## 결과

- 얻는 것: 순서가 파일 하나로 드러나고, 부트스트랩이 멈추면 단계 이름과 기다린 대상이 바로 보인다. 로컬과 대상 프로필이 같은 순서로 올라간다.
- 잃는 것: 부트스트랩 시간이 단계 대기만큼 늘어난다. Application 을 새로 만들면 단계 목록에도 넣어야 한다 (누락 검사가 막는다). 부트스트랩 이후 GitOps 만으로 다시 올릴 때(재해 복구 등)는 sync-wave 와 재시도에 기대므로, 순서를 보장하려면 부트스트랩을 다시 실행한다.
- 다시 검토할 조건: Argo CD 의 Application 간 의존 기능이 정식 지원되면 순서 원본을 GitOps 로 옮기는 것을 검토한다.
