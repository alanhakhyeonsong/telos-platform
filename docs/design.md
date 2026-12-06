# Telos: 멀티 클러스터 GitOps 배포 플랫폼 설계

> Telos 설계 원본. GitHub 소스 변경을 Jenkins가 빌드하고, Management Cluster의 Argo CD가 독립된 Alpha Cluster에 배포하는 플랫폼을 처음부터 설계한다. 1차 구축의 완료 기준은 **소스 커밋 하나에서 출발해 Alpha에서 실행 중인 이미지까지 추적하고, 이전 버전으로 복구하는 것**이다.
>
> **이름.** Telos(텔로스)는 그리스 철학에서 어떤 활동이 지향하는 목적, 완성을 뜻한다. 이 플랫폼에서 배포의 완료는 개발자가 고른 환경에서 의도한 버전이 정상 동작하는 상태이고, 커밋·빌드·동기화는 그 목적에 이르는 단계다. 그래서 상태 표시도 "CI 성공"이 아니라 "배포 정상"을 끝으로 둔다(§4.2-6).

---

## 0) 목적 (Goal)

- 사용자는 저장소와 배포 환경만 고르고, 빌드 도구·실행 위치·자격 증명·배포 경로는 플랫폼이 관리하는 **셀프서비스 CI/CD 경로**를 만든다.
- 빌드(CI)와 배포(CD)의 권한을 분리해, **어느 한 구성요소가 뚫려도 피해가 그 구성요소의 책임 범위에서 멈추도록** 신뢰 경계를 설계한다.
- 로컬 환경 프로필(k3d)에서 같은 흐름을 단계별로 검증한 뒤, 같은 배포 정의로 대상 환경(VM, 클라우드)에 배포한다. 환경마다 달라지는 값은 환경 프로필로 분리한다(§3.9).
- 이후 Beta·Prod 클러스터를 같은 규약으로 추가할 수 있게 한다.

---

## 1) 결론 요약 (TL;DR)

1. **CI는 이미지와 Git 변경까지, CD는 Argo CD만.** Jenkins는 어떤 대상 클러스터에도 접근하지 않고, Argo CD도 클러스터마다 범위를 제한한 전용 계정으로만 접근한다.
2. **배포 경계는 세 겹으로 둔다.** GitOps 저장소의 브랜치 보호, Argo CD AppProject, 대상 클러스터의 RBAC와 어드미션 정책. 어느 한 겹만으로 권한을 판단하지 않는다.
3. **추적과 복구의 단위는 서명된 digest다.** 소스 SHA, 빌드 ID, 이미지 digest, Git 리비전을 하나로 잇고, 복구는 항상 Git revert로 한다.

---

## 2) 배경 (Context)

### 2.1 설계 표기 규약

| 표기 | 의미 |
|---|---|
| **[확정]** | 이 설계의 전제. 바꾸려면 문서를 고쳐야 한다 |
| **[제안]** | 초기 구현안. 구축·검증 결과로 바뀔 수 있다 |
| **[미결정]** | 구축 전 또는 해당 단계 전에 선택한다. 선택 기준은 §8에 둔다 |
| **(라이브 미검증)** | 설계만 되어 있고 실제 환경에서 확인하지 않은 항목 |

현재 이 문서의 모든 항목은 **(라이브 미검증)** 상태다. 단계별 실측 결과가 나오면 해당 항목에서 표기를 지운다.

### 2.2 범위

| 범위 안 | 범위 밖 |
|---|---|
| 소스 → 빌드 → 이미지 → GitOps → Alpha 배포 → 복구 | 상태 저장 워크로드의 DB 마이그레이션 자동화 |
| Management·Alpha 두 클러스터의 신뢰 경계 | Beta·Prod의 실제 구축 (등록 규약만 정의) |
| 빌드 노드 격리, 이미지 서명·검증, 드리프트 통제 | 멀티 테넌트 과금 |
| Telos 포털의 역할, 경계, 권한 모델 (§3.11) | 포털 화면 상세 설계 (별도 문서) |

### 2.3 결정 현황

| 상태 | 항목 |
|---|---|
| **[확정]** | 소스와 GitOps 배포 정의는 GitHub에서 관리한다. 소스 저장소와 GitOps 저장소는 분리한다. |
| **[확정]** | Jenkins Controller는 플랫폼 노드에서 실행하고, Kubernetes Plugin이 빌드마다 전용 빌드 노드에 임시 Agent Pod를 만든다. |
| **[확정]** | Management Cluster는 Platform Worker 3대와 CI Build Worker 1대로 구성한다. 첫 배포 대상은 자체 제어 평면을 가진 Alpha Cluster이고, Beta·Prod는 같은 등록 규약으로 추후 추가한다. |
| **[확정]** | Argo CD는 Management에 하나만 둔다(hub-spoke). Jenkins에는 어떤 대상 클러스터 권한도 주지 않는다. |
| **[확정]** | Argo CD의 대상 클러스터 계정은 cluster-admin을 쓰지 않는다. `default` AppProject는 쓰지 않는다. |
| **[확정]** | Management(Argo CD, Jenkins) 장애를 이유로 대상 클러스터의 워크로드를 바꾸지 않는다. 신규 배포만 멈춘다. |
| **[확정]** | 롤백은 Git revert로만 한다. 클러스터에 직접 적용한 변경은 break-glass 절차 밖에서는 허용하지 않는다. |
| **[확정]** | 사용자의 진입점은 **Telos 포털 하나**다. OSS 도구 웹 UI는 운영자용이 기본이고, 개발자에게는 팀 단위로 정책에서 파생한 조회(`read`)만 선택적으로 연다(§3.11.1, §3.13.8, [ADR 0017](adr/0017-tool-access-model.md)). |
| **[확정]** | 레지스트리는 **Harbor**를 쓴다(§3.12). 로컬은 클러스터 안 Helm, 대상 환경은 클러스터 밖 VM(HA)도 선택할 수 있다. 대상 클러스터 pull 은 테넌트별 robot 과 imagePullSecret 으로 한다(ADR 0011). |
| **[확정]** | 인증은 **Keycloak(사람 ID) + OpenBao(머신 자격 증명·비밀값)** 이다. 사람과 머신 ID를 분리하고, 사용자에게 OSS 도구별 계정·토큰·kubeconfig를 발급하지 않는다. 사용자는 Keycloak 자격 증명 하나로 Telos API만 쓰고, 권한은 제품·액션·리소스 정책으로 제어한다(§3.13, [ADR 0005](adr/0005-single-credential-central-policy-iam.md)). |
| **[확정]** | 플랫폼 네임스페이스는 `telos-<도구·역할>`, 테넌트별 플랫폼 영역은 `telos-<역할>-<tenant>`, 사용자 앱은 `app-<tenant>-<app>` 이다. 테넌트는 모든 영역에서 같은 ID로 격리한다(§3.15, ADR 0008). |
| **[확정]** | 비밀값 배포는 **ESO(External Secrets Operator)** 로 한다. 플랫폼·테넌트 네임스페이스의 Secret 은 OpenBao 를 원본으로 ESO 가 만든다. OpenBao(5단계) 전에는 부트스트랩·임시 역할이 같은 이름·키로 Secret 을 만들고, 5단계에서 ESO 가 그대로 넘겨받는다(§3.13.7). |
| **[확정]** | 머신의 OpenBao 인증은 **JWT auth** 다. 클러스터마다 `auth/jwt-telos-<CLUSTER_ID>`(로컬: `jwt-telos-mgmt`, `jwt-telos-alpha`) 마운트를 두고 역할을 `<namespace>/<serviceaccount>` 에 묶는다. Kubernetes auth 는 쓰지 않고, AppRole 은 클러스터 밖 실행(Ansible 기반 설정, 프로비저너·포털의 운영자 Mac 실행)에만 쓴다([ADR 0020](adr/0020-ansible-openbao-approle.md)). Management 클러스터 안 프로비저너는 자기 SA(`app-platform-portal-provisioner/portal-provisioner`)로 JWT 역할 `telos-provisioner` 에 로그인한다(로컬 AppRole 과 같은 정책, [ADR 0033](adr/0033-in-cluster-provisioner-identity.md), 2026-11-28 nhncloud 실측) (§3.6, §3.13.7, §3.14.1, [ADR 0016](adr/0016-machine-auth-and-publish-credential-path.md)). |
| **[확정]** | 빌드 게시 단계의 자격 증명은 **Jenkins Controller 가 OpenBao 에서 받아** 보호 브랜치 빌드의 게시 단계에만 넘긴다. Agent Pod 는 OpenBao 인증 수단을 갖지 않는다. 판정은 SCM head 로 하고, 발급 함수마다 판정한다(§3.13.10, [ADR 0016](adr/0016-machine-auth-and-publish-credential-path.md)). |
| **[확정]** | Keycloak 기반 설정(realm, 도구별 client, 기본 그룹)은 Ansible `community.general.keycloak_*` 모듈이, 팀 그룹과 구성원은 프로비저너가 Admin API 로 만든다(§3.14). |
| **[확정]** | 이미지 서명은 **cosign 키 기반**이고 개인키는 OpenBao Transit 에 둔다(§3.8). keyless 는 CI 가 OIDC 신원을 발급하는 환경으로 옮길 때 다시 본다(§8.1). |
| **[확정]** | `ops` Gateway 는 **Keycloak SSO 앞단 인증**(Envoy Gateway `SecurityPolicy` OIDC)으로 보호한다. 기계 호출 경로(레지스트리 API, 웹훅)는 예외로 두고 각자의 인증을 쓴다(§6.1.1). |
| **[확정]** | 포털은 React + TypeScript, Kotlin + Spring Boot 4.1, 헥사고날 Port & Adapter 로 만든다. Git 작업은 JGit(`GitRepositoryOutPort`), 벤더 API 는 GitHub·GitLab·Gitea 어댑터(`ScmVendorOutPort`)로 벤더 중립을 지킨다(§3.11.5, [ADR 0018](adr/0018-portal-stack-and-scm-ports.md)). |
| **[확정]** | 테넌트 범위는 **단일 조직**이다. 공유 Controller·빌드 노드·포털 도구 계정을 유지하고, 여러 조직 전환 여지는 테넌트 정의 필드와 Port 로 남긴다(§3.15.2, [ADR 0019](adr/0019-single-organization-tenancy.md)). |
| **[확정]** | 사용자 애플리케이션 빌드는 java/kotlin(Gradle, Maven), Go, npm, pnpm 을 필수로 지원한다(§3.7.1). |
| **[확정]** | 사용자 앱 배포 정의는 테넌트별 GitOps 저장소(`telos-gitops-<tenant>`)에 두고, 테넌트 AppProject 와 플랫폼 ApplicationSet 으로 등록한다. 표준 앱 차트는 OCI 로 버전 게시한다(§3.5, ADR 0012). |
| **[확정]** | 애플리케이션 파이프라인은 CI(빌드·테스트·이미지·서명·기록) → 게시(GitOps digest 커밋, 앱별 `autoDeploy`) → CD(Argo CD 자동 동기화, pull 방식) → 배포 확인 → 승격(같은 digest PR) 표준을 따른다. 파이프라인은 Argo CD sync 를 호출하지 않는다(§4.4). |
| **[확정]** | 외부 노출은 **Gateway API**(standard 채널, `HTTPRoute`)로 정의하고, 구현체는 **Envoy Gateway** 다. 운영자 경로(`ops`)와 사용자 경로(`public`)를 Gateway 로 나눈다(§6.1.1, [ADR 0010](adr/0010-gateway-api-with-envoy-gateway.md)). |
| **[확정]** | 플랫폼은 도구가 아니라 역할(capability)에 의존한다. 도구는 역할의 구현체로 추가·교체하고, IAM 액션·빌드 설정·포털 어댑터는 역할 단위로 고정한다(§3.16, ADR 0009). |
| **[확정]** | 플랫폼 도구는 Argo CD Application으로 설치하고, 도구 내부 설정은 Argo CD에 맡기지 않는다. 시스템 수준 기반 설정은 Ansible, 팀·앱 단위 설정은 Telos 프로비저너가 소유한다(§3.14, [ADR 0007](adr/0007-tool-lifecycle-and-config-ownership.md)). |
| **[확정]** | 관리형 Kubernetes의 인프라 자원은 **Terraform**, 호스트 구성과 모든 프로필 공통 부트스트랩은 **Ansible**, 부트스트랩 이후 클러스터 안 상태는 **Argo CD**가 맡는다. Makefile은 얇은 진입점이다(§3.9.3, [ADR 0006](adr/0006-terraform-ansible-gitops-layers.md)). |
| **[확정]** | 첫 대상 프로필은 **`nhncloud`**: NHN Cloud NKS 두 클러스터 `mgmt-kr1`·`alpha-kr1`, 도메인 `telos-srep.cloud`(DNS Plus). 사내 공유 프로젝트 안에서 `telos-` 접두사와 소유 경계로 분리하고, LB 는 Envoy Gateway Service 를 보고 CCM 이 만들며 TLS 는 Envoy 가 종단한다(§3.9, §6.1.1, [ADR 0024](adr/0024-nhncloud-target-profile.md)). 와일드카드 인증서는 직접 작성한 DNS Plus DNS-01 솔버로 발급하고 솔버를 격리한다([ADR 0025](adr/0025-dns01-solver-for-dnsplus.md)). |
| **[확정]** | 로그·트레이스·메트릭 보관 주기는 **30일**이다(§6.5). 감사 기록은 이 정책과 분리한다. |
| **[확정]** | 클러스터 안 도구와 사용자 앱의 배포 정의는 **Helm 차트 + Git의 values** 로 둔다. 플랫폼 도구는 upstream 차트, 사용자 앱은 Telos 표준 앱 차트를 쓴다(§3.5, [ADR 0004](adr/0004-helm-as-default-packaging.md)). |
| **[확정]** | 점진 배포(블루그린·카나리)는 **Argo Rollouts + Gateway API 플러그인**이다. 표준 앱 차트 `workload.strategy` 값 하나로 고르고, 포털이 진행·중단을 Argo CD resource action 으로 한다. 롤백은 그대로 Git revert 다(§4.5, [ADR 0035](adr/0035-progressive-delivery-with-argo-rollouts.md)). |
| **[제안]** | 참조 VM 구성(§3.9), 단일 Jenkins Controller, BuildKit rootless, Kyverno 이미지 검증, ESO, 정책 기반 인가 모델(§3.13.4), 관측 스택 Prometheus·Grafana·Loki·Alloy·Tempo·Alertmanager (§6.5, ADR 0029·0030). |
| **[미결정]** | 호스트와 Kubernetes 배포판(`nhncloud` 프로필 밖의 환경), 운영자 kubectl 직접 접근 규칙(§3.13.6), Beta·Prod 승인 규칙·취약점 차단 수치와 RTO·RPO 수치(설계안 §3.17, 클러스터 확보 전까지 구축 보류), 서비스 메시(Istio) 도입 여부(§8.2). |

---

## 3) 설계/구조 (Design)

### 3.1 전체 구조

실선은 첫 배포 경로, 점선은 향후 등록할 클러스터다.

```mermaid
flowchart LR
    Src["GitHub 소스 저장소"] -->|"Webhook (서명 검증)"| J
    subgraph mgmt ["Management Cluster"]
        subgraph plat ["Platform Worker x3"]
            J["Jenkins Controller"]
            Argo["Argo CD"]
            Bao["OpenBao"]
            KC["Keycloak"]
        end
        MAPI["Management API"]
        subgraph build ["CI Build Worker x1"]
            Agent["임시 Agent Pod"]
        end
        J -->|"Pod 생성 요청 (빌드 네임스페이스 한정)"| MAPI
        MAPI -->|"taint/toleration 으로 전용 배치"| Agent
    end
    Src -->|"체크아웃"| Agent
    Agent -->|"push + 서명"| Reg[("레지스트리")]
    Agent -->|"digest 반영 (봇 계정)"| GitOps["GitHub GitOps 저장소"]
    GitOps -->|"조회"| Argo
    Argo -->|"동기화 (범위 제한 SA + CA 검증)"| Alpha["Alpha Cluster"]
    Reg -->|"digest pull + 서명 검증"| Alpha
    Alpha -->|"ESO: Secret 조회"| Bao
    Argo -.->|"향후"| Future["Beta / Prod"]
```

### 3.2 구성요소 배치

| 구성요소 | 위치 | 책임 | 상태 |
|---|---|---|---|
| GitHub (소스·GitOps) | 외부 | 소스 이력과 환경별 배포 이력 분리. 저장소 연결은 설치 범위를 제한할 수 있는 GitHub App | [확정] |
| Jenkins Controller + Kubernetes Plugin | Management 플랫폼 노드 | 대기열과 Agent 수명 관리. Controller 1개, 내장 노드 executor 0개 | [확정] |
| Jenkins Agent (Gradle/Maven, BuildKit) | Management 빌드 노드 | 빌드별 작업 공간에서 테스트, 이미지 생성, 서명, GitOps 변경 | [제안] |
| Shared Library, JCasC, Job DSL | GitHub에 정의 | 공통 빌드 절차, Controller 설정, Job 생성을 버전 관리. 플러그인 버전도 고정해 복구 대상에 포함 | [제안] |
| Argo CD | Management 플랫폼 노드 | 환경별 Application과 AppProject로 Git 경로와 대상 클러스터·네임스페이스를 연결 | [확정] |
| Harbor | Management 플랫폼 노드 (amd64 환경). arm64 로컬 프로필은 클러스터 밖 별도 서버(§3.12) | 프로젝트별 robot 계정으로 CI push, 대상 클러스터 pull. cosign 서명 보관, 취약점 스캔, 태그 불변·보존 정책 | [확정] |
| Keycloak + PostgreSQL | Management 플랫폼 노드 | 사람 ID의 단일 원본. 포털 로그인, 운영자의 OSS 도구 SSO·kubectl OIDC. 서비스별 DB 계정 분리 (§3.13). PostgreSQL 은 CloudNativePG 공유 Cluster `telos-postgresql`, Keycloak 은 keycloakx 차트, 노출은 `public` 의 `sso.<도메인>` ([ADR 0021](adr/0021-postgresql-and-keycloak-packaging.md)) | [확정] |
| OpenBao + ESO | OpenBao는 Management, ESO는 Management 와 각 대상 클러스터 | 머신 자격 증명과 비밀값. 클러스터별 인증 역할로 허용 경로만 읽어 해당 네임스페이스에 Secret 동기화 (§3.13.7) | [확정] |
| Kyverno | Management 와 각 대상 클러스터 | 클러스터 안 정책 전용. 대상 클러스터: 테넌트 이미지 서명 검증(§3.8), 팀 네임스페이스 RoleBinding 생성(§3.13.6). Management: 테넌트 빌드 네임스페이스 Pod 강화(§3.7), 포털 이미지 서명 검증(5-5). 플랫폼 도구(upstream 이미지)는 대상이 아니다. 포털 인가에는 쓰지 않는다(§3.13.4). 이미지 출처·digest 강제처럼 서명이 필요 없는 규칙은 Kubernetes ValidatingAdmissionPolicy 로도 쓴다 | [확정] (5-2, Kyverno 3.9.2) |
| Prometheus, Grafana, Loki, Alloy | 저장소와 Grafana는 Management. 대상 클러스터에는 Alloy만 둔다 | 빌드 대기·Agent 자원·배포 상태·드리프트 수집 (§6.5) | [제안] |
| Telos 포털 (UI + API) | Management 플랫폼 노드 | 사용자 단일 진입점. 저장소 연결, 환경 선택, 빌드 실행, 배포 추적(소스 SHA → 빌드 → digest → 리비전 → 상태), 롤백 요청 (§3.11) | 방향 [확정], 구현 [제안] |
| 사용자 애플리케이션 | Alpha 워커 | 첫 워크로드는 상태 없는 서비스 하나 | [확정] |

### 3.3 클러스터 식별과 등록

#### 3.3.1 클러스터 식별자

- 대상 클러스터마다 **변경하지 않는 `CLUSTER_ID`** 를 둔다 (`alpha`, `beta`, `prod`). RFC 1123 라벨 형식이다.
- 이 값은 kubeconfig 컨텍스트 이름, API 주소, DNS 이름에서 유추하지 않는다. 클러스터 생성 시 인벤토리에 적고 그 값을 그대로 쓴다.
- 클러스터를 새로 만들면 새 ID를 받는다. 같은 ID를 재사용하려면 이전 클러스터의 폐기를 먼저 끝낸다.
- Argo CD 클러스터 Secret의 `name`과 라벨에 같은 ID를 쓴다. 나중에 ApplicationSet cluster generator가 이 라벨로 대상을 고른다.
- 클러스터마다 **논리 환경 `stage`**(`mgmt`, `alpha`, `beta`, `prod`)를 인벤토리에 함께 적는다. 권한 정책(TRN, §3.13.4)은 `CLUSTER_ID` 가 아니라 이 값을 쓴다. 클러스터를 다시 만들어 ID 가 바뀌어도 정책은 그대로다. 기존 `environment`(development, none)는 환경 등급으로 남긴다. [확정] ([ADR 0031](adr/0031-trn-logical-environment.md))

```yaml
# Argo CD 클러스터 등록 Secret (Management, telos-argocd 네임스페이스)
apiVersion: v1
kind: Secret
metadata:
  name: cluster-alpha
  namespace: telos-argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
    telos.io/cluster-id: alpha
    telos.io/environment: development
type: Opaque
stringData:
  name: alpha
  server: https://<alpha-api>:6443
  config: |
    {
      "bearerToken": "<OpenBao 또는 수동 주입. Git 커밋 금지>",
      "tlsClientConfig": {
        "insecure": false,
        "caData": "<Alpha CA base64>"
      }
    }
```

이 Secret은 Git에 넣지 않는다. 등록 스크립트가 OpenBao에서 값을 읽어 만들거나, ESO가 Management 쪽에서 동기화한다. [제안]

#### 3.3.2 Argo CD의 대상 클러스터 권한

`argocd cluster add` 기본 동작은 대상 클러스터에 전체 권한 ServiceAccount를 만든다. 이 설계에서는 쓰지 않는다. 대상 클러스터에 아래를 미리 만들고 그 토큰만 등록한다. [확정]

| 역할 | 범위 | 권한 |
|---|---|---|
| `argocd-deployer` (ClusterRole) | 클러스터 전체 | 네임스페이스·CRD 조회(`get`, `list`, `watch`)만. 상태 표시와 리소스 탐색용 |
| `argocd-deployer` (Role, 네임스페이스마다) | `app-*` 네임스페이스 | 표준 앱 차트가 만드는 리소스(§3.5.1: Deployment, CronJob, Service, ConfigMap, ServiceAccount, HTTPRoute, HPA, PDB, ExternalSecret, PodMonitor) 생성·수정·삭제 |

플랫폼 애드온의 권한 처리는 **1안으로 확정한다** (4단계, 2026-11-17). [확정]
- 플랫폼 애드온(cert-manager, Gateway API·Envoy Gateway, 테넌트 리스너 Gateway, 이후 ESO·Kyverno)은 부트스트랩(`make configure` 의 `target_platform_addons`)이 helm 으로 설치한다. values 는 `telos-gitops/clusters/<CLUSTER_ID>/platform/` 에 두되 Argo CD 가 동기화하지 않는다(§6.4 범위 밖 목록).
- Argo CD 에는 `telos-argocd/argocd-deployer` 의 기한 있는 토큰(720시간, 20일마다 재발급)만 등록한다. 클러스터 Secret 의 `namespaces` 를 앱 네임스페이스 목록으로, `clusterResources: false` 로 둬 감시 범위도 앱 네임스페이스로 줄인다. 목록은 프로비저너가 `kv/clusters/<id>/argocd-namespaces` 에 쓴다(§3.14.1).
- 앱 네임스페이스는 플랫폼이 미리 만든다(라벨, PSS `restricted`, pull secret, `telos-argocd-app-deployer` RoleBinding, 쿼터, 기본 한도, 기본 차단 NetworkPolicy). 5-4 부터 프로비저너가 만든다(§3.14.1, 그 전에는 임시 Ansible 역할).
- 2안(플랫폼 SA 하나로 등록하고 AppProject 로 좁힘)은 대상 클러스터 RBAC 한 겹이 사라져 채택하지 않았다.

#### 3.3.3 토큰 수명과 회전

| 항목 | 1차 구축 [제안] | 이후 [제안] |
|---|---|---|
| 토큰 종류 | `kubectl create token --duration` 으로 만든 기한 있는 토큰 (API 서버의 최대 만료 설정을 먼저 확인) | 회전을 자동화한 짧은 수명 토큰, 또는 exec 기반 인증 |
| 회전 주기 | 720시간 토큰을 20일마다 수동 회전 (§7 Runbook R3). 원본은 5-1 부터 OpenBao [확정] | 6-1 에서 OpenBao Kubernetes secrets engine + ESO 갱신으로 자동화, TTL 24시간 [확정] |
| 저장 위치 | OpenBao `kv/clusters/<CLUSTER_ID>/argocd` | 동일 |
| 금지 | Git, CI 로그, 채팅, 티켓 첨부에 토큰·kubeconfig를 남기지 않는다. 내보낸 파일은 디렉터리 0700, 파일 0600 | 동일 |

#### 3.3.4 클러스터 등록 상태

```mermaid
flowchart LR
    P["requested<br/>등록 요청"] --> V["verified<br/>소유·ID 중복 확인"]
    V --> A["active<br/>배포 대상"]
    A --> D["degraded<br/>헬스 실패"]
    D --> A
    A --> Q["quarantined<br/>자격 의심·ID 충돌"]
    D --> Q
    Q -->|"새 자격 + 승인"| A
    A --> DR["draining<br/>신규 배포 중단"]
    Q --> DR
    DR --> R["revoked<br/>자격 폐기 확인"]
```

- `active` 이고 헬스 확인을 통과한 클러스터만 신규 배포 대상이다.
- `revoked` 는 자격 폐기를 확인한 뒤에만 표시한다. 등록 기록은 지우지 않는다.
- 1차 구축에서는 이 상태를 별도 시스템 없이 Argo CD 클러스터 Secret 라벨(`telos.io/state`)과 운영 기록으로 관리한다. [제안]

### 3.4 배포 경계: AppProject

`default` 프로젝트는 원본 저장소·대상·리소스 제한이 전부 열려 있어, 저장소에 들어온 Application 하나가 어디에든 무엇이든 배포할 수 있다. 프로젝트를 용도별로 나눈다. [확정]

| AppProject | 대상 | 클러스터 범위 리소스 | 용도 |
|---|---|---|---|
| `platform-mgmt` | Management 내부 네임스페이스 | 허용 | Argo CD 자체, Jenkins, OpenBao 등 |
| (없음) | 대상 클러스터 플랫폼 애드온 | | Argo CD 가 아니라 부트스트랩이 설치한다 (§3.3.2 1안). 대상 클러스터에 플랫폼용 AppProject 를 두지 않는다 |
| `tenant-<tenant>` | 등록된 대상 클러스터의 `app-<tenant>-*` | 금지 | 테넌트 사용자 애플리케이션 (테넌트마다 하나, ADR 0012) |

```yaml
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: tenant-<tenant>
  namespace: telos-argocd
spec:
  description: 테넌트 <tenant> 사용자 애플리케이션. 클러스터 범위 리소스 금지.
  sourceRepos:                                          # 와일드카드 금지
    - <telos-gitops-<tenant> 저장소 URL>
    - <registry>/telos-charts                           # 표준 앱 차트 (OCI)
  destinations:
    - name: alpha                                       # 클러스터 Secret 의 name
      namespace: app-<tenant>-*
  clusterResourceWhitelist: []                          # Namespace, ClusterRole, CRD 생성 불가
  namespaceResourceWhitelist:                           # 표준 앱 차트가 만드는 kind 만 (§3.5.1)
    - { group: apps, kind: Deployment }
    - { group: batch, kind: CronJob }
    - { group: "", kind: Service }
    - { group: "", kind: ConfigMap }
    - { group: "", kind: ServiceAccount }
    - { group: gateway.networking.k8s.io, kind: HTTPRoute }
    - { group: autoscaling, kind: HorizontalPodAutoscaler }
    - { group: policy, kind: PodDisruptionBudget }
    - { group: external-secrets.io, kind: ExternalSecret }
    - { group: monitoring.coreos.com, kind: PodMonitor }
  orphanedResources:
    warn: true                                          # 수동 생성 리소스 탐지
  roles:
    - name: app-team-readonly
      policies:
        - p, proj:tenant-<tenant>:app-team-readonly, applications, get, tenant-<tenant>/*, allow
      groups:
        - app-developers                                # Keycloak 그룹
```

- AppProject는 **Application보다 먼저** 만든다. 존재하지 않는 프로젝트를 가리키는 Application은 거부되므로 부트스트랩 순서가 곧 요구사항이다.
- AppProject 자체도 GitOps로 관리하고, 그 Application은 `platform-mgmt` 프로젝트에 둔다.
- Keycloak 그룹이 Argo CD RBAC에 매핑되지 않으면 기본 권한은 없음으로 둔다(`policy.default: ""`). [제안]

### 3.5 GitOps 저장소 구조와 쓰기 권한

GitOps 저장소는 **플랫폼 저장소 하나와 테넌트 저장소 여럿**으로 나눈다. GitHub 권한 경계를 테넌트 경계와 맞추기 위해서다. 근거는 [ADR 0012](adr/0012-tenant-gitops-repositories-and-pipeline-standard.md). [확정]

```text
telos-gitops/                         # 플랫폼 저장소 (플랫폼 운영자)
├── bootstrap/                        # app-of-apps 루트
├── projects/                         # 플랫폼 AppProject
├── tenants/<tenant>.yaml             # 테넌트 원본 (§3.15). 테넌트 AppProject·ApplicationSet 을 만든다
├── iam/                              # 정책과 바인딩 (§3.13.4)
├── charts/                           # 플랫폼 차트 (빌드 네임스페이스, Gateway 등)
└── clusters/<CLUSTER_ID>/<도구>/      # 플랫폼 도구 Application·values

telos-gitops-<tenant>/                # 테넌트 저장소 (테넌트 + CI 봇)
└── apps/<app>/
    ├── app.yaml                      # 표준 앱 차트 버전, autoDeploy, 소유자
    ├── values.yaml                   # 환경 공통 앱 설정 (사람)
    └── envs/<CLUSTER_ID>/
        ├── values.yaml               # 환경별 앱 설정 (사람)
        └── values-image.yaml         # 태그·digest 와 추적 정보 (게시·승격 단계만 고친다, §4.4.1)
```

- 표준 앱 차트(`telos-app`)는 `container-registry` 의 OCI 저장소(`telos-charts/telos-app`)에 버전으로 게시하고, 앱마다 `app.yaml` 에서 버전을 고정한다. 차트를 바꿔도 앱이 버전을 올리기 전까지 영향이 없다.
- 테넌트마다 AppProject `tenant-<tenant>` 를 둔다: `sourceRepos` 는 그 테넌트 저장소와 표준 차트 저장소만, `destinations` 는 등록된 대상 클러스터의 `app-<tenant>-*` 만, 클러스터 범위 리소스 금지, ResourceQuota·LimitRange·NetworkPolicy 는 플랫폼 소유(테넌트 금지).
- 앱 Application 은 플랫폼 ApplicationSet 이 만든다: 테넌트 저장소의 `apps/*` 디렉토리 × 등록된 대상 클러스터(`telos.io/cluster-id` 라벨) → `<tenant>-<app>-<CLUSTER_ID>`, 네임스페이스 `app-<tenant>-<app>`. **앱 추가는 테넌트 저장소에 디렉토리 하나를 넣는 PR** 이다(포털이 만든다).
- 테넌트 저장소는 테넌트 등록 시 프로비저너가 만든다(5단계 전에는 임시 절차). CI 봇 GitHub App 은 테넌트 저장소마다 설치해 토큰 범위를 그 저장소로 제한한다.
- 규모가 커지면: Argo CD 컨트롤러 샤딩과 repo-server 캐시를 조정한다. 테넌트 자율성이 더 필요하면 Argo CD "Applications in any namespace" 로 테넌트 네임스페이스에 Application 을 위임한다. [제안]

`values-image.yaml` 은 CI가 고치는 유일한 파일이다. 사람이 고치는 설정과 CI가 고치는 값을 분리해 충돌과 리뷰 부담을 줄인다.

배포 정의는 Helm 차트를 기본으로 한다 [확정, ADR 0004]. Argo CD가 `helm template` 으로 렌더링해 적용하므로 Helm 릴리스 기록은 남지 않고, 롤백은 `helm rollback` 이 아니라 Git revert다.

| 대상 | 차트 출처 | values 위치 | 규칙 |
|---|---|---|---|
| 플랫폼 도구 (Argo CD, Jenkins, 관측 등) | upstream 차트 저장소 | `clusters/<cluster>/<tool>/values.yaml` | Argo CD multi-source(차트 + `$values` 참조). 차트 버전은 정확한 값으로 고정하고 범위 표기를 쓰지 않는다 [제안] |
| 사용자 앱 | 표준 앱 차트 `telos-app` (OCI, 버전 고정) | 테넌트 저장소 `apps/<app>/values.yaml`, `envs/<CLUSTER_ID>/values*.yaml` | 포털은 앱을 만들 때 디렉토리와 values 만 생성한다. 차트는 플랫폼 운영자가 게시하고 앱이 버전을 올려 채택한다 [확정] |
| Argo CD 자신 | upstream 차트 | `clusters/mgmt/argocd/values.yaml` | 최초 1회는 부트스트랩 스크립트가 `helm install`, 이후 Argo CD가 자기 Application으로 관리한다 [제안] |


`values-image.yaml` 형식은 §4.4.1 이다. 표준 앱 차트는 `<repository>:<tag>@<digest>` 로 렌더링하고 digest 가 없으면 렌더링을 거부한다.

#### 3.5.1 표준 앱 차트 `telos-app` [확정]

사용자 앱은 모두 이 차트 하나로 배포한다. 차트는 `telos-gitops/charts/telos-app` 에서 개발해 OCI 로 게시하고, 상세 계약은 차트 README 와 [ADR 0014](adr/0014-standard-app-chart-contract.md) 다.

| 항목 | 규칙 |
|---|---|
| 워크로드 유형 | `workload.type`: `service`(Deployment, Service, 선택 HTTPRoute·HPA·PDB), `worker`(Service 없는 Deployment), `cronjob`(CronJob, 동시 실행 금지 기본). 일회성 Job·DB 마이그레이션 훅은 [미결정] |
| values 적용 순서 (뒤가 우선) | 차트 기본값 → `apps/<app>/values.yaml` → `envs/<CLUSTER_ID>/values.yaml` → `envs/<CLUSTER_ID>/values-image.yaml` → 플랫폼 주입 `global.*` |
| 플랫폼 주입 값 | ApplicationSet `helm.parameters` 로 `global.tenant`, `global.app`, `global.clusterId`, `global.appsDomain`, `global.otlpEndpoint` 를 넣는다. 테넌트가 덮어쓸 수 없다 |
| CI·승격이 바꾸는 값 | `values-image.yaml` 의 `image.*`, `trace.*` 만. 테넌트 저장소 검사가 봇 커밋 범위와, 사람 파일에 `image`·`trace` 키가 없음을 확인한다 |
| 검증 | `values.schema.json`(모르는 키 거부, 유형 enum, digest 형식)과 템플릿 `fail`(필수 주입 값, `latest` 금지, 예약 라벨 금지, 포트 조합). 테넌트 저장소 PR 에서 `helm template` 을 돌린다 |
| 보안 기본값 | restricted PSS 고정: 비루트, seccomp RuntimeDefault, capability 전부 제거, 권한 상승 금지, 루트 파일시스템 읽기 전용 + `/tmp` emptyDir, SA 토큰 미마운트. values 로 끌 수 없다 (읽기 전용 루트만 예외) |
| 상태 확인·종료 | startup·liveness `/healthz`, readiness `/readyz`, preStop sleep 10초, grace 45초 |
| 배치 | topology spread(노드·존, ScheduleAnyway), PDB maxUnavailable 1(레플리카 2 이상), HPA 는 본 컨테이너 CPU 기준 |
| 설정·비밀값 | 설정은 values 인라인 → ConfigMap, 바뀌면 checksum 으로 롤아웃. 비밀값은 ExternalSecret 참조만(평문 키 없음). imagePullSecret 은 플랫폼이 넣은 고정 이름 `telos-registry-pull` |
| 관측 | `OTEL_*` 환경 변수(서비스 이름, 테넌트, 환경, 버전), stdout JSON 로그. 메트릭 스크레이프(PodMonitor)는 예외로 켠다(§6.5) |
| 넣지 않는 것 | Namespace, ResourceQuota, LimitRange, NetworkPolicy, RBAC, pull secret, SecretStore, Gateway, 인증서, PVC·StorageClass, 임의 사이드카·initContainer·원시 매니페스트 |
| 버전 | semver. values 호환이 깨지면 major. 앱은 `app.yaml` 에서 정확한 버전을 고정하고 PR 로 올린다 |

| 환경 | 쓰기 방식 | 봇 권한 | 상태 |
|---|---|---|---|
| Alpha | 봇이 테넌트 저장소 `main`에 직접 커밋 (`autoDeploy` 켠 앱만, §4.4) | 테넌트 저장소의 `apps/*/envs/alpha/values-image.yaml` 만 (GitHub App 은 테넌트 저장소에만 설치) | [확정] |
| Beta·Prod | 봇은 PR만 연다. 사람이 승인해 병합 | 봇 계정을 보호 브랜치 push 허용 목록에서 제외 | [확정] |

- 봇 자격 증명은 테넌트 GitOps 저장소에만 설치된 GitHub App의 설치 토큰(1시간 수명)이다. Jenkins Credential에는 App 개인키를 두지 않고, Jenkins Controller 가 보호 브랜치 빌드의 게시 단계에서만 OpenBao 에서 받아 토큰으로 바꾼다(§3.13.10). [제안]
- 대안은 §8의 Argo CD Image Updater.

### 3.6 신뢰 경계와 자격 증명 방향

```mermaid
flowchart LR
    subgraph mgmt ["Management Cluster"]
        J["Jenkins"]
        Ag["Agent Pod"]
        Argo["Argo CD"]
        Bao["OpenBao"]
    end
    subgraph alpha ["Alpha Cluster"]
        AAPI["Alpha API"]
        ESO["ESO"]
        Kyv["Kyverno"]
    end
    GH["GitHub"]
    Reg[("레지스트리")]

    J -->|"1. Pod 관리 (빌드 네임스페이스)"| Ag
    Ag -->|"2. push 토큰 (게시 단계만)"| Reg
    Ag -->|"3. GitHub App 토큰 (게시 단계만)"| GH
    Argo -->|"4. 범위 제한 SA 토큰 + CA"| AAPI
    ESO -->|"5. 클러스터별 JWT 역할로 조회"| Bao
    Kyv -->|"7. 서명 공개키로 검증"| Reg
```

| # | 주체 → 대상 | 자격 증명 | 차단해야 하는 것 |
|---|---|---|---|
| 1 | Jenkins → Management API | 테넌트 빌드 네임스페이스(`telos-build-<tenant>`) Role | 다른 네임스페이스 Pod 생성, Secret 조회 |
| 2·3 | Agent → 레지스트리·GitHub | Jenkins Controller 가 OpenBao 에서 받아 게시 단계에서만 주입하는 짧은 수명 토큰 (§3.13.10) | PR 빌드·테스트 단계에서의 접근 |
| 4 | Argo CD → Alpha API | §3.3.2 범위 제한 SA | cluster-admin, `insecure: true` |
| 5 | Alpha ESO → OpenBao | Alpha 전용 인증 역할 | 다른 클러스터 경로 읽기 |
| 6 | (없음) | JWT auth 를 골라 OpenBao → Alpha API 경로를 두지 않는다 | 이 경로를 여는 것 자체 |
| 7 | Alpha Kyverno → 레지스트리 | 서명 조회 (pull 자격) | 쓰기 권한 |

**OpenBao 인증 방식 [확정]: JWT auth** ([ADR 0016](adr/0016-machine-auth-and-publish-credential-path.md))

| 방식 | 동작 | 장점 | 비용 | 판정 |
|---|---|---|---|---|
| JWT auth | Alpha SA 토큰 서명을 OpenBao가 공개키로 직접 확인. 공개키는 `jwt_validation_pubkeys`로 등록 | 역방향 네트워크 경로가 없음 | Alpha SA 서명키를 바꾸면 OpenBao 설정도 갱신. 토큰 폐기는 만료까지 유효 | **채택** |
| Kubernetes auth | ESO가 낸 SA 토큰을 OpenBao가 Alpha API의 TokenReview로 확인 | 토큰 폐기가 즉시 반영됨 | Management → Alpha API 경로와 TokenReview 계정이 하나 더 필요 | 대안 (§8.1) |
| AppRole | role_id·secret_id 로 로그인 | Kubernetes 밖 클라이언트도 쓸 수 있음 | secret_id 를 따로 전달해야 함(secret zero). SA 라는 신원이 이미 있는 클러스터 워크로드에는 불필요 | 클러스터 워크로드에는 쓰지 않음. 클러스터 밖 Ansible 기반 설정에만 실행마다 발급하는 secret_id 로 쓴다 ([ADR 0020](adr/0020-ansible-openbao-approle.md)) |

JWT auth 운영 규칙 [제안]:

- 토큰 `audience` 를 OpenBao 전용 값으로 고정하고 역할의 `bound_audiences` 와 맞춘다. API 서버용 기본 audience 토큰은 받지 않는다.
- 토큰 폐기가 만료까지 유효하므로 ESO 가 요청하는 projected 토큰 수명을 짧게(10분 수준) 둔다.
- 클러스터를 다시 만들면 SA 서명키가 바뀐다. 로컬 프로필은 `make up` 의 OpenBao 기반 설정 단계에서 각 클러스터의 공개키(`/openid/v1/jwks`)를 다시 등록한다. (라이브 미검증)

### 3.7 빌드 노드 격리

빌드 노드에 라벨 `workload=ci-build`, 테인트 `dedicated=ci-build:NoSchedule`를 둔다. 플랫폼 Pod는 `workload=platform` 라벨을 선택한다. 아래는 Jenkins Agent Pod 템플릿이다. [제안]

```yaml
apiVersion: v1
kind: Pod
spec:
  nodeSelector:
    workload: ci-build
  tolerations:
    - key: dedicated
      operator: Equal
      value: ci-build
      effect: NoSchedule
  automountServiceAccountToken: false     # Agent 는 Kubernetes API 를 쓰지 않는다
  securityContext:
    runAsNonRoot: true
    seccompProfile:
      type: Unconfined                    # rootless BuildKit 요구. 호환성 실험 후 범위 축소
  containers:
    - name: jnlp
      resources:
        requests: { cpu: 200m, memory: 256Mi }
        limits: { memory: 512Mi }
    - name: build
      image: <gradle 또는 maven 이미지>@sha256:<digest>
      resources:
        requests: { cpu: "1", memory: 2Gi, ephemeral-storage: 5Gi }
        limits: { memory: 4Gi, ephemeral-storage: 10Gi }
    - name: buildkit
      image: moby/buildkit:<버전>-rootless@sha256:<digest>
      env:
        - { name: BUILDKITD_FLAGS, value: --oci-worker-no-process-sandbox }   # 실측 결과, 아래 표
      securityContext:
        runAsUser: 1000
        runAsGroup: 1000
      resources:
        requests: { cpu: "1", memory: 2Gi, ephemeral-storage: 10Gi }
        limits: { memory: 4Gi, ephemeral-storage: 20Gi }
```

- 호스트 Docker 소켓, `privileged: true`, hostPath는 Kyverno `ValidatingPolicy telos-build-pod-security` 로 빌드 네임스페이스(`telos.io/purpose=build`)에서 막는다: privileged, capability 추가, hostPath, 호스트 네임스페이스(network·PID·IPC), hostPort. PSS baseline 은 rootless BuildKit 의 seccomp·AppArmor Unconfined 를 막아 쓰지 못한다. 2026-11-17 정책 전에는 테넌트 빌드 네임스페이스에 특권 + hostPath `/` Pod 가 허용됐다(dry-run 확인). rootless BuildKit 요구 사항은 아래 실측으로 정했다.

| 구성 (로컬 프로필, k3s v1.35, BuildKit v0.35.0 rootless) | 결과 |
|---|---|
| seccomp·AppArmor Unconfined, UID 1000 (위 템플릿 그대로) | 실패. 빌드 단계 컨테이너의 `/proc` 마운트 거부 |
| 위 + `BUILDKITD_FLAGS=--oci-worker-no-process-sandbox` | **성공** (arm64 OCI 이미지, 약 10초) |
| 사용자 네임스페이스(`hostUsers: false`) + `procMount: Unmasked` | 실패. Pod 사용자 네임스페이스 안에 rootlesskit 하위 UID 범위가 없음 |

- **채택 [확정]**: rootless 와 비특권은 유지하고 `--oci-worker-no-process-sandbox` 를 쓴다. 설계와의 차이: 빌드 단계(`RUN`)가 buildkitd 와 PID 네임스페이스를 공유해 같은 Pod 안의 격리가 한 겹 줄어든다.
- 보완 통제: 빌드 하나가 일회용 Pod 하나를 쓴다(영향이 그 Pod 에서 끝남). 전용 노드·테인트, 빌드 네임스페이스 기본 차단 NetworkPolicy, SA 토큰 미마운트, 비루트, 특권·hostPath 금지는 그대로다.
- 후속 실험: 사용자 네임스페이스 안에서 root 로 buildkitd 를 실행하는 구성(프로세스 샌드박스 유지 가능 여부). 대상 환경 커널·런타임에서 다시 시험한다.
- 빌드 노드가 가득 차면 후속 빌드는 대기한다. 동시 빌드 한도는 Kubernetes Plugin의 container cap으로 정하고, 1차 구축은 1로 둔다.
- 대안 빌드 도구는 §8에 둔다.

#### 3.7.1 빌드 툴체인 카탈로그 [확정]

사용자 애플리케이션 빌드는 아래 생태계를 필수로 지원한다. 생태계마다 표준 Agent 템플릿을 하나씩 두고, 모두 BuildKit 컨테이너(§3.7)를 함께 가진다. 사용자 Jenkinsfile 은 템플릿 이름과 Shared Library 단계만 쓴다(§3.16.2).

| 생태계 | Agent 템플릿 | 빌드 컨테이너 | 의존성 미러 설정 (`telos-build-sources`) |
|---|---|---|---|
| java/kotlin + Gradle | `telos-gradle-jdk<N>` | Gradle wrapper + Temurin JDK | `init.gradle` (저장소 미러) |
| java/kotlin + Maven | `telos-maven-jdk<N>` | Maven + Temurin JDK | `settings.xml` (mirror) |
| Go | `telos-go<버전>` | 공식 Go 이미지 | `GOPROXY`, `GONOSUMDB`·`GOPRIVATE` |
| npm | `telos-node<LTS>` | 공식 Node 이미지 | `.npmrc` (registry) |
| pnpm | `telos-node<LTS>` | 같은 Node 이미지, `corepack` 으로 `package.json` 의 `packageManager` 버전 사용 | `.npmrc` (registry) |

- 버전 정책 [제안]: JDK 는 현재 LTS 두 개(21, 25), Go 는 최신 안정판 두 개, Node 는 Active LTS. 이미지는 digest 로 고정하고 분기마다 갱신한다.
- `package-repository` 역할(§3.16)을 켜면 미러 설정이 그 저장소를 가리키고, 끄면 공개 저장소를 가리킨다. 파이프라인은 바뀌지 않는다.
- 빌드 캐시(Gradle·Maven·Go 모듈·npm 저장소)는 §6.3 규칙을 따른다.
- 표준 템플릿이 반드시 가질 것 (3단계 실측, lessons-log):
  - 상속하는 기본 템플릿과 yaml 을 합친다(`yamlMergeStrategy merge()`). 기본값 override 는 빌드 노드 toleration 을 버려 Agent 가 스케줄되지 않는다.
  - BuildKit 컨테이너는 사설 CA 를 두 곳에 준다. buildkitd 는 `buildkitd.toml` 의 `ca`, 레지스트리 토큰을 받는 `buildctl` 클라이언트는 `SSL_CERT_DIR`.
  - 첫 빌드의 이미지 내려받기를 견디도록 Agent 연결 대기 시간을 넉넉히 둔다(로컬 600초). 빌드 이미지는 레지스트리 캐시(§6.3)로 미리 받아 둔다.
  - 캐시 마운트와 신뢰 수준별 읽기·쓰기 선택, 레지스트리 캐시 인자(§6.3, ADR 0015).
  - build 컨테이너는 비 root 로 돈다(UID·GID 1000, `runAsNonRoot`, `allowPrivilegeEscalation: false`). 작업 공간을 체크아웃하는 jnlp(UID 1000)와 소유자가 같아야 git 이 거부하지 않는다(team-gopher/gopher-api #1, 2026-11-28). Pod 수준 `fsGroup` 은 기본 템플릿과 합칠 때 버려지므로 컨테이너 수준에 둔다. 이미지에 UID 1000 사용자가 없어 `HOME` 이 `/` 인 이미지(golang)는 `HOME` 을 작업 공간 볼륨(`/home/jenkins/agent`)으로 준다. 2026-11-28 로컬 docker 로 툴체인 5종 test·pack 을 UID 1000 으로 확인(maven 은 최소 프로젝트). 2026-11-28 nhncloud W4 재설치 첫 빌드에서 gradle(`sample-app`·`prove-app`·`portal-api`)·go(`gopher-api`, 솔버)·npm(`portal-web`)을 비 root 로 실측했다. maven·pnpm 은 (라이브 미검증)

#### 3.7.2 Jenkins 플러그인 기준 [확정]

플러그인은 Jenkins LTS 에 맞는 버전으로 고정한다. 버전은 해당 LTS 의 업데이트 센터(`update-center.actual.json?version=<LTS>`)에서 고르고, Jenkins 코어를 올릴 때 함께 올린다.

| 분류 | 플러그인 | 이유 |
|---|---|---|
| 실행 기반 | kubernetes, workflow-aggregator, workflow-multibranch, git, github-branch-source, configuration-as-code, job-dsl, credentials-binding, ssh-credentials | Agent Pod, 파이프라인, 소스 연결, 선언형 설정 |
| 운영자 가시성 | pipeline-graph-view, timestamper, ansicolor, junit, coverage, warnings-ng | 단계별 진행 그래프, 로그 시각·색, 테스트·커버리지·정적 분석 결과 |
| 운영·관측 | prometheus, opentelemetry, build-discarder | 대기열·빌드 지표(§6.5), 빌드 트레이스, 빌드 기록 보존 기본값 |
| 보안 | matrix-auth, oic-auth | 권한 모델, Keycloak OIDC(5단계) |
| 파이프라인 도구 | pipeline-utility-steps | 파일·JSON·YAML 처리 |

사용자 가시성의 주 경로는 포털이고(§3.11), Jenkins 화면은 운영자·DevOps 진단용이다.

### 3.8 이미지 공급망: digest, 서명, 검증

| 단계 | 규칙 | 상태 |
|---|---|---|
| 기반 이미지 | 빌드 이미지·기반 이미지 모두 `tag@sha256:digest`로 고정 | [제안] |
| 게시 | push 결과로 받은 **index digest**(멀티 아키텍처 매니페스트 목록의 digest)를 기록한다. 플랫폼별 digest를 기록하면 다른 아키텍처 노드에서 pull이 깨진다 | [확정] |
| 서명 | 보호 브랜치 빌드의 Image 단계에서 push 직후 digest 에 서명한다. **키 기반**, 개인키는 OpenBao Transit `transit/keys/cosign-<tenant>`(ecdsa-p256, 내보내기 불가). Jenkins Controller 가 Transit `sign` 을 대행하고(§3.13.10 E7), `cosign-attach.sh` 가 cosign 저장 형식(태그 `sha256-<hex>.sig`, simplesigning 레이어 + 서명 주석)으로 붙인다. 게시 컨테이너에 cosign 바이너리와 OpenBao 자격 증명이 없다. 서명 대상 저장소는 신뢰 레지스트리의 그 테넌트 프로젝트로 제한한다 | [확정] (2026-11-17 실측: 공식 cosign v2.4.1 검증 통과) |
| SBOM | 보호 브랜치 빌드의 Image 단계에서 서명 직후 **CycloneDX JSON** SBOM 을 만들어 cosign attestation(`--type cyclonedx`, in-toto Statement v0.1, predicateType `https://cyclonedx.org/bom`, DSSE)으로 digest 에 붙인다. 생성은 Agent Pod 의 **Syft v1.57.1-debug** 사이드카(limit 512Mi)가 레지스트리의 push 결과를 `--platform linux/amd64` 로 읽어 만든다. 파일 목록은 빼고 패키지만 남긴다(`SYFT_FILE_METADATA_SELECTION=none`, 샘플 앱 2.2MB → 0.4MB, 배포 검증기 컨텍스트 한도 2MiB). DSSE 서명은 이미지 서명과 같은 Transit 키를 Controller 가 대행하고 `cosign-attach.sh --attestation` 이 태그 `sha256-<hex>.att` 로 붙인다. 취약점 스캐너(Trivy, 별도 구축)와 독립이다 | [확정] (2026-11-17 실측: Syft 약 11초, 공식 cosign `verify-attestation --type cyclonedx` 통과) |
| 배포 시 검증 | 대상 클러스터 테넌트 앱 네임스페이스에서 세 겹으로 강제한다. ① 이미지 출처: Kubernetes ValidatingAdmissionPolicy `telos-tenant-image-source` 가 그 테넌트 레지스트리 프로젝트의 digest 참조(`@sha256:`)만 허용(컨테이너·initContainer, Pod 와 워크로드 컨트롤러). ② 서명: Kyverno `ImageValidatingPolicy` `telos-verify-<tenant>` 가 그 테넌트 공개키로 검증(`verifyDigest`, `required`, Rekor 없음). 서명 검사는 `matchImageReferences` 에 맞는 이미지만 보므로 ①이 다른 레지스트리 우회를 막는다. ③ SBOM: Kyverno `ClusterPolicy` `telos-sbom-<tenant>` 가 그 테넌트 공개키로 서명된 CycloneDX attestation 을 요구(컨테이너·initContainer, `bomFormat == CycloneDX`). ③만 레거시 `ClusterPolicy` 인 이유는 `ImageValidatingPolicy` 가 Rekor 없는 키 기반 attestation 을 항상 실패로 판정하는 상위 결함(kyverno#17109, v1.20.0 미수정) 때문이다. 수정판이 나오면 `ImageValidatingPolicy` 로 옮긴다. 셋 다 Audit 로 확인한 뒤 Deny | [확정] (Kyverno 3.9.2, 2026-11-17 실측: 서명 digest 허용, 서명 없음·다른 키 서명 거부. SBOM 있는 digest 허용, SBOM 없음·다른 키 SBOM·initContainer 의 SBOM 없는 이미지 거부) |

```yaml
# Alpha: 서명되지 않았거나 digest 가 아닌 이미지는 거부 (Kyverno 버전별 필드 확인 필요)
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: verify-app-images
spec:
  validationFailureAction: Enforce
  webhookTimeoutSeconds: 15
  rules:
    - name: verify-signature
      match:
        any:
          - resources:
              kinds: [Pod]
              namespaces: ["app-*"]
      verifyImages:
        - imageReferences:
            - "harbor.telos.internal/*"
          mutateDigest: false
          verifyDigest: true          # digest 없는 참조 거부
          required: true
          attestors:
            - entries:
                - keys:
                    publicKeys: |-
                      -----BEGIN PUBLIC KEY-----
                      <cosign 공개키>
                      -----END PUBLIC KEY-----
```

### 3.9 환경 프로필과 사양

Telos는 같은 배포 정의(GitOps 저장소)를 여러 환경에 배포한다. 환경마다 달라지는 값은 **환경 프로필**로 분리하고, 프로필 정의는 `telos-platform/profiles/<프로필>/` 에 둔다. [제안]

| 프로필 | 용도 | 정의 위치 | 상태 |
|---|---|---|---|
| `local` | 24 GB Mac + k3d. 1~4단계 검증, 5단계 일부 (§3.10) | `profiles/local/`, [로컬 환경 프로필](profiles/local-k3d.md) | 사용 중 |
| `reference-vm` | 아래 7 VM 참조 구성. 노드 장애·백업 복구 등 로컬에서 못 하는 6단계 검증 | 미작성 | [제안] |
| `nhncloud` | 첫 대상 환경. NHN Cloud(KR1) NKS `mgmt-kr1`·`alpha-kr1`, 도메인 `telos-srep.cloud` ([ADR 0024](adr/0024-nhncloud-target-profile.md)) | `profiles/nhncloud/`, `terraform/envs/nhncloud/` | [확정] 구축 중 |
| `target` (그 밖) | 다른 대상 환경 (사내 VM 또는 다른 클라우드) | 미작성 | [미결정] |

| 프로필마다 달라지는 값 | local | nhncloud (ADR 0024, 라이브 미검증) | 정할 곳 |
|---|---|---|---|
| 클러스터 배포판·노드 구성 | k3d (k3s), mgmt 3노드, alpha 1노드 | NKS(Terraform). `mgmt-kr1`: platform 3대(m2.c4m8) + ci-build 1대(m2.c8m16), `alpha-kr1`: 1대(m2.c2m4). 노드 사용자 스크립트 `systemctl restart rpcbind` | 프로필 |
| 외부 노출 (LoadBalancer, Ingress/Gateway) | 고정 IP 엣지 프록시(SNI 라우팅) → k3s ServiceLB → Gateway API + Envoy Gateway | NHN LB(CCM, TCP 443, 프록시 프로토콜) + Terraform 소유 FIP → Envoy Gateway | §6.1.1 |
| StorageClass | k3s `local-path` | cinder-csi (블록) | 프로필 |
| 레지스트리 배치 | 클러스터 안 Harbor (ADR 0011) | 클러스터 안 Harbor, 블록 PVC | §3.12.3 |
| DNS·TLS 발급자 | `*.telos.internal`, 프로필 자체 CA | `telos-srep.cloud`(DNS Plus, `dns.toml` + `dnsplus-sync.py`), ACME + DNS Plus DNS-01 솔버 (ADR 0025) | 프로필 |
| 자격 증명 보관 | `$HOME/.telos/local/` (5단계 전), 이후 OpenBao | `$HOME/.telos/nhncloud/` (UAK, Instance appkey, DNS Plus appkey), 이후 OpenBao | §3.13.7 |
| 클러스터 인벤토리 (`CLUSTER_ID`) | `profiles/local/inventory.yaml` | `profiles/nhncloud/inventory.yaml` | 프로필 (§3.3.1) |

- 차트의 공통 값은 GitOps 저장소의 values 기본값에, 환경별 값은 `clusters/<CLUSTER_ID>/` 의 values에 둔다. 차트와 정책은 프로필 사이에서 바꾸지 않는다. [제안]
- 클러스터를 만들고 등록하는 부트스트랩은 프로필별 스크립트가 맡고, 등록 이후는 프로필과 무관하게 GitOps로 같다.

#### 3.9.1 배포판 선택 기준


| 환경 | 선택할 때 | 따로 검증할 것 |
|---|---|---|
| 로컬 PC의 kind | 32 GB급 Mac에서 저장소 연결, Agent 수명, 노드 배치, 원격 동기화를 빠르게 반복 | 노드가 호스트 자원을 공유한다. Apple Silicon에서는 Agent·배포 이미지 아키텍처와 index digest를 확인 |
| Linux VM + k3s | 설치 부담을 줄이고 CI/CD 경로부터 검증 | 기본 Ingress·스토리지 구성, 노드 이동 시 볼륨 복구 |
| Linux VM + kubeadm | CNI, 노드 가입, 인증서, 업그레이드, 장애 대응까지 직접 검증 | 제어 평면 백업과 복구를 운영자가 관리 |
| AWS EKS | IAM, Pod Identity, ECR, ALB, 빌드 노드 자동 확장이 목표일 때 | 계정·네트워크·비용을 따로 산정 |

#### 3.9.2 참조 VM 구성 (`reference-vm`)

시작값 [제안]. 두 제어 평면 모두 단일 노드이고 Alpha 워커도 1대라, 이 구성의 복구 실험은 서비스 중단을 동반할 수 있다.

| VM | 수량 | vCPU | RAM | 디스크 |
|---|---:|---:|---:|---:|
| Management 제어 평면 | 1 | 2 | 3 GB | 30 GB |
| Management 플랫폼 워커 | 3 | 2 | 4 GB | 40 GB |
| Management 빌드 워커 | 1 | 4 | 8 GB | 80 GB |
| Alpha 제어 평면 | 1 | 2 | 2 GB | 25 GB |
| Alpha 워커 | 1 | 2 | 4 GB | 40 GB |
| **합계** | **7** | **16** | **29 GB** | **295 GB** |

- 단일 물리 호스트 권장 시작점은 **RAM 48~64 GB, SSD 500 GB 이상**과 별도 백업 공간이다.
- 플랫폼 워커 RAM 합계 12 GB는 Jenkins, Argo CD, Keycloak, PostgreSQL, OpenBao, 관측 스택이 모두 올라가면 빠듯하다. 단계별로 올리고, **3단계와 6단계 완료 시점에 노드별 메모리 사용량을 다시 재서** 워커를 6 GB로 올릴지 정한다. Harbor는 3단계부터 쓰므로 플랫폼 워커 메모리 산정에 포함한다.

#### 3.9.3 프로비저닝·부트스트랩 도구 계층

환경이 늘어도 같은 절차로 클러스터를 만들고 등록하도록 도구의 책임을 나눈다. 결정 근거는 [ADR 0006](adr/0006-terraform-ansible-gitops-layers.md).

| 계층 | 도구 | 책임 | 하지 않는 것 | 상태 |
|---|---|---|---|---|
| 인프라 자원 | **Terraform** | 관리형 Kubernetes(NHN Cloud NKS, AWS EKS 등)의 네트워크, 클러스터, 노드 그룹, LB·DNS·Object Storage 같은 클라우드 자원 | 클러스터 안 애플리케이션 설치 (`helm_release`, `kubernetes_manifest` 쓰지 않음) | [확정] |
| 호스트 구성과 부트스트랩 | **Ansible** | VM에 k3s·kubeadm 설치(`reference-vm`), 그리고 **모든 프로필 공통 부트스트랩**: CLUSTER_ID 기록, 초기 비밀값 Secret, Argo CD 최초 설치와 루트 Application, 대상 클러스터 등록 | Argo CD가 관리하는 리소스의 지속 변경 | [확정] |
| 클러스터 안 상태 | **Argo CD (GitOps)** | 부트스트랩 이후 모든 플랫폼 도구와 앱 (ADR 0004) | 클러스터 생성 | [확정] |
| 진입점 | **Makefile** | `make <대상> PROFILE=<프로필>` 하나로 위 도구를 순서대로 호출하는 얇은 래퍼 | 로직 (판단은 Ansible·Terraform·스크립트에 둔다) | [제안] |

```mermaid
flowchart LR
    Make["make up PROFILE=..."]
    subgraph provision ["1. 클러스터 만들기 (프로필마다 다름)"]
        K3d["local: k3d (셸)"]
        VM["reference-vm: Ansible (k3s)"]
        TF["target 관리형: Terraform (NKS, EKS)"]
    end
    Out["클러스터 접속 정보<br/>API 주소, CA, kubeconfig"]
    Boot["2. 공통 부트스트랩 (Ansible)<br/>CLUSTER_ID, 초기 비밀값, Argo CD, 클러스터 등록"]
    GitOps["3. 이후 전부 Argo CD"]
    Make --> K3d
    Make --> VM
    Make --> TF
    K3d --> Out
    VM --> Out
    TF -->|"terraform output (JSON)"| Out
    Out --> Boot
    Boot --> GitOps
```

- 프로필마다 다른 것은 1단계(클러스터 만들기)뿐이다. 2단계 공통 부트스트랩을 Ansible 하나로 써서, 로컬에서 검증한 부트스트랩이 대상 환경에서도 같은 코드로 돈다. [제안]
- Terraform과 Ansible의 경계는 `terraform output -json` 이다. Ansible은 이 출력을 변수로 읽고, Terraform 상태를 직접 읽거나 고치지 않는다. [제안]
- Terraform 상태(state)에는 클러스터 CA, 엔드포인트, 때로 자격 증명이 들어간다. 원격 백엔드는 암호화·잠금·접근 제한을 갖춘 곳(S3 호환 Object Storage + 잠금)에 두고 저장소에 커밋하지 않는다. 비밀값을 data source로 읽으면 state에 남으므로 Terraform에서 OpenBao 비밀값을 읽지 않는다. [제안]
- 로컬 프로필의 k3d 생성은 지금의 셸 스크립트를 유지한다. k3d는 로컬 전용이라 Ansible로 감싸도 얻는 것이 적다. 공통 부트스트랩은 2단계 작업을 시작할 때 Ansible로 새로 쓴다. [제안]
- 검증 스크립트(`verify-stage*.sh`)는 셸로 두고 Ansible과 Make가 호출한다. 검증 로직이 도구 안에 묻히지 않게 한다. [제안]

**부트스트랩 단계와 도구 배포 순서** [확정, 2026-11-25, [ADR 0026](adr/0026-phased-bootstrap-order.md)]. 부트스트랩은 Argo CD 루트 Application 하나를 적용하고 순서를 sync-wave 와 재시도에 맡기지 않는다. Ansible 이 `ansible/bootstrap-phases.yml` 의 단계 목록을 순서대로 실행한다. 단계마다 그 단계의 Application 만 적용하고, Synced/Healthy 와 준비 조건을 확인한 뒤 다음 단계로 간다. 끝에 루트 Application 을 적용해 상시 GitOps 로 넘긴다.

| 단계 | 내용 | 준비 조건 |
|---|---|---|
| P0 바탕 | 가드, CLUSTER_ID, 노드 역할·StorageClass, 초기 비밀값, Argo CD, AppProject | Argo CD Ready |
| P1 CRD·연산자 | Gateway API CRD, cert-manager, ESO, CloudNativePG, Kyverno, Envoy Gateway | 모두 Healthy |
| P2 인증서·진입점 | 인증서 발급자(프로필별), Gateway | 인증서 Ready, LB 주소 일치 |
| P3 비밀값 저장소 | OpenBao + 초기화·unseal·KV·ESO 인증, 비밀값 이관 | ClusterSecretStore Valid |
| P4 데이터 | 플랫폼 PostgreSQL | CNPG Cluster healthy |
| P5 신원 | Keycloak + realm·client·운영자, OpenBao OIDC | Keycloak Ready |
| P6 도구 | Argo CD 자기 관리, Harbor, 빌드 네임스페이스, Jenkins + 기반 설정 | 모두 Healthy |
| P7 테넌시·포털 | 프로젝트, 테넌트 GitOps, 포털, 대상 클러스터 등록, 프로비저너 신원 | 루트 Application Synced |

```mermaid
flowchart LR
    P0["P0 바탕 (Ansible, Argo CD)"] --> P1["P1 CRD·연산자"]
    P1 --> P2["P2 인증서·진입점"]
    P2 --> P3["P3 OpenBao + 초기화"]
    P3 --> P4["P4 PostgreSQL"]
    P4 --> P5["P5 Keycloak + 설정"]
    P5 --> P6["P6 Harbor·Jenkins·Argo CD + 설정"]
    P6 --> P7["P7 테넌시·포털·대상 등록"]
    P7 --> Root["루트 Application (상시 GitOps)"]
```

- 모든 Application 은 정확히 한 단계에 있어야 한다. 부트스트랩이 시작할 때 검사한다.
- 단계는 멱등이다. 멈추면 같은 명령으로 다시 실행한다.

**클러스터 접근 가드의 일반화** [확정, 2단계 시작 전 공통 부트스트랩(Ansible)을 쓸 때 적용]. 지금 가드는 `k3d-` 컨텍스트 접두사로 로컬 클러스터를 판별한다. NKS 프로필이 생기면 이 Mac의 사내 NKS 컨텍스트와 이름이 섞일 수 있으므로 접두사만으로는 부족하다. 다음으로 바꾼다.

| 규칙 | 내용 |
|---|---|
| 프로필별 kubeconfig 파일 | `$HOME/.telos/<프로필>/kubeconfig`. 기본 `~/.kube/config` 는 읽지도 쓰지도 않는다 |
| 컨텍스트 이름 | 부트스트랩이 `telos-<프로필>-<CLUSTER_ID>` 로 바꿔 쓴다. 제공자가 붙인 이름을 쓰지 않는다 |
| 허용 목록 | 가드는 "kubeconfig 경로가 프로필 경로인가"와 "컨텍스트가 그 프로필 인벤토리에 있는가"를 함께 확인한다 |

이 규칙을 채택하면 로컬 컨텍스트도 `k3d-mgmt` 에서 `telos-local-mgmt` 로 바뀌므로, 작업 규칙(CLAUDE.md §2)과 스크립트를 같이 고친다.

### 3.10 로컬 환경 프로필 (24 GB Mac)

7 VM 구성이 들어가지 않는 24 GB Mac에서는 k3d로 토폴로지를 줄여 1~4단계를 검증한다. 노드 대응, 메모리 예산, 검증 가능 범위는 [로컬 환경 프로필](profiles/local-k3d.md), 선택 근거는 [ADR 0001](adr/0001-local-lab-on-k3d.md)에 둔다. [제안]

| 설계 구성 | 로컬 축소안 |
|---|---|
| Management 제어 평면 + 플랫폼 워커 3대 | `k3d-mgmt-server-0` + `k3d-mgmt-agent-0` (`workload=platform`) |
| CI 빌드 워커 | `k3d-mgmt-agent-1` (`workload=ci-build`, 테인트) |
| Alpha 제어 평면 + 워커 | `k3d-alpha-server-0` 한 대 |
| 클러스터 인벤토리 (§3.3.1) | `profiles/local/inventory.yaml`, 클러스터 안 `kube-system/telos-cluster-identity` |
| 주소 대역 분리 (§6.1) | mgmt Pod `10.42/16`·Service `10.43/16`, alpha Pod `10.52/16`·Service `10.53/16` |

1단계 완료 기준(§7.1)은 `make verify-stage1` 로 확인한다. 시험 목록은 로컬 환경 프로필 문서에 둔다.

### 3.11 Telos 포털

#### 3.11.1 원칙

- 개발자는 **포털 하나만** 쓴다. 저장소 연결부터 배포 확인, 롤백 요청까지 OSS 도구 화면을 오가지 않는다. [확정]
- OSS 도구 웹 UI는 **운영자용이 기본**이다. 사설 경로에 두고, 운영자는 장애 진단과 break-glass 때 쓴다. 개발자에게는 포털 기능을 대신하지 않는 심화 진단용으로 팀 단위 조회만 선택적으로 연다(`developer-viewer`, §3.13.8). 포털은 도구 UI 링크를 주 경로로 쓰지 않는다. [확정]
- 포털은 **배포 경로 밖**에 둔다. 포털이 멈춰도 커밋 → 빌드 → GitOps → 동기화는 계속 동작한다. 포털은 요청을 만들고 결과를 모아 보여 줄 뿐이고, 클러스터에 직접 쓰지 않는다. [확정]
- 포털이 하는 모든 쓰기는 기존 경로를 거친다. 빌드는 Jenkins Job 실행, 배포·롤백은 GitOps 저장소의 커밋이나 PR이다. 테넌트 등록은 플랫폼 카탈로그(`telos-gitops`) PR 이고 병합은 사람이 한다([ADR 0032](adr/0032-portal-platform-catalog-pull-requests.md)). 그래서 감사 이력이 Git과 Jenkins에 그대로 남는다. [확정]

#### 3.11.2 기능 범위

| 기능 | 사용자가 보는 것 | 포털이 실제로 하는 일 | 단계 |
|---|---|---|---|
| 저장소 연결 | 저장소와 대상 환경 선택 | 팀 GitOps 저장소에 앱 디렉토리 생성 PR, 병합 뒤 프로비저너 앱 대조(소스 저장소 GitHub App 설치 확인, deploy key, Jenkins Job, 앱 네임스페이스) | 5 |
| 빌드 | 실행, 진행 상황, 로그 | Jenkins API로 Job 실행과 로그 조회 | 5 |
| **배포 추적** | 커밋 하나의 여정: CI 성공 → GitOps 반영 → 배포 정상 | 아래 배포 기록을 모아 표시 | **5 (MVP 핵심)** |
| 롤백 | "이전 정상 버전으로" 버튼 | GitOps 저장소에 revert 커밋(Alpha) 또는 PR(Beta·Prod) | 5 |
| 배포 전략·점진 배포 | 설정 탭 전략 선택(롤링·블루그린·카나리), 배포 탭 점진 배포 패널(전환, 다음 단계, 끝까지 진행, 중단) | 전략은 `values-strategy.yaml` 커밋(Alpha) 또는 PR(Beta·Prod), 진행·중단은 Argo CD Rollout 액션 (§4.5, ADR 0035) | 계획 `portal-progressive-delivery` (2026-11-30 Alpha 실측) |
| 이미지 | digest, 서명 여부, 취약점 요약 | Harbor API 조회 | 5 |
| 런타임 상태 | Pod 상태, 이벤트, 최근 로그 | 대상 클러스터 읽기 전용 조회 (해당 팀 앱 네임스페이스 `app-<tenant>-*` 만). 로그는 `runtime:ReadLogs` 를 따로 요구한다 | 5 (MVP 포함, 2026-11-23 결정) |
| 팀 등록 (운영자) | 등록 폼, 단계별 등록 상태와 다음 할 일 | `telos-gitops` 에 `tenants/<id>.yaml`·`iam/bindings/<id>.yaml` PR, 상태는 PR·클러스터·GitHub·대조 보고서에서 그때 판정 | 6 (계획 `portal-tenant-registration`) |

- 런타임 상태는 MVP 에 넣는다(2026-11-23 결정, 이전 안은 6단계). 포털은 클러스터에 쓰지 않는다는 원칙(§3.11.1)과 충돌하지 않는다. 포털 계정은 대상 클러스터 팀 앱 네임스페이스의 `pods`, `pods/log`, `events`, `deployments`, `replicasets` 읽기(`get`·`list`·`watch`)와 점진 배포용 `resourcequotas`(`get`·`list`)·`argoproj.io/rollouts` 읽기(§4.5, 2026-11-30)만 받는다(§3.11.4, §3.13.6). `pods/exec`, `pods/portforward`, Secret 읽기는 주지 않는다. [확정]
- 로그는 앱이 남긴 개인정보·토큰이 섞일 수 있어 조회와 분리한다. 로그 화면은 `runtime:ReadLogs` 가 있어야 열리고, 요청마다 감사 기록을 남긴다. 한 번에 가져오는 양은 최근 줄 수와 바이트 상한으로 자르고(예: 500줄, 256 KiB), 포털 DB 에 로그를 저장하지 않는다. [제안]
- 6단계 관측(Prometheus·Loki·Tempo 조회, `observe:*`)과는 다르다. MVP 런타임 상태는 Kubernetes API 의 현재 상태와 컨테이너 최근 로그만 보여 준다. [제안]

#### 3.11.3 구조

```mermaid
flowchart LR
    User["개발자 브라우저"] -->|"OIDC 로그인"| UI["포털 UI"]
    UI --> API["포털 API (BFF)<br/>인가 결정"]
    API --> KC["Keycloak"]
    API --> DB[("포털 DB<br/>배포 기록·감사 로그")]
    API -->|"Job 실행·조회"| Jen["Jenkins API"]
    API -->|"commit / PR"| GH["GitHub App"]
    API -->|"읽기"| Argo["Argo CD API"]
    API -->|"읽기"| Har["Harbor API"]
    API -->|"읽기 전용"| K8s["대상 클러스터 API"]
    API -->|"팀 범위 고정 질의 (읽기)"| Obs[("Prometheus, Loki, Tempo")]
    Jen -.->|"빌드 이벤트 webhook"| API
    Argo -.->|"sync 이벤트 (notifications)"| API
    AM["Alertmanager"] -.->|"알림 webhook"| API
```

**배포 기록(Delivery Record)** 은 포털의 핵심 데이터다. 커밋 하나가 한 환경에 닿기까지를 한 행으로 추적한다. 키는 (팀, 앱, 환경, 소스 커밋 SHA, 빌드 번호)다. 같은 커밋을 승격하면 환경마다 행이 따로 생기고(5-5 P4), 같은 커밋을 다시 빌드하면 이미지가 달라 빌드마다 행이 따로 생긴다(2026-12-06 결정, 계획 `portal-progressive-delivery-fixes` FX-D1, 라이브 미검증). 키가 커밋이던 때(Flyway V6 이전)는 재빌드가 같은 행의 빌드·이미지를 덮어써서 진행 중·중단된 롤아웃이 "배포됨" 으로 보였다. 빌드를 보지 못하고 연 기록(GitOps 반영·동기화로 처음 본 커밋)은 빌드 번호가 비어 있고 커밋마다 하나다. 같은 커밋의 빌드 이벤트가 오면 그 행을 채운다.

| 필드 | 출처 |
|---|---|
| 팀, 앱, 환경 | Argo CD Application 라벨 `telos.io/tenant`·`app`·`cluster-id` (프로비저너가 붙인다) |
| 소스 커밋 SHA, 빌드 번호·결과·시각 | Jenkins 빌드. 소스 커밋은 공유 라이브러리가 아닌 Git 체크아웃(`BuildData`)이다 (2026-11-24 실측: 빌드마다 체크아웃이 두 개) |
| 이미지 index digest, 서명 여부 | 빌드 보관 파일 `image.json` |
| GitOps 리비전 | 빌드 보관 파일 `deploy.json` 의 `gitopsCommit` (CI 봇 커밋) |
| 동기화 리비전, Synced·Healthy, 시각 | Argo CD Application 상태. 동기화 리비전은 값 저장소 main 의 최신 커밋이라 앱과 관계없는 커밋일 수 있다. 어느 소스 커밋이 배포됐는지는 그 리비전의 `values-image.yaml` `trace.sourceSha` 로 정한다 (2026-11-24 실측) |
| 상태 | `BUILDING` → `CI_SUCCEEDED` → `GITOPS_APPLIED` → `DEPLOYED`. 실패는 그 단계에 머문다(`CI_FAILED`, `SYNC_FAILED`, `DEGRADED`). `SUPERSEDED` 는 GitOps 에 반영됐지만 동기화된 리비전이 그 커밋을 포함하는데도 다른 소스 커밋이 배포된 기록이다(뒤 커밋이 먼저 배포, GitOps 되돌리기) |

상태는 앞으로만 간다. 뒤 단계로만 가고, 같은 단계에서는 실패에서 다른 결과로만 간다. 이벤트가 유실되거나 순서가 바뀔 수 있으므로, 포털은 이벤트만 믿지 않고 주기적으로(기본 60초) Argo CD·Jenkins·GitOps 저장소를 조회해 기록을 맞춘다. 이벤트는 빠른 갱신용이고, 조회 결과가 정답이다. 조회는 도구마다 따로인 포털 조회 계정을 쓴다(§3.11.4). [확정] (5-5 P4, 2026-11-24 로컬 프로필 실측: 기록 없이 조회만으로 현재 배포 커밋 `DEPLOYED`, 되돌려진 커밋 `SUPERSEDED`, 두 번째 조회 변경 0)

- 도구 이벤트(Jenkins 빌드, Argo CD notifications)는 `POST /hooks/delivery/{ci-engine|gitops-cd}` 로 받는다. 출처마다 따로인 토큰(`Authorization: Bearer`, OpenBao `kv/platform/portal/webhook/<출처>`)으로 인증하고, 세션·CSRF 가 없다. 이벤트 본문의 상태는 쓰지 않는다. 상태가 앞으로만 가므로 꾸민 이벤트를 반영하면 잘못된 상태가 영구히 남기 때문이다. 이벤트는 "이 앱을 지금 다시 조회하라"는 신호이고, 대상은 Job 경로(`<tenant>/<app>/<branch>`)와 Application 이름에서 다시 계산해 Argo CD 에서 확인한다. 토큰이 새도 조회 호출만 는다. [확정] (5-5 P4, 발신 쪽 연결은 포털 클러스터 주소가 생기는 P7)
- 관측(GitOps 반영·동기화)을 빌드에 맞추는 방식: 빌드 이벤트는 (커밋, 빌드 번호) 행에 쓴다. 동기화된 리비전은 그 리비전 `values-image.yaml` 의 `trace.buildId`(Jenkins `BUILD_TAG`) 끝 번호로 행을 고르고, 못 읽으면 그 커밋의 가장 새 빌드 행에 붙인다. 이미지 digest 로는 맞추지 않는다(재빌드가 재현 가능하면 같을 수 있다). 동기화 판정은 값 파일이 가리키는 행 하나에만 하므로, 같은 커밋 재빌드가 점진 배포 정지·미리보기(`Suspended`·`Progressing`)인 동안 새 행은 `GITOPS_APPLIED` 에 머물고 "지금 배포된 버전"은 운영 중인 앞 빌드 행으로 남는다. 중단(`Degraded`)은 새 행만 `DEGRADED` 다. 같은 커밋의 앞 빌드 행은 `SUPERSEDED` 로 끝낸다. V6 이전에 합쳐진 과거 기록은 어느 빌드가 언제 배포됐는지 복원할 근거가 없어 고치지 않는다. 그 행(마지막 빌드 번호만 남음)을 보호하려고 같은 커밋에 더 새 빌드 행이 있으면 옛 빌드의 빌드·GitOps 관찰은 새 행을 열지 않고, 동기화 관찰만 그 최신 행에 반영한다. [확정] (2026-12-06 사용자 결정) (라이브 미검증: 단위·통합 시험만 통과, 화면 시나리오 재실행은 계획 P5)
- 롤백(`deploy:Rollback`)은 대상 배포가 처음 GitOps 에 반영된 리비전의 `values-image.yaml` 을 그대로 되살린다(digest 와 `trace.sourceSha` 가 함께 맞는다). 테넌트의 자동 배포 환경(아래, 사용자 앱은 Alpha, platform 은 Management)은 기본 브랜치에 바로 커밋하고, 그 밖의 환경은 PR 이다. 커밋 메시지·PR 본문에 요청 추적 ID 와 사용자가 남는다. 대상은 기본으로 바로 이전 `DEPLOYED` 이고 지정할 수 있다. 지정은 커밋과 빌드 번호(`targetBuildNumber`, 선택)다. 같은 커밋 재빌드는 커밋만으로 모호하므로, 빌드 번호 없이 커밋만 주면 그 커밋의 후보 중 가장 최근 빌드이고, 점진 배포 중단 응답은 운영 중인 앞 빌드 번호(`rollbackTargetBuildNumber`)를 함께 돌려 화면이 그대로 넘긴다 (라이브 미검증). 단, 지금 배포보다 나중에 관찰된 진행 중(`GITOPS_APPLIED`)·`DEGRADED` 기록이 있으면(Git 은 새 커밋, 클러스터는 지금 배포에 머묾: 새 배포 실패, 점진 배포 정지·중단) 지금 배포가 기본 대상이다(2026-11-30, §4.5). 이전 규칙은 이때 지금 정상 버전을 건너뛰고 그 앞 버전으로 되돌렸다. 없으면 409 다. 지금 배포 중인 커밋은 동기화 관찰이 가장 최근인 `DEPLOYED` 기록이다(롤백으로 되돌아온 기록은 동기화 정보만 새로 한다). 단, 이전 빌드로 되돌린 롤백 커밋이 점진 배포 단계에서 정지·중단되면 되돌린 대상 기록은 이미 `DEPLOYED` 라 상태는 그대로이고, 동기화 정보에 그 건강 상태(`Progressing`·`Suspended`·`Degraded`)만 남긴다(재동기화 대기). 지금 배포 중인 기록 자체에 이미지와 무관한 커밋(설정·전략 변경)이 들어가 점진 배포가 정지·진행 중인 것은 대기가 아니다(대기로 두면 지금 배포가 그 앞 빌드로 밀려 롤백이 이전 빌드로 내린다). 재동기화 대기 기록은 지금 배포가 아니고, 지금 배포보다 나중에 관찰됐으면 Git 앞섬으로 본다. 앞섬 기록은 롤백 후보가 아니다(Git 이 이미 가리킨다). 그래서 되돌리기로 시작한 카나리를 중단하면 제안 대상은 카나리 직전 운영 빌드다(2026-12-06 lessons-log, 라이브 미검증) [확정] (5-5 P5e. Alpha 즉시 커밋은 2026-11-30 nhncloud 포털에서 실측: 점진 배포 중단 뒤 "Git 도 되돌리기". Beta·Prod PR 은 라이브 미검증)
- 저장소 연결(`repo:Connect`, `team-admin`)은 팀 GitOps 저장소에 `apps/<app>/`(`app.yaml`, `values.yaml`, 환경별 `values.yaml`) 를 커밋 하나로 만든 브랜치 `telos/connect/<app>` 와 PR 을 연다. 팀 GitOps 저장소와 고를 수 있는 환경은 Argo CD 테넌트 프로젝트 `tenant-<id>` 의 `sourceRepos`(GitHub 주소 하나)와 `destinations` 에서 읽는다(포털은 플랫폼 카탈로그를 읽지 않는다). 첫 환경이 CI 자동 배포 대상이다. 앱 이름은 RFC 1123, 40자 이하, `app-<tenant>-<app>` 63자 이하다. 앱이 이미 있거나 연결 PR 이 열려 있으면 409 다. 병합 뒤에는 팀 관리자가 `POST /api/teams/{team}/apps/{app}/reconcile` 로 프로비저너 앱 대조를 적용한다(실패는 실패 단계 코드). 연결 상태(`PULL_REQUEST_OPEN`·`PULL_REQUEST_CLOSED`·`WAITING_RECONCILE`·`READY`)는 저장하지 않고 PR·앱 정의·Argo CD 앱·CI Job 을 그때 읽는다. 저장소 생성과 프로비저너 App 설치는 사람이 한다(ADR 0022) [확정] (5-5 P5f. 연결 PR 생성은 2026-11-28 nhncloud 실측: `team-gopher/gopher-api`, 팀 GitOps 저장소 PR → 사람 병합 → 로컬 앱 대조 → 연결 `READY`. 포털 안 앱 대조 적용은 2026-11-28 nhncloud 실측: team-admin `prove-admin` 이 `team-prove/prove-connect` 연결 PR 병합 뒤 연결 마무리 버튼 → 클러스터 안 프로비저너가 Lease 를 잡고 적용(changed=true, requestedBy 기록) → 약 16초 뒤 `READY`, 같은 요청 재전송은 변경 0, developer 는 403 `ACCESS_DENIED`)
- 운영 영역(`platform:*`, 운영자 전용)은 테넌트 목록과 대조 실행이다. 테넌트 목록(`GET /api/platform/tenants`, `platform:Read`)은 Argo CD 테넌트 프로젝트 `tenant-<id>` 에서 팀 GitOps 저장소·환경을, 테넌트 앱에서 앱 수를 읽는다. 포털 조회 계정만 써서 프로비저너 없이도 돈다(GitOps 저장소가 없는 테넌트 `platform` 은 프로젝트가 없어 목록에 없다). 대조 실행(`POST /api/platform/tenants/{tenant}/reconcile`, `.../apps/{app}/reconcile`, `/api/platform/reconcile`, `platform:Reconcile`)은 관리 API 와 같은 유스케이스를 인가 뒤 부른다(D2). 기본은 드라이런이고 `dryRun=false` 일 때만 적용하며, 응답은 관리 API 와 같은 대조 보고서다(실패가 있으면 422). 적용은 한 번에 하나다(겹치면 409 `RECONCILE_IN_PROGRESS`, 팀 관리자 앱 대조도 같다). 잠금은 Management Lease `app-platform-portal-provisioner/telos-provisioner-apply` 이고 로컬 실행(`make provision`)과 클러스터 안 실행이 같은 Lease 를 잡는다(보유자 `local:<로그인 이름>`·`pod:<Pod 이름>` 을 409 에 보인다, ADR 0033). 리소스는 `trn:telos:mgmt:*:platform/tenants` 다. 프로비저너는 머신 신원이 있는 실행에서만 켜진다. 로컬은 `make portal-dev PROVISIONER=true` 이고, 이때 인증 없는 관리 API(`/internal/provisioner`)는 열지 않는다(`make provision` 전용). Management 배포에서는 같은 이미지의 별도 워크로드 `portal-provisioner`(프로비저너 전용 프로필, replicas 1, `Recreate`)가 클러스터 안 신원으로 대조하고, BFF 는 인가 뒤 내부 API 로 부른다(호출자는 portal-api SA projected 토큰을 TokenReview 로 확인). BFF 설정 `telos.portal.provisioner.remote-url` 이 없으면 지금처럼 503 `PROVISIONER_DISABLED`, 원격·신원 실패는 503 `PROVISIONER_UNAVAILABLE` 이다. 새 환경의 첫 대조는 로컬 실행이다(공개키 전에는 포털 이미지가 거부된다, ADR 0027) [확정] (2026-11-28 결정, [ADR 0033](adr/0033-in-cluster-provisioner-identity.md). 2026-11-28 nhncloud 실측: 클러스터 안 프로비저너로 포털 점검·적용, 포털과 로컬 실행의 양방향 409 와 보유자 표시, portal-api Pod 에 프로비저너 자격 증명 없음, 테넌트 목록. `make portal-dev PROVISIONER=true` 실행은 라이브 미검증)
- 팀 등록(`POST /api/platform/tenants`, `platform:RegisterTenant`, 운영자 전용)은 입력(ID, 표시 이름, 빌드 쿼터 프리셋, 배포 대상 클러스터, 첫 team-admin, GitOps 저장소 사용 여부)을 테넌트 파일 스키마(`telos-gitops/schemas/tenant.schema.json`)로 검사하고, `telos-gitops` 에 브랜치 `portal/register-tenant-<id>` 와 PR 을 연다(`tenants/<id>.yaml`, `iam/bindings/<id>.yaml` 을 커밋 하나로). 파일이 이미 있으면 409 `TENANT_EXISTS`, 등록 PR 이 열려 있으면 409 `REGISTRATION_IN_PROGRESS` 다. 작성 신원은 포털 GitHub App(`telos-gitops` 에도 설치)이고 병합은 보호 브랜치 승인자다(ADR 0032). 등록 상태(`GET /api/platform/tenants/{id}/registration`)는 저장하지 않고 그때 판정한다: ① 카탈로그 PR 병합 ② 빌드 영역(`telos-build-<id>`, `jenkins-casc-<id>`) ③ 배포 프로젝트(AppProject `tenant-<id>`) ④ GitOps 저장소(사용할 때만: 저장소와 포털 App 설치를 포털이 확인한다. 프로비저너 App 설치와 main 보호(프로필 `branchProtection.required` 일 때만)는 ⑤ 가 확인한다. 테넌트 GitOps 저장소 main 은 CI 게시·Alpha 롤백이 바로 커밋하므로 등록 안내는 보호를 걸라고 하지 않는다. 만드는 것은 사람) ⑤ 대조(프로비저너 드라이런. 변경이 있으면 포털 적용 버튼과 예비 경로인 로컬 실행 `make provision TARGET=tenants/<id> DRY_RUN=false` 를 함께 안내하고, 프로비저너가 없으면 로컬 실행만 안내) ⑥ 첫 team-admin 의 그룹 소속(운영자가 Keycloak 에서 추가, 포털은 안내만). 앞 단계가 끝나지 않으면 뒤 단계 원본은 읽지 않는다. 테넌트 목록은 카탈로그 main·열린 등록 PR·AppProject 를 합쳐 `등록 중`·`준비 중`·`운영` 으로 보인다(platform 포함). 테넌트 ID 는 42자 이하이고, 예약어 `platform`·`telos-` 접두사를 받지 않으며(409 `TENANT_ID_RESERVED`), 다른 테넌트 ID + `-` 로 시작하거나 다른 테넌트 ID 가 이 ID + `-` 로 시작하면 거부한다(ADR 0008 접두 규칙, 409 `TENANT_ID_CONFLICT`). 검사 규칙의 원본은 `telos-gitops/schemas/`(스키마와 `check-tenants.py`)이고 PR 에서 CI 가 다시 검사한다. [확정] (2026-11-28 nhncloud 실측, 테넌트 `team-gopher`: 포털 App 이 작성한 등록 PR(커밋 1·파일 2, 스키마 CI 통과, 병합 전 main 그대로), 병합 뒤 상태 ①~④ 완료, ⑤ 확인 불가와 로컬 명령 안내(로컬 적용 6단계 생성), ⑥ 운영자가 Keycloak 그룹에 추가한 뒤 첫 team-admin 의 구성원 화면 접근, 목록의 platform 포함 `운영` 행, 거부 409 `TENANT_ID_CONFLICT`·`TENANT_EXISTS`·`TENANT_ID_RESERVED` 와 400 필드 오류(거부 동안 열린 PR 0). 포털 안 대조 적용(TR-b)은 2026-11-28 nhncloud 실측, 테넌트 `team-relay`: ⑤ 할 일 있음 → 포털 적용 버튼 → 모든 단계 완료. PR 닫힘·생성 실패 때 브랜치 정리와 운영자 아닌 사용자 403 은 시험만 있고 라이브 미검증)
- 자동 배포 환경은 테넌트마다 다르다: 테넌트 카탈로그 `deploy.targetClusters` 에서 이 프로필이 아는 첫 항목(platform 은 Management, 그 밖은 Alpha). 포털에는 Application 라벨 `telos.io/deploy-env`(telos-tenant 차트)로 전달된다. 주기 조회, 웹훅 대상 재계산, 롤백 분기(즉시 커밋 또는 PR)가 같은 판정을 쓴다. `targetClusters` 가 없으면 프로필 기본값이다. [확정] (계획 `portal-observe-mgmt-delivery` A1, 2026-11-27 nhncloud: portal-web mgmt-kr1 롤백 즉시 커밋·되돌리기 실측)
- 배포 시각 `deployed_at` 은 기록이 처음 `DEPLOYED` 가 된 동기화 관찰 시각이고 재동기화로 바뀌지 않는다. 배포 전후 관측 비교(§6.5 포털 조회)의 기준이다. 기록이 빌드 단위가 된 뒤 한 커밋에 행이 여럿일 수 있으므로 관측 비교 기준은 그 커밋의 가장 이른 `deployed_at` 이다(재빌드를 비교하면 비교 시점이 앞 빌드의 배포 시각이다, 관측 API 에 빌드 번호를 받는 일은 백로그 §6.9 후속, 라이브 미검증). V4 이전 기록은 마지막 동기화 관찰 시각으로 채워 늦을 수 있다. [확정] (2026-11-27 nhncloud 실측)
- 이벤트 발신: Argo CD notifications 는 테넌트 Application(라벨 `telos.io/tenant`)만 구독해 배포 완료(동기화 성공 + Healthy)·동기화 실패·Degraded 를 동기화 작업마다 한 번(`operationState.finishedAt`) 클러스터 안 Service 주소로 보낸다. Jenkins 는 trusted 공유 라이브러리(`PortalEvents`)가 Controller 에서 Checkout 뒤와 빌드 끝에 Job 경로만 보내고(빌드 Pod 네임스페이스는 포털이 받지 않는다), 실패해도 빌드 결과를 바꾸지 않는다. 이벤트는 지연을 줄일 뿐이고 정답은 주기 조회다. [확정] (2026-11-27 nhncloud 실측, `make verify-observe` 11)
- 알림 수신: Alertmanager 가 `POST /hooks/observe/alertmanager`(출처 토큰 `alerting`)로 보낸다. 배포 이벤트와 달리 알림은 본문이 원본이라 저장한다. 본문 256 KiB 상한, `fingerprint`+`startsAt` 멱등 upsert, 라벨 허용 목록(`alertname`, `severity`, `cluster`, `namespace`, `job`, `pod`)과 `summary` 만, 마지막으로 받은 뒤 30일 보관. 수신 때 팀·앱을 나누지 않고 조회 때 `namespace` = `app-<team>-<app>` 로 고른다(앱 알림). `app-*` 가 아니면 플랫폼 알림(운영 화면). [확정] (2026-11-27 nhncloud 실측, `make verify-observe` 10)
- 보관은 처음 본 시각 기준 1년이다. 앱·환경마다 최근 `DEPLOYED` 10개는 롤백 대상이라 기간과 관계없이 남긴다. Harbor 보존 규칙(§3.7)의 N 은 이보다 작지 않아야 한다. 하루 한 번 지운다 [확정] (2026-11-24 사용자 결정)

#### 3.11.4 권한 모델

포털이 OSS 도구를 대신 호출하므로, 포털 계정이 **모든 도구의 관리자 권한을 모은 단일 공격 지점**이 되기 쉽다. 이를 막는 규칙:

| 규칙 | 내용 |
|---|---|
| 인가는 포털이 결정 | 포털 API가 매 요청마다 §3.13.4 정책을 평가한다(제품·액션·리소스). 일치하는 Allow가 없으면 거부한다. 메뉴 노출도 같은 정책에서 계산한다(§3.13.5) |
| 도구별 계정 분리 | Jenkins(Job 실행·조회), GitHub App(GitOps 앱 경로 쓰기), Argo CD(읽기 전용 프로젝트 역할), Harbor(읽기 전용 robot), 대상 클러스터(팀 네임스페이스 읽기)를 각각 다른 계정으로 쓴다 |
| 클러스터 쓰기 권한 없음 | 포털 계정은 어떤 대상 클러스터에도 쓰기 권한이 없다. 배포는 Git으로만 일어난다. 읽기도 팀 앱 네임스페이스의 런타임 상태 조회 대상(§3.13.6 의 pods, `pods/log`, events, deployments, replicasets, 점진 배포용 resourcequotas·rollouts)으로 좁힌다(§3.11.2). 쓰기의 유일한 예외는 Argo CD 를 거치는 Rollout 액션이다(§4.5, 포털 액션 계정은 클러스터 자격 증명이 아니다). 다른 팀 네임스페이스 요청은 포털 평가기가 먼저 거부하고, 클러스터 RBAC 도 한 번 더 막는다 |
| 비밀값 | 도구 계정 자격 증명은 OpenBao에서 받는다(동적·단기 우선). 포털 DB에는 저장하지 않는다 |
| 사용자 자격 증명 | 사용자는 Keycloak 토큰 하나만 가진다. 도구 계정·토큰을 사용자에게 발급하거나 보여 주지 않는다 |
| 감사 | 사용자 요청과 포털이 실행한 하위 호출을 같은 요청 ID로 기록한다 |

사용자 토큰을 하위 도구에 그대로 넘기는 방식(Argo CD, Harbor, Jenkins 모두 OIDC 연동 가능)은 도구마다 권한 설정을 따로 맞춰야 하므로 1차에서는 쓰지 않는다. [제안]

#### 3.11.5 저장소와 배포

- 새 저장소 `telos-portal` 에서 개발한다. [제안]
- 포털 자체도 Telos 파이프라인으로 빌드해 Management에 배포한다. 플랫폼이 자기 앱을 같은 경로로 배포해 보는 첫 사례가 된다. 포털이 배포 경로 밖에 있으므로 순환 의존은 생기지 않는다.
- 배포 형태 [확정] (2026-11-23 결정, ADR 0018): BE 와 FE 를 **별도 이미지**로 만들고 따로 배포한다.

| 이미지 | 내용 | 실행 |
|---|---|---|
| `portal-api` | Spring Boot 실행 jar (BE, 포털 API·BFF) | 비루트, readiness·liveness probe, 자체 Service |
| `portal-web` | `frontend/` 빌드 결과 정적 파일(HTML·JS·CSS) | nginx 계열 비루트 이미지로 정적 파일만 서빙, 자체 Service. 이미지 안에 비밀값·환경별 설정을 넣지 않는다 |

- 별도 이미지로 두는 이유: FE 변경이 BE 재기동을 부르지 않고, 두 이미지의 취약점 표면(JRE 대 nginx)과 자원 요구가 다르며, 저장소 CI 를 경로별로 나눈 것(ADR 0018)과 맞는다. 두 이미지 모두 같은 서명·검증 경로(§3.8)를 탄다.
- 배포 단위 [확정] (2026-11-23): 두 이미지는 **배포 단위도 따로** 둔다. 앱 디렉토리·values·digest·Argo CD Application 이 이미지마다 하나씩이고, 빌드·게시·롤백도 따로 일어난다.
- 그 결과 API 호환 규칙 [제안]: `portal-api` 는 지금 배포된 `portal-web` 이 쓰는 API 를 깨지 않는다. 필드·엔드포인트 추가는 자유이고, 제거·의미 변경은 `portal-web` 이 새 계약으로 옮겨 배포된 뒤에 한다. 롤백도 같은 규칙이라 한쪽만 되돌려도 동작해야 한다. OpenAPI 계약 차이를 CI 에서 검사한다.
- 브라우저가 API 에 닿는 길 [확정] (2026-11-23): **B. BFF 경유 세션**. 아래 표는 검토한 선택지다.

| 선택지 | 내용 | 고를 기준 |
|---|---|---|
| A. 같은 호스트 경로 분기 | Gateway HTTPRoute 가 `/api/*` 는 `portal-api`, 나머지는 `portal-web` 으로 보낸다. 토큰은 브라우저가 들고 API 를 직접 부른다 | 구성이 가장 단순하고 CORS 가 없다. 브라우저에 access token 을 두는 것을 받아들일 때 |
| **B. BFF 경유 세션 (채택)** | `portal-api` 가 OIDC 로그인(Authorization Code + PKCE, confidential client)을 맡고 브라우저에는 HttpOnly·Secure·SameSite 세션 쿠키만 준다. 경로 분기는 A 와 같다 | 브라우저에 토큰을 두지 않는다. 세션 저장소와 CSRF 방어가 필요하다 |
| C. 서로 다른 호스트 | `portal.<domain>` 과 `api.portal.<domain>` | 외부 자동화(팀 서비스 계정)가 API 호스트를 따로 써야 할 때. CORS 와 쿠키 범위 설정이 늘어난다 |

- BFF 세션 규칙 [제안]: Keycloak 토큰(access·refresh)은 `portal-api` 세션에만 두고 브라우저에 내려보내지 않는다. 세션 저장소는 포털 PostgreSQL 이다(`portal-api` 를 여러 개 띄워도 세션이 이어진다). 상태를 바꾸는 요청은 CSRF 토큰을 요구한다. 세션 만료는 Keycloak refresh 토큰 수명을 넘지 않고, 로그아웃은 세션 삭제와 Keycloak 로그아웃을 함께 한다.
- 이미지·빌드 [확정] (5-5 P7, 2026-11-24): `portal-api` 는 Temurin 25 JRE(비루트 10001), `portal-web` 은 nginx-unprivileged 1.30(비루트 101, SPA 경로는 index.html, CSP·nosniff·frame-ancestors none, 해시 정적 파일 1년 캐시). 둘 다 표준 앱 차트 제약(루트 파일시스템 읽기 전용, `/tmp` 만 쓰기)에서 돌고 프로브는 `/healthz`·`/readyz` 다(`portal-api` readiness 는 DB 포함). 한 저장소 두 앱은 앱마다 Jenkinsfile(app.yaml `source.jenkinsfile`, 프로비저너가 Job scriptPath 로 건다)과 표준 파이프라인 인자 `dir`·`context`·`services` 로 빌드한다(D3). 빌드 Pod 에 Docker 가 없어 포털 통합 시험은 PostgreSQL 사이드카(`services: ['postgres']`)를 쓴다 (파이프라인 실행은 라이브 미검증)
- Management 배포 경로 [확정] (5-5 P7, D4, 2026-11-24 실측): 포털은 테넌트 `platform` 의 앱 `portal-api`·`portal-web` 으로 사용자 앱과 같은 경로(빌드·서명 → GitOps 저장소 `telos-gitops-platform` 커밋 → Argo CD)를 탄다. 테넌트 파일 `deploy.targetClusters` 로 배포 대상을 `mgmt` 로 두고(플랫폼 테넌트만, 프로비저너 검사), Argo CD 는 in-cluster 를 이름 `mgmt` 로 등록한다. Management 에는 프로비저너가 테넌트 오브젝트·앱 네임스페이스를 만들지 않는다(플랫폼 도구의 `openbao-platform`·`eso-platform` 과 이름이 겹치고, 프로비저너의 Management 권한을 넓히지 않는다). 대신 telos-gitops `clusters/mgmt/portal` 이 앱 네임스페이스(purpose `portal`, restricted PSS, 쿼터, NetworkPolicy, pull robot), 인가 정책 ConfigMap(`iam/` 심볼릭 링크 차트), 서명 검증 `telos-verify-portal`(공개키는 프로비저너가 맞춘다, ADR 0027)을 두고, 비밀값은 포털 전용 스토어 `openbao-portal`(OpenBao 역할 `eso-portal`: `kv/platform/portal/*` 와 플랫폼 pull robot)로 받는다. 대상 클러스터 런타임 조회는 Ansible 이 alpha 포털 조회 SA 토큰으로 만든 kubeconfig(KV `platform/portal/runtime/<id>`, 30일, configure 재실행 회전)다. portal-api 는 프로필 CA 를 기동 때 /tmp 신뢰 저장소에 더한다(이미지에 RUN 이 없고 루트 읽기 전용). DB 는 `sslmode=require`(서버 인증서 검증은 후속) (실측: portal-web 빌드·서명·게시·배포, 서명된 digest 허용·없는 digest 거부. 서명 없는 실존 이미지 거부와 SBOM 검증은 P8)
- FE 로그인·로그아웃·개발 실행 [확정] (5-5 P6): 신원 조회가 401 이면 로그인 화면(버튼)을 보이고 자동으로 보내지 않는다(같은 SSO 토큰으로 되풀이되는 것을 막는다). 로그아웃은 `POST /logout` 에 `Accept: application/json` 을 보내면 BE 가 302 대신 `{redirectUrl}`(Keycloak end-session)을 주고 FE 가 브라우저를 옮긴다. 403 `CSRF_INVALID` 는 토큰을 새로 받아 한 번만 다시 보낸다. 로컬 개발(`make portal-dev WEB=true`)은 Vite 가 브라우저 포트(Keycloak redirect URI 그대로)를 맡고 `/api`·`/oauth2`·`/login`·`/logout` 을 다음 포트의 `portal-api` 로 넘긴다. Host 를 바꾸지 않아 Management Gateway 경로 분기와 같은 모양이다 (실제 로그인 왕복은 라이브 미검증)
- 구현 기술 [확정] ([ADR 0018](adr/0018-portal-stack-and-scm-ports.md)):

| 영역 | 선택 |
|---|---|
| FE | React + TypeScript. BE 와 같은 저장소 `telos-portal` 의 `frontend/` (모노레포, ADR 0018). 배포는 BE 와 다른 정적 파일 이미지 `portal-web` (2026-11-23 결정). Vite, React Router, TanStack Query, Radix(headless) + 자체 디자인 토큰, 시험은 Vitest·Playwright(역할별 화면, API 흉내). API 타입은 BE OpenAPI 문서 사본에서 생성한다 (5-5 P6, 2026-11-24) |
| BE | Kotlin + Spring Boot 4.1 (3.5 는 2026-06-30 OSS 지원 종료) |
| 구조 | 헥사고날(Port & Adapter). 도메인(배포 기록, 정책 평가, 테넌트)은 도구·벤더를 모른다. 도구마다 Port 를 두고 어댑터로 구현한다 (§3.16 역할 계약을 코드로 옮긴 것) |
| 빌드 | Gradle 멀티 모듈, 버전 카탈로그로 의존성 버전 중앙 관리, 공통 빌드 설정은 컨벤션 플러그인. 배포(실행) 모듈의 구성과 이름은 별도로 정한다 |
| 레이어 규칙 | 의존 방향 `adapter → application → domain`. domain 은 Spring·JPA 를 import 하지 않는다. application 은 adapter 를 참조하지 않는다. 패키지 순환 금지. ArchUnit 으로 빌드 단계에서 강제하고 위반 시 빌드 실패 |
| 의존성 주입 | UseCase 는 `@Service`, OutPort 구현은 `@Component` 로 등록하고 생성자에서 포트 인터페이스로 받는다. 구현 클래스를 직접 만들거나 구현 타입으로 주입하지 않는다(수동 조립 포함). 설정 클래스는 도구 클라이언트·설정 값만 만든다. ArchUnit 으로 강제 (2026-11-24) |
| 패키지·이름 규칙 | 포트는 `application/port/inbound/<기능>` 의 `*InPort`, `application/port/outbound/<기능>` 의 `*OutPort` 와 그 포트가 주고받는 모델(OutPort 는 InPort 를 의존하지 않는다). `service` 의 공개 클래스는 `*UseCase`, 대조 단계는 `service/step`, 단계가 함께 쓰는 보조는 `service/support`. `domain/{model, exception}`. 어댑터는 `adapter/<기능>/<기술>In`·`<기술>Out`(예: `restIn`, `jgitOut`, `githubOut`)이고 나가는 어댑터의 `<기능>` 은 outbound 포트의 `<기능>` 과 같다. 상세와 파일 배치는 `telos-portal/CLAUDE.md` (2026-11-23) |
| 도구 클라이언트 | 도구 API 클라이언트(Jenkins, Argo CD, Harbor, OpenBao, Keycloak, Git 벤더)는 공통 모듈로 두고 레이어 규칙 대상에서 뺀다. 도메인 모듈의 OutPort 어댑터가 이 클라이언트를 쓴다 |
| Git 작업 | `GitRepositoryOutPort` 를 JGit 으로 구현한다(clone, commit, push, revert). 벤더 중립 |
| SCM 벤더 API | `ScmVendorOutPort` 를 GitHub·GitLab·Gitea 어댑터로 구현한다(PR·MR 생성, 웹훅 서명 검증, 읽기 자격 증명 발급, 저장소 생성·연결 확인). JGit 은 Git 프로토콜만 다루므로 이 부분을 대신하지 못한다 |
| API 응답 | 오류는 RFC 9457 `application/problem+json` 하나(확장 필드 `code`·`traceId`, 응답 헤더 `X-Trace-Id`). 도메인 모듈마다 예외 처리기 하나가 sealed 도메인 예외를 오류 코드 → 상태 표로 바꾸고 컨트롤러는 예외를 처리하지 않는다. 성공 응답은 봉투 없이 리소스, 목록은 커서 `{items, nextCursor}`. 오류 코드 표와 상세는 `telos-portal/CLAUDE.md` §5-1 ([ADR 0023](adr/0023-portal-api-response-conventions.md), 2026-11-24) |
| 도구 API | 역할마다 OutPort: `CiEngineOutPort`(Jenkins), `GitOpsCdOutPort`(Argo CD), `ContainerRegistryOutPort`(Harbor), `SecretsOutPort`(OpenBao), `IdentityOutPort`(Keycloak). 도구 계정 선택도 Port 뒤에 둬 공유 계정 → 테넌트별 계정 교체가 가능하게 한다(ADR 0017 Q2, [ADR 0019](adr/0019-single-organization-tenancy.md)) |

### 3.12 Harbor

#### 3.12.1 프로젝트와 계정

| 항목 | 규칙 | 상태 |
|---|---|---|
| 프로젝트 | 테넌트 단위(`<tenant>`), 모두 private (§3.15.2) | [확정] |
| CI push 계정 | 테넌트 프로젝트 robot `ci-push`(Harbor 표기 `robot$<tenant>+ci-push`). 그 프로젝트 push·서명 쓰기만. 게시 단계 컨테이너에만 주입한다 (5단계 전 테넌트 빌드 네임스페이스 Secret, 이후 OpenBao). 레지스트리 push 자체도 보호 브랜치 빌드만 하고, 다른 빌드는 이미지를 만들기만 한다(§3.13.10 판정) | [확정] |
| 대상 pull 계정 | 테넌트 프로젝트 robot `pull`(`robot$<tenant>+pull`). pull만. 대상 클러스터의 그 테넌트 앱 네임스페이스(`app-<tenant>-*`)에 imagePullSecret 으로만 둔다. 노드 단위 인증은 쓰지 않는다(노드의 모든 네임스페이스가 모든 테넌트 이미지를 받게 되므로). 5단계 전 Ansible 임시 테넌트 역할, 이후 ESO | [확정] |
| 캐시 프로젝트 | 테넌트마다 BuildKit 레이어 캐시 전용 `<tenant>-cache` (private). robot `cache-rw`(보호 브랜치 빌드), `cache-ro`(PR 빌드). 앱 이미지 프로젝트와 분리해 GC 를 따로 건다 ([ADR 0015](adr/0015-build-cache-layers.md)) | [확정] |
| 포털 계정 | 읽기 전용 robot 계정 | [제안] |
| 사람 로그인 | Keycloak OIDC. 운영자만 | [제안] |

#### 3.12.2 정책

| 정책 | 내용 | 상태 |
|---|---|---|
| 적용 범위 | 아래 정책(태그 불변, 서명, 스캔, 보존)은 앱 이미지 프로젝트 `<tenant>` 에 건다. 캐시 프로젝트 `<tenant>-cache` 는 태그 불변·서명 강제·스캔 차단을 걸지 않고 저장 쿼터, 최근 사용 기준 보존, GC 만 둔다 | [확정] |
| 태그 불변 | 빌드 태그·배포 태그(`*-*-*`, §4.4.1)를 덮어쓰거나 지우지 못하게 한다. `make configure` 가 테넌트 프로젝트에 규칙을 만든다 | [확정] |
| 서명 | cosign 서명을 Harbor에 함께 저장한다. 서명 없는 이미지의 pull을 막는 프로젝트 설정을 켜서 Kyverno 검증과 이중으로 막는다 | [제안] |
| 취약점 스캔 | 스캐너는 Harbor Trivy 다(nhncloud 프로필, ADR 0029, 2026-11-25 실측: 샘플 앱 이미지 스캔 성공). 테넌트 프로젝트는 push 때 자동 스캔(프로비저너). 로컬 프로필은 끔. cosign 서명·attestation(`.sig`·`.att`)도 같은 저장소 artifact 라 자동 스캔 대상이 되어 스캔 실패로 표시된다(표시만, 차단과 무관). 기준: Alpha 는 차단 없이 표시만, Beta·Prod 는 Critical 차단 + 프로젝트별 CVE 허용 목록(만료일 필수, PR 로만 변경). Beta·Prod 수치 확정은 6-5 | [확정] (수치 제외) |
| 보존 | 최근 N개를 남기는 보존 규칙. 현재 배포 중인 digest와 직전 정상 digest가 지워지지 않는지 6단계에서 시험한다 | [제안] |

#### 3.12.3 배치

Harbor 는 역할 `container-registry` 의 구현체이고, 배치 방식(placement)은 프로필마다 고른다. 소비자(빌드, 대상 클러스터, 포털)는 레지스트리 주소·CA·자격 증명 경로만 알고 배치를 모른다(§3.16.2). 근거는 [ADR 0011](adr/0011-registry-placement-and-tenant-pull-secrets.md) (ADR 0003 대체).

| 배치 | 방식 | 쓰는 프로필 | 상태 |
|---|---|---|---|
| `in-cluster` | Management 플랫폼 노드에 Helm(Argo CD Application)으로 설치, `ops` Gateway 뒤에 노출 (`harbor.<도메인>`) | `local` (Harbor v2.16.0 부터 arm64 공식 이미지), 기본안 | [확정] |
| `external` | 클러스터 밖 별도 VM 에 HA 로 구성 (DB·Redis·저장소 외부화). 클러스터는 같은 주소로 접근 | 대상 환경 후보 | [제안] |

- 호스트 이름은 `harbor.<도메인>`(로컬 `harbor.telos.internal`), TLS 는 프로필별 CA 로 발급한다. 대상 클러스터 노드는 그 CA 를 신뢰만 하고 인증 정보는 갖지 않는다. HTTP 레지스트리는 쓰지 않는다. [확정]
- `in-cluster` 는 클러스터를 다시 만들면 이미지가 사라진다. 로컬은 다시 빌드로 복구하고, 대상 환경에서 `in-cluster` 를 쓰면 §6.2 백업 대상이다.
- Harbor 웹 UI는 운영자용이 기본이다. 개발자 조회는 `developer-viewer` 를 연 팀의 프로젝트 `limitedGuest` 만 연다(§3.13.8).

### 3.13 ID와 권한 (IAM)

#### 3.13.1 원칙

주요 클라우드의 IAM은 "공통 ID 계층에서 자격 증명을 한 번 발급하고, 그 자격 증명으로 모든 서비스 API에 접근하며, 권한은 정책으로 제품·액션·리소스 단위로 제어"한다. Telos는 같은 구조를 따른다. 결정 근거는 [ADR 0005](adr/0005-single-credential-central-policy-iam.md).

| 클라우드 IAM 개념 | Telos 대응 | 상태 |
|---|---|---|
| 공통 ID 계층 | 사람: Keycloak realm `telos`. 머신: 각 클러스터의 ServiceAccount, OpenBao가 그 신원을 확인해 자격 증명을 내준다 | [확정] |
| 자격 증명 한 번 발급 | 사용자는 Keycloak 토큰 하나만 받는다. Jenkins·Argo CD·Harbor·Grafana 계정, API 토큰, kubeconfig를 사용자에게 발급하지 않는다 | [확정] |
| 모든 서비스 API 접근 | 사용자가 부르는 API는 **Telos API(포털 API)** 하나다. 포털 API가 정책을 확인한 뒤 머신 자격 증명으로 도구 API를 대신 호출한다 | [확정] |
| 정책 (제품·액션·리소스) | `<product>:<Action>` 과 리소스 이름 `trn:telos:...` 으로 쓴 정책을 Git(`telos-gitops/iam/`)에 두고 포털 API가 평가한다. 기본 거부, 명시적 거부 우선 | [제안] |
| 사람과 머신 분리 | 사람은 Keycloak OIDC, 머신은 ServiceAccount + OpenBao. 사람 계정으로 자동화하지 않고, 머신 계정으로 로그인하지 않는다 | [확정] |
| 장기 키 최소화 | 사용자용 장기 API 키를 만들지 않는다. CLI는 OIDC device flow, 외부 자동화는 팀 소유 서비스 계정의 짧은 수명 토큰 | [제안] |

하나의 정책 원본에서 세 가지를 파생한다. 포털 API 인가(§3.13.4), 포털 메뉴·버튼 노출(§3.13.5), Kubernetes RBAC(§3.13.6). 권한을 세 곳에 따로 적지 않는다. [제안]

#### 3.13.2 주체 유형

| 주체 | 예 | 신원 원본 | 자격 증명 | 수명 [제안] | 접근 대상 |
|---|---|---|---|---|---|
| 개발자 | 팀 구성원 | Keycloak 사용자, 그룹 = 팀 | 포털: OIDC authorization code + PKCE. CLI: OIDC device flow | access 10분, 세션 8시간 | Telos API. 팀이 `developer-viewer` 를 연 도구는 팀 범위 조회 (§3.13.8) |
| 운영자 | 플랫폼 운영자 | Keycloak 사용자, 그룹 `telos-viewers`(`read`)·`telos-operators`(`operate`), MFA 필수 (대상 환경 프로필. 로컬 프로필은 끄고 비밀번호 로그인으로 권한 시험을 자동화한다, 2026-11-18 결정) | 같은 Keycloak OIDC로 OSS 도구 SSO, kubectl OIDC, OpenBao OIDC | access 10분, 세션 8시간 | 운영자 UI, Kubernetes 운영 역할, OpenBao 운영 정책 |
| 팀 자동화 | 팀의 외부 스크립트 | Keycloak 서비스 계정 client (팀 소유, 팀 정책만) | client credentials (`private_key_jwt` 우선) | access 5분 | Telos API만 |
| 플랫폼 머신 | portal-api, jenkins, argocd, eso, alloy | 클러스터별 ServiceAccount | projected SA 토큰 → OpenBao JWT auth → 동적·단기 자격 증명 | 분~시간 단위 | 지정된 도구 API, 지정된 Secret 경로만 |
| break-glass | 클러스터 관리자, OpenBao root | OpenBao에 봉인 | 꺼낼 때마다 감사 기록, 사용 후 회전 | 사용 시만 | 전체 |

#### 3.13.3 구조

```mermaid
flowchart LR
    subgraph people ["사람"]
        Dev["개발자"]
        Op["운영자"]
    end
    KC["Keycloak<br/>realm telos"]
    subgraph portal ["Telos 포털"]
        API["포털 API<br/>PEP + PDP"]
        Pol[("정책<br/>telos-gitops/iam")]
    end
    Bao["OpenBao<br/>머신 자격 증명"]
    subgraph tools ["OSS 도구 API"]
        Jen["Jenkins"]
        Argo["Argo CD"]
        Har["Harbor"]
        GH["GitHub App"]
        K8s["대상 클러스터 API"]
    end

    Dev -->|"1. OIDC 로그인"| KC
    KC -->|"2. 토큰 하나"| Dev
    Dev -->|"3. Telos API 호출"| API
    Pol -->|"정책 동기화"| API
    API -->|"4. SA 토큰으로 인증"| Bao
    Bao -->|"5. 도구별 단기 자격 증명"| API
    API -->|"6. 대신 호출"| Jen
    API --> Argo
    API --> Har
    API --> GH
    API -->|"읽기 전용"| K8s
    Op -->|"SSO (운영자 그룹만)"| tools
    Op -->|"OIDC"| Bao
```

```mermaid
sequenceDiagram
    participant U as 개발자
    participant P as 포털 API
    participant E as 정책 평가
    participant B as OpenBao
    participant G as GitHub (GitOps)

    U->>P: POST /apps/order-api/rollback (Keycloak 토큰)
    P->>P: 토큰 검증 (issuer, audience telos-api, 만료)
    P->>E: principal=team-order 그룹, action=deploy:Rollback, resource=trn:telos:alpha:team-order:app/order-api
    E-->>P: Allow (일치 정책 team-order-developer)
    P->>B: portal-api SA 토큰으로 로그인
    B-->>P: GitHub App 설치 토큰 (1시간)
    P->>G: revert 커밋 (커밋 메시지에 요청 ID와 사용자)
    P-->>U: 202 Accepted (요청 ID)
    Note over P: 감사 기록: 사용자, 액션, 리소스, 판정, 일치 정책, 하위 호출
```

#### 3.13.4 정책 모델

리소스 이름(TRN)은 `trn:telos:<논리 환경>:<team>:<type>/<name>` 이다. [확정] ([ADR 0031](adr/0031-trn-logical-environment.md), 2026-11-27)

- 논리 환경은 고정 어휘 `mgmt`, `alpha`, `beta`, `prod` 다. 원본은 인벤토리 클러스터 항목의 `stage` 다(§3.3.1). 한 논리 환경에 클러스터가 여럿일 수 있다.
- `CLUSTER_ID` 는 물리 식별(배포 기록, 포털 API 경로 `environments/{environment}`, 관측 `cluster` 라벨, 컨텍스트, 배포 태그)에만 쓴다. 포털은 TRN 을 만들 때만 설정 대응표 `telos.portal.environments`(`CLUSTER_ID` → 논리 환경)로 바꾸고, 대응표에 없는 클러스터는 `ENVIRONMENT_NOT_FOUND` 다. TRN 조합은 포털 BE 한 곳이고 FE 는 API 가 준 값을 쓴다.
- 정책의 환경 부분은 논리 환경 어휘와 `*` 만 쓴다. 어휘 밖 값이 있는 정책 문서는 적재하지 않는다. 대응표와 인벤토리 `stage` 는 `make lint` 가 대조한다.
- 이 절과 §3.13.5 의 `<env>` 는 논리 환경이다.

| 제품 | 액션 | 포털 API가 실제로 하는 일 |
|---|---|---|
| `repo` | `Connect`, `Read` | GitHub App 설치 확인, Job DSL 생성, GitOps 앱 디렉토리 PR |
| `build` | `Run`, `Read`, `Cancel` | Jenkins Job 실행·조회·중단 |
| `deploy` | `Read`, `Rollback`, `Promote` | 배포 기록 조회, revert 커밋(Alpha) 또는 PR(Beta·Prod), 같은 digest 승격 PR |
| `image` | `Read` | `container-registry` 조회 (digest, 서명, 취약점 요약) |
| `artifact` | `Read`, `Publish` | `package-repository` 의 테넌트 저장소 조회, 라이브러리 게시 계정 발급 (선택 역할, §3.16) |
| `quality` | `Read` | `code-quality` 게이트 결과 조회 (선택 역할, §3.16) |
| `runtime` | `Read`, `ReadLogs` | 대상 클러스터 팀 네임스페이스 읽기 |
| `observe` | `ReadMetrics`, `ReadLogs`, `ReadTraces` | 포털 API가 팀 라벨로 범위를 좁혀 Prometheus·Loki·Tempo 조회 |
| `iam` | `Read`, `ManageBinding` | 팀 정책 조회, 팀 구성원 바인딩 변경 PR |
| `console` | `Read` | 팀이 `developer-viewer` 를 연 OSS 도구의 팀 범위 조회. 리소스 `trn:telos:*:<team>:console/<tool>`. 프로비저너가 도구 매핑으로 파생한다 (§3.13.8) |
| `platform` | `*` | 운영자 전용. 클러스터 등록, 정책 원본 변경 승인 |

```yaml
# telos-gitops/iam/policies/team-developer.yaml (예시)
apiVersion: iam.telos.io/v1
kind: Policy
metadata:
  name: team-developer
statements:
  - effect: Allow
    actions: ["build:*", "runtime:*", "observe:*"]   # viewer 의 *:Read 는 계층으로 물려받는다
    resources: ["trn:telos:*:*:app/*"]
    condition: "resource.team in principal.teams"   # CEL. 생략하면 항상 참
  - effect: Allow                      # Prod 는 Allow 를 주지 않는다 (Deny 를 쓰지 않는다, 아래 계층 규칙)
    actions: ["deploy:Rollback"]
    resources: ["trn:telos:alpha:*:app/*", "trn:telos:beta:*:app/*"]
    condition: "resource.team in principal.teams"
---
apiVersion: iam.telos.io/v1
kind: PolicyBinding
metadata:
  name: team-order-developers
subjects:
  - kind: Group
    name: team-order                   # Keycloak 그룹
policies: ["team-developer"]
```

| 기본 역할 (정책 묶음) | 내용 |
|---|---|
| `viewer` | 팀 리소스 `*:Read` (`iam:Read`, `console:Read` 포함) |
| `developer` | `viewer` + 위 예시. 빌드, Alpha·Beta 롤백, 런타임 로그·관측 조회 |
| `release-manager` | `developer` + `deploy:Promote`, Prod `deploy:Rollback` (Beta·Prod 는 PR 생성까지. 병합은 보호 브랜치 승인자) (2026-11-23 결정), Management `deploy:Rollback` (플랫폼 테넌트의 자동 배포 환경이라 즉시 커밋, 2026-11-27) |
| `team-admin` | `release-manager` + `iam:ManageBinding` (자기 팀 그룹 안에서만), `repo:Connect` (2026-11-23 결정) |
| `platform-operator` | `platform:*`. 사용자 앱 배포 권한과는 분리한다. 아래 계층에 들지 않는다 |

- 역할 계층 [확정] (2026-11-23): `viewer` ⊂ `developer` ⊂ `release-manager` ⊂ `team-admin`. 상위 역할은 하위 역할 권한을 모두 가진다. 바인딩은 역할 하나만 걸고, 평가기는 그 역할과 하위 역할의 정책을 함께 적용한다.
- 계층 역할 정책에는 Deny 를 두지 않는다. Deny 는 상위 역할로 물려 올라가 상위 권한까지 막기 때문이다. 하위 역할에서 빼려는 권한은 Allow 를 주지 않는 것으로 표현한다. Deny 는 팀이 바인딩에 따로 거는 제한 정책(예: 특정 환경 로그 차단)에만 쓴다. 정책 회귀 시험이 이 규칙을 검사한다.

- 평가 순서: 일치하는 Deny가 있으면 거부, 없고 Allow가 있으면 허용, 둘 다 없으면 거부. [제안]
- 정책과 바인딩은 Git에 두고 PR로만 바꾼다. 포털의 "구성원 관리" 화면도 결과물은 PR이다. 감사 이력이 Git에 남는다. [제안]
- 구성원 조회 [확정] (5-5 P6, 2026-11-24): `GET /api/teams/{team}/members` 는 포털이 메모리에 올린 정책에서 그 팀 바인딩만 읽어 대상(사용자·그룹)별 역할과 제한 정책을 역할 계층 순으로 준다. 원본이 바인딩이라 "누가 어떤 역할인가" 를 보이고, Keycloak 팀 그룹의 실제 소속자 목록은 아니다(포털에 Keycloak 조회 계정이 없고 프로비저너 계정도 구성원을 읽지 못한다, §3.14). 바인딩 대상은 팀 그룹 `tenant-<팀>` 에도 속해야 적용된다는 안내를 화면에 함께 둔다. 소속자 목록이 필요해지면 포털 전용 Keycloak 조회 계정(그룹 `view-members` 만)을 먼저 정한다
- 평가기 [제안]: 별도 정책 엔진을 두지 않고 **포털 API 안의 평가기**가 `iam/` 정책을 판정한다. 액션·리소스는 와일드카드 일치로 비교하고, 조건식(`condition`)은 **CEL**로 쓴다. CEL은 Kyverno ValidatingPolicy와 Kubernetes ValidatingAdmissionPolicy가 쓰는 언어라, 클러스터 정책과 포털 정책의 문법이 하나가 된다.
- 평가기는 정책 파일을 메모리에 올려 판정하므로 요청마다 외부 호출이 없다. 정책 파일을 읽지 못하면 이전에 읽은 정책을 유지하고, 한 번도 읽지 못했으면 모두 거부한다(fail closed).
- 평가기 회귀 시험: 정책 예시마다 허용·거부 기대값 표를 두고 PR마다 실행한다. 정책 변경이 권한을 넓히는지 판단하는 데도 이 표를 쓴다.
- 역할 분담: Kyverno는 클러스터 안 리소스 정책(admission, RoleBinding 생성), 포털 평가기는 사용자 인가다. Kyverno Authz Server(HTTP 모드)로 단일화하는 안은 API가 alpha 단계이고 IAM 의미(기본 거부, 일치 정책 설명, 허용 액션 목록)를 직접 구현해야 해서 채택하지 않았다. Cedar·OPA는 조건이 많은 ABAC, 여러 조직 위임, 정책 변경의 정적 영향 분석이 필요해질 때 다시 검토한다(§8.1).

#### 3.13.5 포털 제품 RBAC (메뉴·버튼)

메뉴 권한을 별도 표로 두지 않고 §3.13.4 정책에서 계산한다. 아래 표는 정책에서 화면을 어떻게 파생하는지 정한 규칙이고, 권한을 새로 주는 표가 아니다. [제안] (상세안 2026-11-23)

**원칙**

- 포털 UI 는 `GET /me/permissions` 결과를 화면에만 쓴다. **인가는 매 API 요청에서 다시 평가한다.** 메뉴 숨김과 버튼 비활성은 보안 통제가 아니다. [확정]
- 화면 요소 하나는 (액션, 리소스 TRN) 한 쌍에 묶는다. 같은 버튼이 환경마다 다른 리소스를 가리키면 환경마다 따로 판정한다.
- 리소스 TRN 의 클러스터 부분은 그 리소스가 실제로 있는 클러스터다. 앱 배포·런타임은 대상 클러스터(`alpha`, `beta`, `prod` 의 `CLUSTER_ID`), 빌드·이미지·저장소 연결은 Management(`mgmt`, Jenkins·Harbor·GitHub App 이 있는 곳)다. [제안]

**메뉴 트리와 필요한 액션**

| 메뉴 (위치) | 보이는 조건 | 리소스 TRN | 안의 버튼 (필요한 액션) |
|---|---|---|---|
| 앱 목록 (첫 화면) | 로그인한 사용자 | 사용자 팀의 `app/*` | 앱 행은 그 앱 TRN 에 `*:Read` 계열 액션이 하나라도 허용될 때만 보인다 |
| 앱 상세 > 배포 추적 (기본 탭) | `deploy:Read` | `trn:telos:<env>:<team>:app/<app>` (환경마다) | 롤백 (`deploy:Rollback`), 승격 (`deploy:Promote`, 승격 대상 환경 TRN) |
| 앱 상세 > 빌드 | `build:Read` | `trn:telos:mgmt:<team>:app/<app>` | 실행 (`build:Run`), 중단 (`build:Cancel`), 로그 보기 (`build:Read`) |
| 앱 상세 > 이미지 | `image:Read` | `trn:telos:mgmt:<team>:app/<app>` | 없음 (digest, 서명, 취약점 요약 조회) |
| 앱 상세 > 런타임 | `runtime:Read` | `trn:telos:<env>:<team>:app/<app>` | 로그 탭 (`runtime:ReadLogs`). Pod 재시작·exec 같은 쓰기 버튼은 두지 않는다 (§3.11.1) |
| 앱 상세 > 도구 진단 링크 | `console:Read` | `trn:telos:*:<team>:console/<tool>` | 팀이 `developer-viewer` 를 연 도구만 (§3.13.8). 주 경로가 아니므로 탭이 아니라 링크로 둔다 |
| 저장소 연결 (팀 메뉴) | `repo:Connect` | `trn:telos:mgmt:<team>:app/*` | 연결 요청 (`repo:Connect`). 결과는 GitOps PR 과 프로비저너 대조다 |
| 구성원 (팀 메뉴) | `iam:Read` | `trn:telos:*:<team>:iam/*` (타입 이름 `iam`, 2026-11-23 결정). 조회 API 는 `trn:telos:mgmt:<team>:iam/members` 로 판정한다 | 구성원 변경 PR (`iam:ManageBinding`, 아직 없음) |
| 산출물·품질 (앱 상세 탭) | 테넌트에 선택 역할(`package-repository`, `code-quality`)이 켜져 있고 `artifact:Read`·`quality:Read` 허용 (§3.16) | `trn:telos:mgmt:<team>:app/<app>` | 게시 계정 발급 (`artifact:Publish`) |
| 관측 (앱 상세 탭) | `observe:*` 중 하나 | `trn:telos:<env>:<team>:app/<app>` | 지표 패널·알림 (`observe:ReadMetrics`), 로그 검색 (`observe:ReadLogs`), 트레이스 (`observe:ReadTraces`). 배포 기록 상세의 배포 전후 비교는 `observe:ReadMetrics` + `deploy:Read`. viewer 는 `observe:ReadMetrics` 만 (로그·트레이스에 요청 본문·개인정보가 들 수 있다, 2026-11-26 결정). 조회 대상이 아닌 환경은 탭 비활성과 사유 [제안] |
| 운영 (최상위, 별도 영역) | `platform:*` | `trn:telos:*:*:platform/*` (타입 이름 `platform`, 2026-11-23 결정) | 테넌트 목록, 팀 등록(`platform:RegisterTenant`), 대조 실행(프로비저너), 클러스터 등록. 사용자 앱 버튼과 섞지 않는다 |

**버튼별 리소스와 환경 범위**

| 버튼 | 액션 | Alpha | Beta·Prod |
|---|---|---|---|
| 빌드 실행·중단 | `build:Run`, `build:Cancel` | 환경과 무관 (`mgmt` TRN) | 같음 |
| 롤백 | `deploy:Rollback` | 즉시 revert 커밋. 버튼 문구 "이전 정상 버전으로 되돌리기" | revert PR 생성까지. 병합은 보호 브랜치 승인자. 버튼 문구 "롤백 PR 만들기" |
| 승격 | `deploy:Promote` (대상 환경 TRN) | 해당 없음 (Alpha 는 CI 게시가 반영) | 같은 digest 승격 PR 생성 |
| 배포 전략 | `app:Configure` | `values-strategy.yaml` 즉시 커밋 (§4.5) | PR 생성까지 |
| 다음 단계·끝까지 진행·전환 | `deploy:Advance` | Argo CD 액션(`resume`, `promote-full`) | 같음. Prod 는 `release-manager` 이상 |
| 중단 | `deploy:Abort` | Argo CD 액션(`abort`), 뒤이어 롤백 제안 | 같음 |
| 런타임 로그 | `runtime:ReadLogs` | 팀 앱 네임스페이스 최근 로그 | 같음. Prod 로그를 막을지는 팀 정책에서 Deny 로 정한다 |

- 버튼은 같은 화면이라도 환경 행마다 판정한다. 예: `developer` 는 Alpha·Beta 롤백 버튼이 켜지고 Prod 롤백 버튼은 꺼진다(Prod Allow 없음).
- Prod 롤백 PR 은 `release-manager` 이상이 만든다 [확정] (2026-11-23). 병합 승인자는 보호 브랜치 규칙이 정하고, 6단계 Beta·Prod 등록 전에 정한다.

**기본 역할별 허용 (§3.13.4 역할에서 파생)**

| 액션 | `viewer` | `developer` | `release-manager` | `team-admin` | `platform-operator` |
|---|---|---|---|---|---|
| `repo:Read`, `build:Read`, `deploy:Read`, `image:Read`, `runtime:Read` | 허용 | 허용 | 허용 | 허용 | 아니오 |
| `build:Run`, `build:Cancel` | 아니오 | 허용 | 허용 | 허용 | 아니오 |
| `deploy:Rollback` | 아니오 | Alpha·Beta 허용, Prod 없음 | Alpha·Beta·Prod·Management 허용 (Beta·Prod 는 PR 까지, Management 는 platform 테넌트만 배포된다) | `release-manager` 와 같음 | 아니오 |
| `deploy:Promote` | 아니오 | 아니오 | 허용 (PR 까지) | 허용 (PR 까지) | 아니오 |
| `deploy:Advance` (§4.5) | 아니오 | Alpha·Beta 허용 | 모든 대상 환경 | `release-manager` 와 같음 | 아니오 |
| `deploy:Abort` (§4.5) | 아니오 | 모든 대상 환경 | 모든 대상 환경 | 모든 대상 환경 | 아니오 |
| `app:Configure` (§4.5) | 아니오 | Alpha 허용 | 모든 대상 환경 (Beta·Prod 는 PR 까지) | `release-manager` 와 같음 | 아니오 |
| `runtime:ReadLogs` | 아니오 | 허용 | 허용 | 허용 | 아니오 |
| `repo:Connect` | 아니오 | 아니오 | 아니오 | 허용 | 아니오 |
| `iam:Read`, `console:Read` | 허용 | 허용 (계층) | 허용 (계층) | 허용 (계층) | 아니오 |
| `iam:ManageBinding` | 아니오 | 아니오 | 아니오 | 허용 (자기 팀 그룹 안) | 아니오 |
| `platform:*` | 아니오 | 아니오 | 아니오 | 아니오 | 허용 |

- `viewer` 의 `*:Read` 는 액션 이름이 `Read` 인 것만 맞는다. `runtime:ReadLogs` 는 포함되지 않는다. 로그는 별도 권한이다.
- 표의 "(계층)" 은 하위 역할에서 물려받은 권한이다(§3.13.4 역할 계층).
- `platform-operator` 는 사용자 앱 권한이 없다(§3.13.4). 운영자가 팀 앱 화면을 보려면 그 팀 바인딩이 따로 있어야 한다.

**숨김과 비활성**

| 상황 | 화면 처리 | 이유 |
|---|---|---|
| 메뉴(제품)에 허용 액션이 하나도 없다 | 메뉴를 숨긴다 | 쓸 수 없는 기능을 늘어놓지 않는다 |
| 리소스는 읽을 수 있고 그 버튼 액션만 없다 | 버튼을 보이되 비활성. 툴팁에 필요한 액션과 요청 경로("팀 관리자에게 `deploy:Promote` 요청") | 기능이 있다는 것과 권한을 얻는 방법을 알린다 |
| 명시적 Deny 로 막혔다 (예: 팀 제한 정책이 Prod 로그를 막음) | 비활성. 툴팁은 "정책으로 막힘" 만 보이고 정책 이름은 감사 기록에만 둔다 | 정책 구조를 화면에 드러내지 않는다 |
| 운영 메뉴, 다른 팀 리소스 | 숨긴다 (비활성으로도 보이지 않는다) | 존재 자체를 알릴 필요가 없다 |
| 권한은 있으나 상태가 맞지 않다 (되돌릴 이전 정상 버전 없음, 빌드 진행 중) | 비활성. 툴팁에 상태 사유 | 권한 사유와 상태 사유를 구분해 보인다 |

**거부 응답과 화면**

- API 는 403 과 아래 본문을 돌려주고 감사 기록에 남긴다. 사유는 `EXPLICIT_DENY`(일치한 Deny) 또는 `NO_MATCHING_POLICY`(일치 정책 없음) 둘이다. 일치한 정책 이름은 응답에 넣지 않고 감사 기록에만 둔다.

```json
{
  "code": "ACCESS_DENIED",
  "action": "deploy:Rollback",
  "resource": "trn:telos:prod:team-order:app/order-api",
  "reason": "NO_MATCHING_POLICY",
  "requestId": "<요청 ID>"
}
```

- 화면은 거부를 오류 배너로 보이고 요청 ID 를 함께 보인다(운영자 문의 때 감사 기록을 찾는 열쇠). 자동 재시도하지 않는다. 403 을 받으면 권한 캐시를 버리고 다시 받아 버튼 상태를 맞춘다.
- 다른 팀 리소스 요청은 존재를 알리지 않도록 **404** (`NOT_FOUND`) 로 돌려준다 [확정] (2026-11-23). 판정은 리소스 TRN 의 `<team>` 이 사용자 팀에 없을 때이고, 리소스가 실제로 없는 경우와 응답 본문·시간이 구분되지 않게 한다. 감사 기록에는 거부(`OTHER_TEAM`)로 남긴다. 403 은 자기 팀 리소스에서 액션이 허용되지 않을 때만 쓴다.

**`GET /me/permissions` 응답 모양**

- 요청: `GET /me/permissions?resource=<TRN>&resource=<TRN>...` (화면에 보이는 리소스를 한 번에). 리소스를 빼면 메뉴 계산용 제품 요약만 준다.

```json
{
  "subject": "<Keycloak sub>",
  "teams": ["team-order"],
  "policyRevision": "<telos-gitops iam/ 커밋 SHA>",
  "ttlSeconds": 60,
  "products": { "repo": true, "build": true, "deploy": true, "image": true, "runtime": true, "iam": true, "platform": false },
  "resources": [
    {
      "resource": "trn:telos:alpha:team-order:app/order-api",
      "allowed": ["deploy:Read", "deploy:Rollback", "runtime:Read", "runtime:ReadLogs"],
      "denied": ["deploy:Promote"]
    }
  ]
}
```

- `allowed` 는 화면에 있는 버튼 액션만 판정한 결과다(전체 액션 목록을 펼치지 않는다). `denied` 는 버튼 비활성 툴팁용이며 사유를 담지 않는다.

**캐시와 갱신 시점**

| 계층 | 규칙 |
|---|---|
| 서버 평가기 | 정책 파일을 메모리에 둔다(§3.13.4). 권한 응답은 매 요청 계산하고 따로 캐시하지 않는다 |
| 브라우저 | 응답을 메모리에만 둔다(`localStorage` 금지). `ttlSeconds` 가 지나면 다음 화면 전환 때 다시 받는다 |
| 정책 변경 | 모든 API 응답 헤더에 `X-Telos-Policy-Revision` 을 넣는다. 캐시의 `policyRevision` 과 다르면 다시 받는다 |
| 팀 구성원 변경 | Keycloak 그룹은 토큰에 실리므로 다음 토큰 갱신(access 10분, §3.13.2) 때 반영된다. 최대 지연은 access 토큰 수명이다 |
| 즉시 다시 받기 | 로그인·토큰 갱신, 팀 전환, 403 수신 |

#### 3.13.6 Kubernetes RBAC

| 주체 | 인증 | 권한 | 관리 |
|---|---|---|---|
| 플랫폼 머신 (Jenkins, Argo CD, ESO 등) | ServiceAccount 토큰 | 컴포넌트별 최소 Role (§3.3.2, §3.6) | Helm values, GitOps |
| 포털 API | 대상 클러스터별 읽기 SA | 팀 네임스페이스 `pods`, `pods/log`, `events`, `deployments`, `replicasets`, `argoproj.io/rollouts` 의 `get`·`list`·`watch`, `resourcequotas` 의 `get`·`list` (점진 배포, §4.5) | GitOps |
| 운영자 (6단계 이후 목표) | API 서버 OIDC (Keycloak issuer, `groups` claim, 접두사 `oidc:`) | `oidc:telos-viewers` → 조회 ClusterRole, `oidc:telos-operators` → 운영 ClusterRole (조회 전체, 쓰기는 플랫폼 네임스페이스). cluster-admin은 break-glass로만 | GitOps |
| 운영자 (5단계까지) | 프로필 kubeconfig (`$HOME/.telos/<프로필>/kubeconfig`, 클러스터 관리자 인증서) | 클러스터 전체. 사람별 구분과 감사 주체가 없다 | 프로필 디렉토리 0700·0600 |
| 개발자 | 1차는 직접 접근 없음 | 포털의 `runtime:*` 로 대신 조회 | |
| 개발자 직접 조회 (선택, 6단계 이후) | API 서버 OIDC | 팀 네임스페이스 `view` RoleBinding (`oidc:<team>` 그룹) | Kyverno `generate` 규칙이 `telos.io/team` 라벨을 보고 생성. 생성 규칙은 `runtime:Read` 를 가진 역할에만 맞춰 둔다 (라이브 미검증) |

- 네임스페이스는 `app-<team>-<app>` 이고 `telos.io/team` 라벨을 단다. 포털 API는 이 라벨로 팀 범위를 확인한다. [제안]
- Telos 액션과 Kubernetes 동사 대응: `runtime:Read` → `get`·`list`·`watch`, `runtime:ReadLogs` → `pods/log` `get`. 쓰기 동사는 어떤 사용자 정책에도 대응시키지 않는다. 배포는 Git으로만 한다(§2.3).
- k3s API 서버 OIDC는 `--kube-apiserver-arg=authentication-config=<파일>` 로 구조화 인증 설정을 넣는다. Keycloak issuer를 API 서버가 신뢰하는 CA로 열어야 한다. (라이브 미검증)
- kubectl OIDC 는 **5단계에서 도입하지 않고 6단계 이후로 미룬다** [확정]. 이 인자는 k3d 클러스터 생성 인자(`profiles/<프로필>/k3d/*.yaml` 의 `k3s.extraArgs`)이고 인증 설정 파일 마운트까지 필요해, 넣으려면 클러스터를 다시 만들어야 한다. 그 전까지 운영자는 프로필 kubeconfig 를 쓴다.

**운영자 kubectl 직접 접근 규칙 [미결정]** (Beta·Prod 등록 전에 정한다, §8.2. Beta·Prod 적용안은 §3.17.6)

운영자가 kubectl 로 클러스터에 직접 접근하는 경로는 포털·GitOps 를 거치지 않으므로, OIDC 도입과 별개로 아래 항목을 규칙으로 정한다.

| 항목 | 정할 내용 | 현재 방향 [제안] |
|---|---|---|
| 기본 권한 | 평상시 직접 접근의 권한 범위 | 조회 전용. 쓰기는 플랫폼 네임스페이스로 한정하고 `app-*` 쓰기는 하지 않는다 (배포는 Git 으로만, §2.3) |
| 권한 상승 | cluster-admin·앱 네임스페이스 쓰기가 필요할 때 | break-glass(R2)로만. 기한 있는 자격 증명, 기록 선행, 사용 후 회전 |
| 신원 | 누가 명령을 보냈는지 | OIDC 도입 후 사람별 신원(`oidc:<user>`). 공유 관리자 인증서는 break-glass 전용으로 내린다 |
| 감사 | 직접 접근 기록 | k3s 감사 로그(§3.13.9)에서 사람 주체의 쓰기 요청을 따로 조회·알림 (6-1 드리프트 알림과 연결) |
| 자격 증명 수명 | kubeconfig·토큰 유효 기간 | OIDC access 10분, 세션 8시간 (§3.13.2). 장기 인증서 kubeconfig 를 사람에게 배포하지 않는다 |
| 접근 경로 | 어디서 API 서버에 닿는가 | 운영자 사설 경로만. 대상 환경은 VPN·bastion 등 출발지 제한 |

#### 3.13.7 OpenBao 역할

| 용도 | 엔진 | 사용 주체 | 경로 예 |
|---|---|---|---|
| 정적 도구 자격 증명 (포털용 Jenkins API 토큰, Harbor robot) | KV v2 | ESO, 포털 API, Jenkins Controller | `kv/platform/<역할>/<용도>`, `kv/tenants/<tenant>/<역할>/<용도>` (도구 이름을 쓰지 않는다, §3.16) |
| Argo CD 대상 클러스터 토큰 | Kubernetes secrets engine (기한 있는 SA 토큰 발급) | 클러스터 등록 스크립트 | `k8s/<CLUSTER_ID>/argocd-deployer` |
| PostgreSQL 계정 (Keycloak, 포털) | Database secrets engine (동적 계정) | 각 앱 | `database/creds/<app>` |
| 이미지 서명 | Transit (cosign) | Jenkins 게시 단계 | `transit/keys/cosign-<team>` |
| 내부 TLS | PKI | 플랫폼 구성요소 | `pki/issue/telos-internal` |

- 머신 인증은 클러스터마다 JWT auth 마운트를 따로 두고(`auth/jwt-telos-<CLUSTER_ID>`, 로컬은 `jwt-telos-mgmt`·`jwt-telos-alpha`), 역할을 `<namespace>/<serviceaccount>` 에 묶는다. [확정] (§3.6)
- 운영자는 OIDC auth(Keycloak)로 들어온다. **개발자는 OpenBao에 직접 접근하지 않는다.** 앱 비밀값은 ESO가 팀 네임스페이스로 넣는다. [확정] (2026-11-28 nhncloud 실측)
  - 로그인: OIDC 역할 `operator` 의 `bound_claims.groups` 가 `telos-viewers`·`telos-operators` 뿐이고 `token_policies` 가 비어 있다. 두 그룹 밖의 사용자(개발자)는 로그인하지 못한다.
  - 권한: 외부 그룹이 같은 이름의 정책 하나에만 묶인다. 두 정책 모두 `kv/metadata/*` 는 `list` 만 주고 `kv/data/*` 는 주지 않는다. 운영자도 비밀값 경로 목록만 보고 값은 읽지 못한다. `telos-operators` 는 여기에 AppRole `telos-ansible`·`telos-provisioner`·`telos-portal` 의 secret_id 발급(`update`)만 더한다.
  - 실측: 운영자 OIDC 토큰(`identity_policies: [telos-operators]`)으로 `LIST kv/metadata/platform` 200, `GET kv/data/platform/ci-engine/break-glass`·`kv/data/clusters/alpha-kr1/argocd` 403. `sys/capabilities-self` 는 `kv/data/*`·`transit/sign/*`·`sys/policies/acl/*` 모두 `deny` 다.
  - 사람이 비밀값을 보는 경로는 두 가지다. break-glass(`generate-root`, Runbook R5)와, 운영자가 발급한 secret_id 로 AppRole 에 로그인하는 간접 경로다. 둘 다 감사 기록에 남고, 후자의 secret_id 는 15분 1회용이다.
- 빌드 게시 단계는 Jenkins Controller 의 SA 로 로그인한다. Agent Pod 용 JWT 역할은 만들지 않는다 (§3.13.10).
- **부트스트랩 신원 [확정]**: OpenBao(5-1)가 Keycloak(5-3)보다 먼저 올라가므로 그 사이에는 운영자 OIDC 로그인이 없다. 아래 순서로 넘어간다. 절차는 Runbook R5.

| 구간 | Ansible 기반 설정이 쓰는 신원 | 끝내는 조건 |
|---|---|---|
| init 직후 | root 토큰 (관리자 정책 토큰 발급에만 사용) | 관리자 정책 토큰 발급 후 root revoke |
| 5-1 ~ 5-3 | 기한 있는 관리자 정책 토큰 `telos-bootstrap` (로컬 0600 보관) | Keycloak OIDC auth 활성화, `telos-operators` 로그인 확인 |
| 5-3 이후 | 운영자는 OIDC 로그인(`operate`). Ansible 기반 설정은 AppRole `telos-ansible` 로 하고, secret_id 는 운영자가 실행 직전에 발급한다(TTL 15분, 1회 사용) [확정] ([ADR 0020](adr/0020-ansible-openbao-approle.md)) | `telos-bootstrap` 토큰 revoke. root 가 필요하면 `generate-root` 로 재생성(break-glass) |

- nhncloud 프로필도 같은 전환을 한다 [확정] (2026-11-28, 계획 `infra-solver-backup-drift` A. 같은 날 W4 재설치에서 실측: AppRole configure 3차 changed=0, 폐기, 폐기 뒤 configure changed=0·`make verify-all` 395/0, 폐기 뒤 `make bootstrap` 시작 검사로 멈춤). 로그인 스크립트는 모든 프로필에서 돈다(Makefile `OPENBAO_LOGIN`). 기반 설정 토큰이 유효한 동안은 그것을 쓰고, 폐기·만료 뒤에는 운영자 세션으로 AppRole 을 쓴다. 재설치(`make bootstrap` 이 OpenBao 를 새로 초기화)는 새 기반 설정 토큰을 만들므로, 재설치 뒤 운영자가 `TELOS_OPENBAO_AUTH=approle make configure` 를 두 번 돌려 `changed=0` 을 본 다음 `make openbao-bootstrap-revoke CONFIRM=yes` 로 폐기한다(AppRole 로그인을 먼저 확인하고, 폐기 뒤 조회 403 을 본다). 폐기 뒤 운영자 스크립트(`verify-stage3` 등)는 `lib.sh openbao_token_header` 로 운영자 세션의 AppRole 토큰을 받는다. `make provision` 의 무입력 발급(ADR 0028)은 사라지고 운영자 세션이 필요하다(일상 대조는 클러스터 안 프로비저너, ADR 0033). 폐기한 클러스터에서 `make bootstrap` 단계 재개는 시작 검사가 막는다: AppRole 토큰(30분, 최대 1시간)과 래핑 secret_id(15분)가 단계 부트스트랩 전체보다 짧다. 도구 설정은 `make configure`, 처음부터는 정리 뒤 재설치(새 기반 설정 토큰)다. 폐기 전에 unseal 키 조각의 보관 위치를 확인한다: 폐기 뒤 복구 경로는 운영자 OIDC 와 generate-root 뿐이다. 로그인 스크립트는 OpenBao 가 초기화·unseal 전이면 건너뛴다(부트스트랩이 처리).

- Kubernetes secrets engine을 쓰면 §3.3.3의 Argo CD 토큰 수동 회전을 OpenBao 발급·만료로 바꿀 수 있다. (라이브 미검증)

**구현 (5-1, 2026-11-17)**

| 항목 | 내용 |
|---|---|
| 설치 | Management `telos-openbao`, 공식 차트 0.30.6(OpenBao 2.7.2), standalone, 내장 저장소 pebbledb, injector·authDelegator 끔. 기반 설정은 Ansible `secrets_openbao_baseline` |
| audit | 설정 파일에 선언한 파일 장치(`/openbao/audit/audit.log`). OpenBao 2.x 는 API 로 audit 장치를 만들 수 없다(실측). 바꾸면 Pod 재시작이 필요하다 |
| 봉인 | 재시작하면 봉인된다. 로컬 프로필은 `make configure` 가 `$HOME/.telos/local/openbao/init.json`(0600)의 unseal 키로 푼다 (Runbook R5) |
| 네트워크 | 8200 은 `telos-external-secrets`, `telos-jenkins`, ops Gateway 프록시에서만 (NetworkPolicy). alpha ESO 는 `openbao.ops.<도메인>`(ops Gateway, 프로필 CA 검증)으로 들어온다 |
| 머신 토큰 | audience `openbao`, 로그인 토큰 10분. API 서버 기본 audience 토큰은 거부된다(실측) |

KV 경로:

| 경로 | 내용 | 소비자 |
|---|---|---|
| `kv/platform/ci-engine/break-glass` | Jenkins 관리자 (`jenkins-admin` Secret) | ESO `openbao-platform` |
| `kv/platform/container-registry/break-glass` | Harbor 관리자 (KV 만) | Ansible (5-3 부터 AppRole) |
| `kv/platform/container-registry/charts-argocd` | 차트 저장소 robot (`repo-telos-charts`) | ESO `openbao-platform` |
| `kv/platform/source-control/pipeline-library` | 공유 라이브러리 읽기 키 (`scm-telos-platform`) | ESO `openbao-platform` |
| `kv/platform/provisioner/<역할>` | 프로비저너 도구 계정 자격 증명. `source-control` 은 GitHub App(`appId`, `privateKey`) (5-4, ADR 0022) | 프로비저너 (AppRole `telos-provisioner`). ESO 플랫폼 스토어 정책은 이 경로를 `deny` 로 막는다 |
| `kv/clusters/<CLUSTER_ID>/argocd` | Argo CD 클러스터 Secret (`cluster-<id>`). 토큰 회전(R3)은 이 경로의 `config` 를 바꾼다 | ESO `openbao-platform` |
| `kv/tenants/<tenant>/source-control/<app>` | 소스 저장소 읽기 키 (deploy key 개인키) | Jenkins Controller (`jenkins-scm`, 5-4 P7). Job DSL 이 읽어 앱 Job 범위 자격 증명으로 둔다. ESO 로 Secret 을 만들지 않고, ESO 플랫폼 스토어 정책에서도 뺐다 |
| `kv/tenants/<tenant>/gitops-repository/argocd-read` | 테넌트 GitOps 읽기 키 (`repo-gitops-<tenant>`) | ESO `openbao-platform` |
| `kv/tenants/<tenant>/container-registry/pull` | 대상 클러스터 pull (`telos-registry-pull`) | ESO `openbao-<tenant>` (대상 클러스터) |
| `kv/tenants/<tenant>/container-registry/ci-push` | 게시 push robot (username, password) | Jenkins Controller (`jenkins-publish`) |
| `kv/tenants/<tenant>/gitops-repository/ci` | 테넌트 GitOps 쓰기 키 | Jenkins Controller (`jenkins-publish`) |

- 5-1 이관은 KV 에 이관 전 Secret 의 최종 데이터를 그대로 넣었다(같은 이름·키·값을 증명하기 위해). 원시 자격 증명 단위로 다시 정리하는 것은 프로비저너(5-4)가 넘겨받을 때 한다. 게시 자격 증명은 처음부터 원시 값이다.
- Argo CD 루트 저장소 키(`repo-telos-gitops`)는 Argo CD 가 OpenBao 를 설치하므로 부트스트랩 Secret 으로 남는다(순환 의존). 프로필 CA(`telos-ca`)는 PKI 엔진 도입 때 다룬다.

ESO 스토어 (테넌트 격리):

| 스토어 | 클러스터 | 쓸 수 있는 네임스페이스 | OpenBao 역할 · 정책 |
|---|---|---|---|
| `openbao-platform` | Management | `telos-jenkins`, `telos-argocd` | `jwt-telos-mgmt/eso-platform` · 플랫폼·클러스터 경로, 테넌트 소스·GitOps 읽기 키 |
| `openbao-<tenant>` | 대상 클러스터 | 라벨 `telos.io/tenant=<tenant>`, `telos.io/purpose=app` | `jwt-telos-<CLUSTER_ID>/eso-<tenant>` · `kv/tenants/<tenant>/container-registry/pull`, `kv/tenants/<tenant>/apps/*` |

- 테넌트 앱도 `ExternalSecret` 을 만들 수 있으므로(§3.5.1), 스토어를 테넌트마다 나누고 네임스페이스 라벨 조건과 OpenBao 정책 두 겹으로 막는다. 실측(2026-11-17): 다른 테넌트 스토어 참조는 ESO 조건에서, 같은 스토어로 다른 테넌트 경로 읽기는 OpenBao 403 으로 거부됐다.
- 대상 클러스터의 테넌트 `platform` 스토어 이름도 `openbao-platform` 이다. Management 의 플랫폼 소비자 스토어와 클러스터가 달라 충돌하지 않지만, 문서·명령에서는 클러스터를 함께 적는다.

#### 3.13.8 OSS 도구 접근 (공통 권한 체계)

모든 OSS 도구(Jenkins, Argo CD, Harbor, Grafana, OpenBao, Keycloak, Kubernetes, GitHub)의 권한을 같은 권한 수준과 주체 분류로 정한다. 결정 근거는 [ADR 0017](adr/0017-tool-access-model.md), 도구별 구현 대응과 2026-11-17 현황은 [reviews/tool-access-model.md](reviews/tool-access-model.md). [확정]

**권한 수준**

| 수준 | 의미 |
|---|---|
| `none` | 접근 없음. 모든 주체의 기본값 |
| `read` | 상태·로그·결과 조회. 비밀값 조회는 포함하지 않는다 |
| `operate` | 정해진 운영 동작 실행(빌드 실행·중단, refresh·sync, 스캔). 원하는 상태(Git, 도구 설정)는 바꾸지 않는다 |
| `configure` | 도구 설정·오브젝트 변경. Git, Ansible, 프로비저너를 거친다 |
| `admin` | 전체. 비밀값 조회, 스크립트 실행 포함. break-glass 전용 |

**주체와 최대 수준**

| 주체 | 신원 | 최대 수준 |
|---|---|---|
| break-glass | 도구별 로컬 관리자 1개, 자격 증명은 OpenBao | `admin` |
| 운영자 조회 | Keycloak 그룹 `telos-viewers` | `read` |
| 운영자 | Keycloak 그룹 `telos-operators` | `operate` |
| 개발자 | Keycloak 팀 그룹 | 기본 `none`. `developer-viewer` 를 연 도구만 팀 범위 `read` |
| 포털 API | 도구별 머신 계정, 조회용·실행용 분리, 전 테넌트 공유 | `operate` (도구별로 다름, §3.11.4) |
| 프로비저너 | 도구별 머신 계정 | `configure` (팀 단위 오브젝트만) |
| Ansible 기반 설정 | AppRole `telos-ansible`(실행마다 secret_id, [ADR 0020](adr/0020-ansible-openbao-approle.md))로 OpenBao 에서 도구 관리자 자격 증명을 읽는다 | `admin` (실행 시점에만) |
| CI·CD 머신, 테넌트 robot | 클러스터 SA (ADR 0016), 테넌트 robot (ADR 0011·0015) | 하는 일 단위, 테넌트 범위 |

**규칙**

- 사람의 최대 수준은 `operate` 다. `configure` 와 `admin` 은 사람 계정에 매핑하지 않는다.
- 운영자 그룹은 두 단계(`telos-viewers`, `telos-operators`)로 모든 도구에 같은 모양으로 매핑한다. 매핑 값은 Ansible 기반 설정의 변수로 고정한다.
- 포털 도구 계정은 도구마다 조회용·실행용 하나씩이고 전 테넌트가 공유한다. 테넌트 구분은 포털 평가기(§3.13.4)가 한다. 테넌트 범위가 여러 조직으로 정해지면 테넌트별 계정을 다시 검토한다.
- break-glass 자격 증명은 꺼낼 때마다 사용 후 회전하고, 쓰지 않아도 180일마다 회전한다.
- 도구 로컬 관리자는 break-glass 계정 하나만 남긴다. 끌 수 있는 도구는 평시에 끈다(Argo CD `admin.enabled: false`, Jenkins 는 OIDC 전환 후 escape hatch). 끌 수 없는 도구(Harbor, Grafana)는 로그인 폼을 숨기거나 비밀번호를 OpenBao 에 두고 회전한다.
- Harbor 운영자 조회는 시스템 관리자 지정이 아니라, 프로비저너가 테넌트 프로젝트마다 운영자 그룹을 멤버(`limitedGuest`·`guest`)로 추가해 구현한다.

**구현 (5-3b·5-3e, 2026-11-18 실측)**

| 도구 | OIDC 연결 | 운영자 매핑 | break-glass | 실측 |
|---|---|---|---|---|
| 공통 | Keycloak realm `telos` 의 도구별 confidential client(`argocd`, `jenkins`, `harbor`), PKCE S256, `groups` 클레임(그룹 이름). client secret 원본은 OpenBao `kv/platform/<역할>/oidc`, Keycloak client 는 Ansible(`identity_keycloak_baseline`), 도구 공급은 ESO. 도구는 프로필 CA(`telos-ca`)로 issuer TLS 를 검증한다 | | | 그룹 없는 사용자는 모든 도구에서 권한 없음 |
| Argo CD | `oidc.config` | `telos-viewers` → `role:readonly`, `telos-operators` → readonly + `applications, sync` | `admin.enabled: false` | viewer sync 403, operator sync 200, update·delete·override·action·exec 는 둘 다 `no` |
| Jenkins | `oic-auth` (`scopesOverride: openid profile email groups`) | `matrix-auth`: viewers `Overall/Read`·`Job/Read`, operators + `Job/Build`·`Job/Cancel` | escape hatch(로컬 admin, 그룹 `telos-break-glass`) 만 `Overall/Administer`. 검증 스크립트 API 도 이 계정 basic 인증 | operator 빌드 실행·취소 성공, Replay 편집 폼 없음, `replay/run` 403, 스크립트 콘솔·`config.xml` 403 |
| Harbor | `oidc_auth`, 자동 등록, `oidc_groups_claim: groups` | 테넌트 프로젝트 멤버: viewers `limitedGuest`, operators `guest` (5-4 전까지 Ansible `tenant_registry_harbor`) | admin 로컬 로그인 유지(끌 수 없음) | viewer·operator 프로젝트 저장소 조회, 개발자 403, 프로젝트 생성 403. robot·레지스트리 API 는 영향 없음 |

- 도구 client 의 password grant 는 로컬 프로필에서만 켠다(검증 스크립트가 시험 사용자로 권한을 시험한다). 대상 환경은 끈다.
- Harbor 의 ID 토큰 API 인증은 브라우저 로그인으로 한 번 등록된 사용자만 받는다. Jenkins 의 Bearer 토큰 API 접근(`allowTokenAccessWithoutOicSession`)은 이 구성에서 익명으로 처리돼, 시험은 authorization code 흐름으로 세션을 만들어 한다.

**`developer-viewer`** (개발자 도구 조회 확장 슬롯)

포털이 쓰기와 핵심 조회를 맡고, 포털로 다시 만들기 어려운 심화 진단 화면만 도구 UI 조회로 연다.

| 규칙 | 내용 |
|---|---|
| 기본값 | `none`. 팀이 요청해 정책에 넣을 때만 연다 |
| 원본 | `iam/` 정책의 `console:Read` (리소스 `trn:telos:*:<team>:console/<tool>`). 프로비저너가 도구 매핑으로 파생한다. 도구에 손으로 넣지 않는다 |
| 범위 | 테넌트 범위만. 전역 조회 역할(Argo CD `role:readonly`, Jenkins 전역 Read)은 주지 않는다 |
| 수준 | 최대 `read`. 비밀값 조회 없음 |
| 대상과 순서 | Grafana 팀 폴더 `Viewer` (6단계) → Argo CD 테넌트 AppProject 조회 role → Harbor 테넌트 프로젝트 `limitedGuest`. **Jenkins 는 열지 않는다**(포털이 로그·테스트 요약을 제공하고, 빌드 로그와 폴더 권한의 경계 위험이 크다) |
| 위치 | 포털 기능을 대신하지 않는다. 포털에 필요한 정보가 도구에만 있으면 포털 기능 후보로 올린다 |

#### 3.13.9 감사

| 기록 | 출처 | 보관 |
|---|---|---|
| 포털 요청 (사용자, 액션, TRN, 판정, 일치 정책, 요청 ID, 하위 호출) | 포털 DB | 관측 데이터 보관 주기(30일)와 분리. **1년** [확정] |
| 로그인·토큰 발급 | Keycloak 이벤트 | 위와 같음 |
| 비밀값 접근 | OpenBao audit device | 위와 같음 |
| Kubernetes API 요청 | k3s 감사 로그 | 위와 같음 |

감사 기록을 Loki로도 보내 검색할 수 있게 하되, Loki의 30일 삭제가 감사 원본을 지우지 않도록 원본은 별도 저장소에 둔다. [제안]

#### 3.13.10 게시 단계 자격 증명 발급

게시 단계 자격 증명(레지스트리 `ci-push`, 캐시 `cache-rw`, GitHub App 설치 토큰, cosign 서명)은 **Jenkins Controller 가 OpenBao 에서 받아 보호 브랜치 빌드의 게시 단계에만 넘긴다.** [확정]

이유: OpenBao JWT 역할은 `<namespace>/<serviceaccount>` 에 묶이는데, 같은 테넌트의 PR 빌드와 보호 브랜치 빌드는 같은 빌드 네임스페이스와 SA 를 쓴다. SA 신원만으로는 둘을 구분할 수 없으므로, 빌드 종류를 아는 Controller 가 판정한다.

```mermaid
sequenceDiagram
    participant J as "Jenkins Controller"
    participant L as "공유 라이브러리 (trusted)"
    participant B as "OpenBao"
    participant A as "Agent 게시 컨테이너"
    participant R as "Harbor / GitHub"

    J->>B: "1. Controller SA 토큰으로 JWT 로그인 (auth/jwt-telos-mgmt)"
    B-->>J: "OpenBao 토큰 (게시 경로 읽기 정책)"
    L->>L: "2. 보호 브랜치 판정 (job 의 SCM head 기준)"
    alt "보호 브랜치 빌드"
        L->>B: "3. 테넌트 게시 자격 증명 조회"
        B-->>L: "robot 비밀값, GitHub App 키"
        L->>A: "4. 게시 단계 컨테이너에만 주입"
        A->>R: "5. push, GitOps 커밋"
        L->>L: "6. 단계 종료 시 폐기"
    else "PR, 그 밖의 빌드"
        L-->>A: "발급 없음, 게시 단계 건너뜀"
    end
```

결정 근거와 검토한 대안은 [ADR 0016](adr/0016-machine-auth-and-publish-credential-path.md), 2026-11-17 로컬 실측은 [reviews/publish-credential-gate.md](reviews/publish-credential-gate.md).

**판정 규칙 [확정]**

| 규칙 | 내용 | 실측 근거 |
|---|---|---|
| 판정 위치 | 전역 trusted 공유 라이브러리(`telosPipeline`) 안. 사용자 Jenkinsfile 이 아니다 | |
| 판정 입력 | 현재 CPS 실행의 소유 빌드 → job → SCM head. `env.BRANCH_NAME`, 빌드 파라미터, 사용자 인자는 쓰지 않는다 | env 는 `withEnv`·대입·파라미터로 위조됨, head 는 위조되지 않음 |
| 발급 조건 | head 가 브랜치(변경 요청 아님)이고 보호 브랜치 목록에 있음. 1차 목록은 `main` 하나 (E4) | |
| 보호 브랜치 목록 원본 | 플랫폼 설정(프로비저너 소유). 테넌트가 고치는 `app.yaml` 에 두지 않는다 | |
| 발급 함수 | 자격 증명을 만드는 **모든 함수가 안에서 직접 판정**한다. 판정 없이 발급하는 공개 클래스·메서드를 라이브러리에 두지 않는다 | 판정 없는 라이브러리 클래스·`vars` 메서드는 사용자 코드에서 직접 호출되어 발급됨 |
| Jenkins Credentials 스토어 | 게시 자격 증명을 시스템·폴더 Credentials 에 두지 않는다 | 폴더·시스템 범위 자격 증명은 다른 브랜치 빌드에서 읽힘 |
| job 형태 | 앱 job 은 multibranch 로 둔다. SCM head 가 없는 job 은 항상 거부된다. 브랜치 발견 시 자동 빌드는 억제한다(실행은 포털·수동) | `team-sample/sample-app` 2026-11-17 전환. 판정 구현 `pipeline-library/src/io/telos/Gate.groovy`, `verify-stage3` PASS 26·`verify-stage4` PASS 27 |
| 파라미터 | 판정과 체크아웃 대상에 파라미터를 쓰지 않는다. 라이브러리는 `checkout scm` 만, 포털은 job 지정만 한다 (E5) | |
| 수명 | 게시 단계 안에서만 유효. GitHub App 설치 토큰 1시간 | 실패·중단 뒤 잔존 없음, 중단 시 Agent Pod 회수 |

**예외 처리 [확정]** (E1~E9)

| # | 경우 | 결정 |
|---|---|---|
| E1 | PR 쪽 Jenkinsfile 실행, 판정 위조·우회 | 위 판정 규칙으로 닫는다. GitHub PR head(`ChangeRequestSCMHead`)는 5-4 에서 실측한다 (라이브 미검증) |
| E2 | 저장소 `main` 보호 | 프로비저너가 저장소 연결 시 branch protection·룰셋을 확인하고, 없으면 그 앱에 발급하지 않는다. 로컬 프로필 예외는 프로필 설정으로 명시한다. 시험 시점 4개 저장소 모두 보호 없음. 2026-11-23 App 설치 토큰으로 다시 조회해도 `Branch not protected`(404) 였다. 로컬 저장소는 개인 무료 계정의 private 저장소라 보호를 걸 수 없는 것으로 보고 로컬 예외로 둔다 (ADR 0022) |
| E3 | Replay, 스크립트 콘솔 | head 판정으로 막을 수 없다(실측). `matrix-auth` 로 `Run/Replay`, `Overall/RunScripts` 를 break-glass 계정만 갖게 하고 운영자 그룹에도 주지 않는다 (5-3). 사용은 감사 알림 대상(6-1) |
| E4 | 태그, release·hotfix 브랜치 | 1차는 `main` 만. 확장은 프로비저너 설정으로 |
| E5 | 포털 빌드 요청, 파라미터 빌드 | 브랜치·SHA 파라미터를 받지 않는다 |
| E6 | Controller 권한 크기 | 단일 Controller 유지. 사용자 코드 → Controller 경로는 샌드박스가 막는다(실측). 남는 위험(라이브러리 결함, Replay, 스크립트 콘솔)은 라이브러리 PR 리뷰와 E3 로 줄인다. 테넌트 범위가 여러 조직이면 다시 검토 |
| E7 | cosign 서명 경로 | **Controller 대행 서명** [확정] (2026-11-17 실측). trusted 라이브러리(`PublishCredentials.sign`)가 cosign simplesigning 페이로드를 만들고 Controller 신원으로 Transit `sign` 을 호출한다. Controller 는 키 읽기·내보내기가 거부된다(403, 실측). 첨부는 `cosign-attach.sh`(레지스트리 API). child token 안은 쓰지 않는다 |
| E8 | 전달, 실패·중단 | 0600 임시 파일로 전달하고 단계 끝에 지운다. 게시 컨테이너는 플랫폼 스크립트만 실행한다(`withEnv` 값은 그 컨테이너 모든 프로세스가 읽음, 실측). 로그 마스킹은 `mask-passwords` 플러그인에 `Secret` 객체로 넘긴다. 값은 trusted 라이브러리의 NonCPS OpenBao 클라이언트가 받아 `Secret` 으로만 보관하고, `getContext(hudson.FilePath)` 원격 쓰기로 0600 파일을 만든다. `withEnv`·`writeFile`·문자열 인자는 빌드 기록에 값이 남으므로 쓰지 않는다. `hashicorp-vault-plugin` 은 쓰지 않는다(스토어 자격 증명이 모든 빌드에 열림) [확정] (2026-11-17 실측, [reviews/publish-credential-gate.md](reviews/publish-credential-gate.md) §4.1) |
| E9 | 라이브러리 메서드 직접 호출 | trusted 라이브러리 메서드는 사용자 Jenkinsfile 이 직접 부를 수 있다(private 포함, 검토 문서 A3·A4). 그래서 OpenBao 호출은 `PublishCredentials.vault()` 하나를 지나고, 경로를 그 빌드의 테넌트·job(Gate 의 job 경로)으로 판정한다: 자기 테넌트 `ci-push`·`gitops ci`·`transit/sign/cosign-<자기 테넌트>`, 공유 포털 이벤트 토큰, 미러 토큰은 `TELOS_MIRROR_TARGETS` 에 있는 플랫폼 Job 만. OpenBao 토큰을 돌려주는 메서드는 두지 않고, HTTP 호출은 OpenBao 주소로만 간다 [확정] (2026-11-28 코드 리뷰 반영, 검토 문서 A13. 같은 날 W4 에서 break-glass Replay 로 타 테넌트·미러 경로 12건 거부와 대조군 성공을 실측) |

### 3.14 플랫폼 도구 수명과 내부 설정 소유

Argo CD는 Git의 Kubernetes 리소스만 맞춘다. Harbor 프로젝트, robot 계정, Keycloak client, OpenBao 정책처럼 **도구 API 안에만 있는 상태**는 Argo CD가 보지도 맞추지도 못한다. 그래서 도구 하나를 세 층으로 나눠 소유한다. 결정 근거는 [ADR 0007](adr/0007-tool-lifecycle-and-config-ownership.md). [확정]

| 층 | 소유자 | 내용 |
|---|---|---|
| 설치 | Argo CD Application (Helm) | 도구마다 Application 하나. 버전, 동기화 상태, 롤백을 Argo CD에서 운영한다 |
| 기반 설정 (도구당 1회, 시스템 수준) | Ansible (§3.9.3 공통 부트스트랩 다음 단계) | OIDC 연결, 시스템 계정·robot, 정책 기본값, 인증 마운트 |
| 테넌트 설정 (팀·앱 단위, 요청마다) | **Telos 프로비저너** (포털 백엔드 모듈) | 팀 프로젝트, 팀 robot, 팀 그룹, 팀 비밀 경로 |

도구가 Git 선언 방식을 지원하면 그것을 먼저 쓰고(Argo CD 소유), 지원하지 않는 것만 도구 API로 처리한다.

```mermaid
sequenceDiagram
    participant G as telos-gitops
    participant A as Argo CD
    participant T as 도구 (예: Harbor)
    participant S as Ansible (기반 설정)
    participant B as OpenBao
    participant P as Telos 프로비저너

    G->>A: 1. 도구 Application (차트 + values)
    A->>T: 2. 설치·동기화, Healthy
    S->>T: 3. 상태 API 확인 후 기반 설정
    S->>B: 4. 생성된 자격 증명 저장
    S->>P: 5. 도구 등록 (엔드포인트, 버전, 자격 증명 경로)
    Note over P: 이후 사용자 요청마다
    P->>T: 6. 팀 단위 오브젝트 생성 (멱등)
    P->>B: 7. 팀 자격 증명 저장, ESO가 배포
    P->>P: 8. 주기 대조로 도구 내부 드리프트 감지
```

| 도구 | Git 선언 → Argo CD | 기반 설정 → Ansible | 팀·앱 단위 → 프로비저너 |
|---|---|---|---|
| Argo CD | AppProject, Application, 저장소 연결 Secret(ESO) | 관리자 계정 OpenBao 이관, OIDC 전환 | 팀 AppProject와 앱 디렉토리는 GitOps PR로 만든다 (API 직접 호출 안 함) |
| Jenkins | JCasC, Job DSL seed, 플러그인 목록 | 시스템 자격 증명 OpenBao 연동 | 팀 폴더·Job은 Job DSL 정의 PR. 빌드 실행·조회는 API |
| Harbor | 선언 방식 없음 | OIDC, 시스템 robot, 보존·불변 정책 기본값, 프로필 CA | 팀 프로젝트, `ci-push-<team>` robot, 클러스터별 pull robot, 멤버 |
| Keycloak | Operator realm 가져오기는 생성 시 1회라 지속 관리에 쓰지 않음 | realm `telos`, 도구별 OIDC client, 기본 그룹. Ansible `community.general.keycloak_*` 모듈 [확정] | 팀 그룹, 구성원. Admin API 로 만든다 [확정] (정책 바인딩은 `iam/` PR, §3.13.4) |
| OpenBao | 선언 방식 없음 | 인증 마운트(클러스터별 JWT, OIDC), 엔진, 플랫폼 정책. 부트스트랩 신원은 §3.13.7 | 팀 경로와 팀 정책 |
| Grafana | 데이터소스·대시보드 (ConfigMap sidecar) | OIDC, 운영자 그룹 매핑 | `developer-viewer` 를 연 팀의 팀 폴더 권한 (6단계) |
| GitHub | 없음 | 없음. App 생성·저장소별 설치는 사람이 GitHub 화면에서, App 자격 증명의 OpenBao 이관은 Ansible (ADR 0022) | 저장소 연결 확인, 보호 브랜치 확인, deploy key 등록, GitOps 앱 디렉토리 PR |

**규칙** [제안]

| 규칙 | 내용 |
|---|---|
| 오브젝트 소유자는 하나 | 시스템 수준은 Ansible, 팀 수준은 프로비저너. **오브젝트 종류**로 나누고, 둘이 같은 오브젝트를 고치지 않는다 |
| 멱등 | 모든 설정 작업은 재실행해도 결과가 같아야 한다. 실패 후 재시도와 재해 복구의 전제다 |
| 관리 표식 | 프로비저너가 만든 오브젝트는 이름 규칙이나 설명 필드에 `telos-managed`, 팀, 요청 ID를 남긴다 |
| 원하는 상태의 원본 | 도구 안 상태를 원본으로 두지 않는다. 원하는 상태는 Git(`telos-gitops`) 또는 포털 DB에 있고, 도구를 다시 설치해도 재생성할 수 있어야 한다 |
| 자격 증명 | 도구가 돌려준 토큰은 받는 즉시 OpenBao에 저장한다. Git, 로그, 포털 DB에 남기지 않는다 |
| 드리프트 | 프로비저너가 주기적으로 원하는 상태와 도구 실제 상태를 대조하고, 차이를 감사 기록과 알림으로 남긴다. 자동 복구 여부는 오브젝트 종류별로 정한다 |

- **5단계 전 (2~4단계)**: 프로비저너가 없으므로 팀 단위 설정(예: 3단계 샘플 앱의 Harbor 프로젝트·robot)은 Ansible 역할로 임시 처리한다. 이 역할은 디렉토리와 이름에 "팀 단위"를 표시하고, 5단계에서 프로비저너가 넘겨받은 뒤 삭제한다(§7.1).
- 프로비저너는 포털 백엔드 모듈로 시작한다. 포털 장애 중에는 신규 팀 설정과 드리프트 대조가 멈추지만, 이미 만들어진 도구 상태와 배포 경로는 영향이 없다(§3.11.1). 대조 주기가 중요해지면 별도 컨트롤러로 분리한다. [제안]

#### 3.14.1 프로비저너 구현 (5-4)

5-4 는 임시 역할(`tenant_*`)이 하는 팀·앱 단위 설정을 프로비저너로 넘긴다. 신원과 GitHub 연결은 [ADR 0022](adr/0022-provisioner-machine-identity-and-github-app.md). [확정] (2026-11-23, P0~P7 로컬 실측)

| 항목 | 내용 |
|---|---|
| 형태 | `telos-portal`(Kotlin, Spring Boot 4.1, 헥사고날, ADR 0018)의 도메인 모듈. 도메인은 도구 이름을 모르고 역할별 OutPort(`ContainerRegistryOutPort`, `IdentityOutPort`, `SecretsOutPort`, `ScmVendorOutPort`, `GitRepositoryOutPort`, 클러스터 Port) 뒤에 구현체 어댑터를 둔다 |
| 실행 | 5-4 는 운영자 Mac 에서 로컬 실행. 관리 API 는 `127.0.0.1` 전용, 인증 없음. 도구는 port-forward 로 붙는다. Management 배포와 OIDC 는 5-5 |
| 원하는 상태 | 테넌트는 `telos-gitops/tenants/<tenant>.yaml`, 앱은 테넌트 GitOps 저장소 `apps/<app>/app.yaml`(소스 저장소 주소 `source.repo`). 프로비저너가 JGit 으로 원격 `main` 을 읽는다. 포털 DB 는 두지 않는다 |
| 대조 | 모든 작업은 "현재 상태 조회 → 차이 계산 → 적용" 이다. 드라이런(차이만 보고)을 기본 제공하고, 같은 요청을 다시 보내면 변경 0 이다. 결과는 단계별 `created`, `updated`, `unchanged`, `skipped(사유)` |
| 실패 | 단계가 실패하면 그 테넌트·앱의 다음 단계로 가지 않는다. 이미 적용한 것은 되돌리지 않고 다음 대조가 이어서 맞춘다. 전체 대조에서 한 테넌트가 실패해도 나머지는 계속한다 |
| 삭제 | 5-4 는 지우지 않는다. 원하는 상태에서 빠진 테넌트·앱은 `orphan` 으로 보고만 한다 |
| 관리 표식 | Kubernetes 라벨 `telos.io/managed-by: telos-provisioner`, Harbor·Keycloak 설명 필드 `telos-managed tenant=<id>` |
| 넘겨받기 | 임시 역할이 만든 오브젝트(`telos.io/managed-by: ansible-tenant-temporary`)는 지우지 않는다. 내용이 같으면 표식만 바꾸고, 다르면 원하는 상태로 덮어써 `updated` 로 보고한다. KV 경로, Secret 이름, ExternalSecret 이름은 Jenkins·Argo CD·Kyverno 가 참조하므로 그대로 둔다. deploy key 는 KV 의 기존 개인키를 쓰고 공개키 등록만 확인한다(같은 저장소에 키가 둘 생기지 않게) |
| 비밀값 | 도구가 준 비밀값(robot secret, 새 deploy key 개인키)은 받는 즉시 OpenBao 에 쓴다. 응답·로그·예외 메시지에 넣지 않는다 |
| 보호 이름 | 테넌트 ID `platform` 은 플랫폼 예약이다(사용자가 등록할 수 없다). 다만 `tenants/platform.yaml` 이 있는 테넌트라 프로비저너가 다른 테넌트와 같이 대조한다. 시스템 오브젝트(Harbor `telos-charts`, Keycloak 운영자 그룹, Management 의 ESO 정책·역할)는 건드리지 않고, 도구 권한으로도 막는다 |

**오브젝트 소유 이동**

| 오브젝트 | 2~4단계 (임시) | 5-4 이후 |
|---|---|---|
| Harbor 테넌트 프로젝트, push 때 취약점 스캔(`auto_scan`, ADR 0029), 태그 불변 규칙, robot `ci-push`·`pull`, 운영자 그룹 멤버 | `tenant_registry_harbor` (`harbor-admin`) | 프로비저너 (Harbor 프로비저너 계정) |
| 빌드 네임스페이스 ConfigMap `telos-build-sources` | `tenant_registry_harbor`, `tenant_gitops_github` | 프로비저너. 네임스페이스는 계속 GitOps(ApplicationSet `build-namespaces`)가 만든다. 없으면 `BUILD_NAMESPACE_NOT_READY` |
| 앱 네임스페이스와 그 안의 RoleBinding, ResourceQuota, LimitRange, NetworkPolicy, ExternalSecret `telos-registry-pull` | `tenant_app_namespaces` (로컬 kubeconfig) | 프로비저너 (클러스터별 SA, 2026-11-23 결정). 앱 목록이 테넌트 저장소 `app.yaml` 에 있고 프로비저너가 이미 읽는다. SA 의 쓰기 범위는 ValidatingAdmissionPolicy `telos-provisioner-scope` 로 `app-*`·`telos-build-*` 네임스페이스와 이름·키에 한정한다(D5, Kyverno 웹훅 대신 내장 정책). GitOps(ApplicationSet git 생성기) 안은 Argo CD 가 테넌트 저장소를 읽는 범위와 차트 작업이 늘어 택하지 않았다 |
| GitOps 저장소 deploy key 2개, 소스 저장소 읽기 key, 해당 KV·ExternalSecret | `tenant_gitops_github`, `tenant_scm_github` (사용자 `gh` 토큰) | 프로비저너 (GitHub App). 소스 저장소 읽기 key 는 ExternalSecret 으로 꺼내지 않는다(아래 Jenkins 행) |
| Keycloak 팀 그룹 `tenant-<id>` | 없음 | 프로비저너 (D1) |
| OpenBao 테넌트 서명 키 `cosign-<tenant>`, 테넌트 정책, 테넌트 ESO JWT role | `secrets_openbao_baseline` 의 테넌트 루프 | 프로비저너 (D3). 정책은 고정 템플릿으로만 만든다 |
| 대상 클러스터 테넌트 오브젝트: ClusterSecretStore `openbao-<tenant>`, `telos-kyverno/registry-pull-<tenant>`, 서명 검증 `telos-verify-<tenant>`, SBOM 검증 `telos-sbom-<tenant>`, 인증서 `public-<tenant>-tls`, `public` Gateway 리스너 `tenant-<tenant>` | `target_platform_addons` 의 테넌트 루프 | 프로비저너 (2026-11-23 결정 A안). 서명 키를 만든 다음 단계(`TARGET_CLUSTER`)에서 공개키를 넣는다. Gateway 는 리스너마다 필드 관리자를 나눈다(`telos-provisioner-tenant-<tenant>`). 같은 관리자로 다른 리스너를 보내면 server-side apply 가 앞 리스너를 지운다(2026-11-23 실측). 대상 클러스터 승인 정책이 이름·대상·모양(ClusterPolicy 는 verifyImages 규칙만)을 막는다. Ansible 은 리스너가 없는 Gateway 를 만들지 않는다 |
| 운영자 팀 그룹 소속 (`operators.yaml` 의 `teams`) | `identity_keycloak_baseline` (그룹이 있을 때만, 첫 bootstrap 에는 그룹이 없어 건너뜀) | 프로비저너 [확정] (2026-11-25). 원본은 `operators.yaml` 이고 Ansible 이 사용자 ID 로 바꿔 KV `platform/provisioner/operator-teams`(키 사용자 ID, 값 테넌트 ID 목록)에 둔다. `IDENTITY` 단계가 그룹을 확인·생성한 뒤 소속을 멱등으로 넣는다(빼지 않는다). 프로비저너 신원은 사용자·구성원 조회가 403 이라(Users view 없음, 2026-11-25 실측) 현재 소속을 읽지 않고, 그룹을 새로 만들 때만 변경으로 보고한다 (라이브 미검증) |
| Management 포털 서명 검증 `telos-verify-portal` 의 공개키(`spec.attestors`) | telos-gitops `clusters/<mgmt>/portal` (공개키를 글자 그대로) | 프로비저너 [확정] (2026-11-25, ADR 0027). 정책 본문은 GitOps 에 남고 공개키는 자리표시(맞는 개인키 없음, fail-closed)다. 플랫폼 테넌트 `TARGET_CLUSTER` 단계가 `cosign-platform` 공개키로 attestors 만 server-side apply 하고, Argo CD 는 `ignoreDifferences` + `RespectIgnoreDifferences` 로 덮지 않는다 (라이브 미검증) |
| Argo CD 감시 네임스페이스 목록 (클러스터 Secret `cluster-<id>` 의 `namespaces`) | Ansible 이 테넌트 저장소 작업 사본의 `app.yaml` 을 읽어 `kv/clusters/<id>/argocd` 에 토큰과 함께 | 프로비저너 (2026-11-23 결정). 목록만 `kv/clusters/<id>/argocd-namespaces` 로 나누고 프로비저너는 그 경로만 쓴다(토큰 경로 거부). 앱 네임스페이스를 만들 때 더하기만 한다. ExternalSecret `cluster-<id>` 가 두 경로를 합치고 1분마다 갱신한다. Ansible 은 경로가 없을 때 초기값만 넣는다 |
| Jenkins 테넌트 cloud, 폴더 | `telos-gitops` Jenkins values 에 손으로 | `telos-build-namespace` 차트가 JCasC 조각 ConfigMap `telos-jenkins/jenkins-casc-<tenant>` 을 만들고 config-reload sidecar 가 읽는다 (Git, D4) |
| Jenkins 앱 Job(multibranch `<tenant>/<app>`)과 소스 저장소 읽기 자격 증명 | Jenkins values 의 Job DSL 과 시스템 범위 자격 증명(Secret 마운트) | 프로비저너 (2026-11-23 결정). 앱마다 JCasC 조각 ConfigMap `jenkins-casc-<tenant>-app-<app>`. Job DSL 이 Controller 신원(OpenBao 역할 `jenkins-scm`)으로 KV 의 deploy key 를 읽어 그 Job 범위 자격 증명으로 둔다(다른 Job·폴더에서 보이지 않고, 새 앱마다 Jenkins 재시작이 없다). Job DSL 은 SYSTEM 권한으로 돌므로 `source.repo` 는 `git@github.com:<owner>/<repo>.git` 형식만 받는다 (`SOURCE_REPOSITORY_INVALID`) |

**결정 (2026-11-20)**

| # | 항목 | 결정 | 근거 |
|---|---|---|---|
| D1 | Keycloak 팀 그룹 이름 | `tenant-<id>` | AppProject `tenant-<id>` 와 같은 모양, 운영자 그룹 `telos-*` 와 구분 |
| D2 | 앱 소스 저장소 주소의 원본 | `app.yaml` 의 `source.repo`. 프로비저너는 App 설치와 소유 테넌트를 확인한 뒤에만 연결한다 | 앱 추가에 플랫폼 PR 이 필요 없다 |
| D3 | OpenBao 테넌트 오브젝트 소유 | 프로비저너로 옮긴다 | 위 "팀 경로와 팀 정책" 규칙. 새 테넌트를 `make configure` 없이 등록한다 |
| D4 | Jenkins 테넌트 구성 | 테넌트별 JCasC 파일 자동 생성 | Git 선언 우선. 2026-11-20 임시 컨테이너 실측: 파일 여러 개의 `jenkins.clouds`, Job DSL `jobs`, 시스템 자격 증명이 합쳐진다. 파일을 빼면 cloud·시스템 자격 증명은 사라지지만 Job DSL 폴더·폴더 자격 증명은 남는다. Job DSL 오류 메시지에 인자 값이 찍히므로 개인키는 스크립트 본문이 아니라 마운트된 Secret 파일에서 읽는다 |

**머신 신원 (P2, 2026-11-23 실측)**

도구마다 프로비저너 전용 계정을 Ansible 기반 설정이 만들고, 자격 증명은 `kv/platform/provisioner/<역할>` 에 둔다. 권한은 "할 일 허용, 시스템 오브젝트 거부" 를 실측으로 확인했다(`make verify-provisioner-identity`, P2 PASS 47, P7 권한 확장 뒤 PASS 63). 막을 이름 목록은 Ansible 이 자기가 만드는 이름에서 만든다.

| 도구 | 신원 | 클러스터 안 (Management 배포, ADR 0033, 2026-11-28 nhncloud 실측) | 허용 | 막는 것 (실측 거부) | 남는 위험 |
|---|---|---|---|---|---|
| OpenBao | AppRole `telos-provisioner` (secret_id 래핑 15분 1회, 토큰 1시간·최대 8시간. 발급은 운영자 세션, 없으면 기반 설정 토큰 `telos-bootstrap`, ADR 0028) | JWT 역할 `telos-provisioner`(`auth/jwt-telos-<mgmt>`, `bound_subject` 는 SA `app-platform-portal-provisioner/portal-provisioner`, audience `openbao`). 같은 정책 `telos-provisioner`, 토큰 10분·갱신 최대 1시간 | `kv/tenants/*` 쓰기, `kv/platform/provisioner/*` 읽기, `transit/keys/cosign-*` 생성과 공개키 조회, 대상 클러스터 `eso-telos-<cluster>-<tenant>` 정책과 `eso-<tenant>` JWT 역할 | Management 의 ESO 정책·역할(플랫폼 소비자), 대상 클러스터 Kyverno 정책·역할, break-glass, 서명·키 내보내기, 자기 정책, secret_id 발급 | 테넌트 정책 내용은 OpenBao 가 제한하지 못한다(고정 템플릿, 감사) |
| Harbor | 시스템 robot `robot$telos-provisioner` | 같은 계정 (KV `platform/provisioner/*` 를 JWT 토큰으로 읽는다) | 프로젝트 생성·조회, 메타데이터, 불변 규칙 생성, 프로젝트 robot 생성·삭제, 멤버 추가·변경, `repository:push/pull` | 프로젝트 삭제, 시스템 robot, GC, 불변 규칙 끄기·삭제(`telos-charts` 보호), 멤버 삭제 | 전체 프로젝트 범위라 `telos-charts` 에도 push·멤버 추가가 된다. 생성하는 robot 권한이 생성자 권한 안이어야 해서 push/pull 을 뺄 수 없다 |
| Keycloak | client `telos-provisioner` (서비스 계정만, `kc-admin-api` 스코프, realm-management 역할 없음, FGAP v2) | 같은 계정 | 그룹 `view`·`manage`·`manage-membership`, 사용자 그룹 소속 관리 | 운영자 그룹(`telos-operators`, `telos-viewers`)은 NEGATIVE 정책으로 모든 scope 거부(목록에도 안 보임), 사용자 생성·속성 변경·비밀번호 재설정, client 목록 | 새 시스템 그룹을 거부 목록 밖에 만들면 프로비저너가 관리한다(목록은 `identity_keycloak_baseline_groups` 에서 만든다). 구성원 목록을 읽지 못해 5-4 는 구성원 대조를 하지 않는다 |
| Kubernetes | 클러스터마다 SA `telos-portal/telos-provisioner`, 최소 ClusterRole, ValidatingAdmissionPolicy `telos-provisioner-scope` (API 서버 내장, `failurePolicy: Fail`, 이 SA 요청에만 적용) | Management: Pod SA `portal-provisioner` 를 같은 ClusterRole(바인딩 `telos-provisioner-in-cluster`)과 같은 정책(username 조건에 추가)에, 그 밖에 `tokenreviews create` 만. 대상: KV `platform/provisioner/clusters/<id>` 의 kubeconfig(대상 클러스터 SA `telos-portal/telos-provisioner` 30일 토큰, `make configure` 가 20일마다 회전). 빌드 CA 번들은 KV `platform/provisioner/ca-bundle`(필드 `pem`, 로컬 `ca-cert-file` 과 같은 PEM). 적용 잠금 Lease 권한은 GitOps(Lease 네임스페이스의 Role·RoleBinding `telos-provisioner-lease`, 두 SA) | Management: `telos-build-*` 의 `telos-build-sources` ConfigMap, `telos-argocd/repo-gitops-<tenant>`(그 테넌트 argocd-read 키) ExternalSecret, `telos-jenkins/jenkins-casc-<tenant>-app-<app>` ConfigMap(키 `telos-<tenant>-10-app-<app>.yaml` 하나, 라벨 `jenkins-jenkins-config`), 있는 ImageValidatingPolicy `telos-verify-portal` 의 attestors(cosign 인라인 공개키 하나, 다른 spec·라벨 변경과 생성 거부, ADR 0027). 대상: `app-<tenant>-*` Namespace(라벨 일치)와 그 안의 Quota·LimitRange·NetworkPolicy·RoleBinding(`telos-argocd-app-deployer` 만 bind)·ExternalSecret(`openbao-<tenant>` 와 그 테넌트 키), ClusterSecretStore `openbao-<tenant>`(역할·서버·조건 고정), `telos-kyverno/registry-pull-<tenant>`, ImageValidatingPolicy `telos-sbom-<tenant>`, ClusterPolicy `telos-verify-<tenant>`(verifyImages 규칙만), Certificate `public-<tenant>-tls`(dnsNames 고정), Gateway `public` 의 `tenant-<tenant>` 리스너(다른 리스너 변경 거부) (P7) | Secret 조회, 삭제, 다른 네임스페이스 쓰기, `find`·generator·다른 대상 Secret 이름을 쓰는 ExternalSecret, 다른 키·다른 테넌트 스토어, `cluster-admin` 바인딩 | 로컬 실행은 운영자가 발급한 8시간 SA 토큰 |

- Kyverno 웹훅 대신 내장 ValidatingAdmissionPolicy 로 둔 이유: ConfigMap·Namespace 같은 흔한 리소스에 `failurePolicy: Fail` 웹훅을 걸면 Kyverno 장애가 클러스터 전체 쓰기를 막는다. 내장 정책은 API 서버 안에서 평가한다.
- 로컬 실행 준비는 `make provisioner-login` 이다. 운영자 세션으로 래핑 secret_id 와 프로비저너 전용 kubeconfig(SA 토큰, 0600)를 `$TELOS_STATE_DIR/provisioner/` 에 만든다.
- 클러스터 안 실행(ADR 0033): 쓰기 범위 정책은 username 으로 대상을 고르므로, 프로비저너 ClusterRole 을 받는 주체는 모두 정책 조건에 있어야 한다(없으면 fail-open). Ansible 은 조건을 먼저 넓히고 바인딩을 뒤에 만든다. Lease 네임스페이스와 Lease 권한은 GitOps 소유이고, 쓰기 범위 정책은 leases 를 대상으로 하지 않는다. BFF 의 내부 호출 주소는 `http://portal-provisioner.app-platform-portal-provisioner.svc.cluster.local:80` 이다. 대조군은 `make verify-provisioner-identity` 의 "클러스터 안 신원" 절이다(가장으로 범위 밖 쓰기 거부, SA 가 있으면 JWT 로그인·범위 밖 KV 거부) [확정] (2026-11-28 nhncloud 실측, `verify-provisioner-identity` PASS 109)
- 테넌트·앱 추가에 Git 변경이 필요한 부분은 `tenants/<id>.yaml` 과 테넌트 저장소 `apps/<app>/` 뿐이다. 5-4 에서는 사람이 PR 로 했다. 앱 연결 PR 은 5-5 포털(§3.11.3 저장소 연결), 테넌트 파일 PR 은 포털 팀 등록(§3.11.3, ADR 0032)이 만든다. Jenkins values 에는 테넌트 cloud·폴더·앱 Job 을 손으로 넣지 않는다.
- 대조 단계 순서: 테넌트(신원 `IDENTITY`, 레지스트리 `CONTAINER_REGISTRY`, 비밀값 `SECRETS`, 대상 클러스터 `TARGET_CLUSTER`, 빌드 네임스페이스 설정 `BUILD_NAMESPACE`, GitOps 저장소 `GITOPS_REPOSITORY`), 앱(소스 저장소, CI 파이프라인 `CI_PIPELINE`, 앱 네임스페이스). 순서는 `ReconcileTenantUseCase` 가 원본이다(2026-11-28 코드와 맞춤). 새 테넌트 등록 순서는 `tenants/<id>.yaml` 병합(포털 팀 등록 PR 또는 사람) → ApplicationSet 이 빌드 네임스페이스와 `jenkins-casc-<id>` 를 만든다 → (GitOps 저장소를 쓰면) 사람이 저장소를 만들고 App 2개를 설치한다 → `make provision TARGET=tenants/<id> DRY_RUN=false` (2026-11-28 nhncloud `team-gopher` 실측: 포털 등록 PR 경로로 6단계 생성, 다시 실행 변경 0). 새 환경(재구축 포함)은 `make bootstrap`(끝에 표준 앱 차트를 telos-gitops 이력의 모든 버전으로 게시) → `make provision DRY_RUN=false`(적용 성공 뒤 `values-image.yaml` 의 digest 가 레지스트리에 없는 앱만 첫 main 빌드, 포털 도구 계정 `robot$telos-portal-read`·`telos-portal-ci-run`) 두 명령이다 [확정] (2026-11-25, 새 환경 두 명령은 라이브 미검증).
- 오류 코드: `TENANT_NOT_FOUND`, `APP_OWNER_MISMATCH`, `BUILD_NAMESPACE_NOT_READY`, `CI_ENGINE_NOT_READY`(테넌트 JCasC 조각이 아직 없다), `SCM_APP_NOT_INSTALLED`, `SOURCE_REPOSITORY_INVALID`, `BRANCH_NOT_PROTECTED`.
- 로컬 실증 (2026-11-23, 시험 테넌트 `team-prove`, `make verify-provisioner` PASS 29): 프로비저너만으로 등록(Git 은 사람), 두 번째 실행 변경 0, 빌드·서명·게시·Argo CD 동기화 뒤 `/version` 의 커밋 일치, 다른 테넌트 KV·스토어·이미지 거부와 Jenkins cloud·자격 증명 범위 대조군. 회귀 `make configure` 변경 0, `verify-tenancy` PASS 28, `verify-stage3`·`verify-stage4` PASS 27.

### 3.15 네임스페이스 규칙과 멀티테넌시

플랫폼은 여러 팀(테넌트)이 함께 쓴다. 테넌트는 Keycloak 그룹 하나에 대응하고, **모든 영역에서 같은 테넌트 ID로 격리**한다. 근거는 [ADR 0008](adr/0008-tenant-isolation-and-namespace-convention.md). [제안]

#### 3.15.1 네임스페이스 규칙 [확정]

| 구분 | 이름 | 예 |
|---|---|---|
| 플랫폼 공용 도구 | `telos-<도구 또는 역할>` | `telos-argocd`, `telos-jenkins`, `telos-nexus`, `telos-identity`, `telos-secrets`, `telos-observability`, `telos-portal` |
| 테넌트별 플랫폼 영역 | `telos-<역할>-<tenant>` | `telos-build-platform`, `telos-build-team-order` |
| 사용자 앱 (대상 클러스터) | `app-<tenant>-<app>` | `app-team-order-order-api` |

- 접두사 `telos-` 는 공유 클러스터(사내 NKS 등)에서 다른 팀 리소스와 구분하고, Kyverno·NetworkPolicy 규칙을 이름 패턴으로 걸 수 있게 한다.
- 모든 플랫폼·테넌트 네임스페이스에 `telos.io/tenant`, `telos.io/purpose` 라벨을 단다. 정책은 이름보다 라벨로 고른다.
- 테넌트 ID는 RFC 1123 라벨이고 바꾸지 않는다. 플랫폼 자신의 검증·운영 작업은 테넌트 `platform` 으로 둔다.

#### 3.15.2 영역별 테넌트 격리

| 영역 | 격리 단위 | 소유 (ADR 0007) |
|---|---|---|
| IAM | Keycloak 그룹 = 테넌트, 정책 리소스 `trn:telos:*:<tenant>:*` (§3.13.4) | 정책은 `iam/` PR |
| 빌드 | 테넌트별 빌드 네임스페이스 `telos-build-<tenant>`, Jenkins 폴더·자격 증명 범위, Kubernetes cloud(동시 빌드 한도, ResourceQuota)를 테넌트마다 | 네임스페이스·쿼터·폴더·cloud 는 GitOps(`telos-build-namespace` 차트의 JCasC 조각), 앱 Job 과 Job 범위 자격 증명은 프로비저너 (§3.14.1) |
| 빌드 네트워크 | 테넌트 빌드 네임스페이스끼리 통신 차단. 공용 도구(Jenkins Controller, 패키지 저장소)로 가는 경로만 연다 | GitOps |
| 컨테이너 레지스트리 | 레지스트리 프로젝트와 push·pull 계정을 테넌트마다 | 프로비저너 |
| 패키지 저장소 | 테넌트 hosted 저장소와 배포 계정. 프록시 저장소는 공용 | 프로비저너 (공용 프록시는 Ansible) |
| GitOps | 테넌트 AppProject, `clusters/<CLUSTER_ID>/apps/<tenant>/` 경로, CODEOWNERS | GitOps PR |
| 대상 클러스터 | `app-<tenant>-*` 네임스페이스, 테넌트 Role, ResourceQuota·LimitRange, 테넌트 스토어·pull 자격 증명·서명 검증 정책·Gateway 리스너 | 프로비저너 (`app.yaml` 의 환경 목록으로 만든다, §3.14.1) |
| 비밀값 | OpenBao `kv/tenants/<tenant>/...` 와 테넌트 정책 | 프로비저너 |
| 관측 | `telos.io/tenant` 라벨로 범위를 좁혀 포털이 조회 (Grafana 개발자 조회는 `developer-viewer` 를 연 팀만, §3.13.8) | 포털 |
| 캐시 | 테넌트·저장소·신뢰 수준별 쓰기 범위 (§6.3) | 빌드 설정 |

- 테넌트 목록의 원본은 `telos-gitops/tenants/<tenant>.yaml` 이다. 프로비저너와 GitOps 생성 PR 은 이 파일을 읽는다. 형식은 `telos-gitops/schemas/tenant.schema.json` 이 원본이고 저장소 CI·`make lint`·포털 등록이 같은 스키마로 검사한다. [제안]
- 빌드 격리 구현: 테넌트마다 Jenkins Kubernetes cloud `build-<tenant>` 를 두고 `usageRestricted` 와 폴더 허용 목록(`kubernetesFolderProperty`)으로 테넌트 폴더가 자기 cloud 만 쓰게 한다. CI 엔진 계정의 Pod 관리 권한은 테넌트 빌드 네임스페이스 차트가 그 네임스페이스에만 준다.
- 로컬 실증 (2026-11-16, 테넌트 `platform`·`team-sample`, `make verify-tenancy` 23/23): 테넌트 빌드 네임스페이스끼리 양방향 차단, 빌드 밖에서 들어오는 연결과 빌드에서 사설 대역으로 나가는 연결 차단(대조군 열림), 쿼터 초과 거부와 기본 자원값 적용, 테넌트 Job 은 자기 네임스페이스에서만 Agent 생성, 다른 테넌트 cloud 사용은 `Not authorized to use Kubernetes cloud` 로 거부.
- 5-4 부터 테넌트 추가는 `tenants/<id>.yaml` 하나로 시작한다. Jenkins cloud·폴더는 빌드 네임스페이스 차트가, 나머지 팀·앱 단위 설정은 `make provision` 이 만든다. `make verify-tenancy` 는 `jenkins-casc-<id>` 를 읽어 어긋남을 잡는다. 레지스트리·비밀값·대상 클러스터 격리는 `make verify-provisioner` 가 대조군과 함께 확인한다 (2026-11-23, team-prove).
- 테넌트 범위는 **단일 조직**이다 [확정] ([ADR 0019](adr/0019-single-organization-tenancy.md)). 위 표(공유 Controller, 공유 빌드 노드, 포털 도구 계정 공유) 수준의 격리로 충분하다고 본다. 여러 조직으로 바꿀 여지를 두기 위해 `tenants/<tenant>.yaml` 스키마에 `scm.org`(테넌트 Git 조직), `ci.controller`(기본 `shared`)를 선택 필드로 두고 코드·설정에 단일 조직을 하드코딩하지 않는다. 지금 이 두 필드를 읽는 곳은 없다(2026-11-28 확인). 외부 조직이 들어오면 Controller·빌드 노드·포털 도구 계정·GitHub 설치·Keycloak realm 을 조직 단위로 나누는 안을 다시 본다.

### 3.16 역할(capability)과 구현체(provider)

SonarQube, Nexus 같은 도구는 계속 추가되거나 바뀔 수 있다. 플랫폼의 다른 부분이 **도구 이름이 아니라 역할에 의존**하게 해서, 도구를 바꿔도 정책·파이프라인·포털 화면이 바뀌지 않게 한다. 근거는 [ADR 0009](adr/0009-capability-provider-model.md). [제안]

#### 3.16.1 역할 카탈로그

| 역할 | 현재 구현체 | 상태 | 소비자 |
|---|---|---|---|
| `source-control` | GitHub (GitLab, Gitea 후보) | 사용 중 | 앱 소스 저장소. CI 체크아웃, 커밋 이벤트, 포털 저장소 연결 |
| `gitops-repository` | GitHub (GitLab, Gitea 후보) | 사용 중 | 플랫폼·테넌트 GitOps 저장소. Argo CD 읽기, CI 봇 쓰기, 승격 PR |
| `gitops-cd` | Argo CD | 사용 중 | 포털, 배포 기록 |
| `ci-engine` | Jenkins | 사용 중 | 포털(빌드), Shared Library |
| `container-registry` | Harbor (`in-cluster`, 대상 환경은 `external` 후보) | 3단계 | 빌드 게시, 대상 클러스터 pull, Kyverno |
| `package-repository` | Nexus (후보, 대상 환경은 `external` 후보) | 선택 | 빌드 의존성 해석, 라이브러리 게시 |
| `code-quality` | SonarQube (후보) | 선택 | 빌드 품질 게이트, 포털 요약 |
| `identity` | Keycloak | 5단계 | 전체 |
| `secrets` | OpenBao + ESO | 5단계 | 전체 |
| `policy` | Kyverno (클러스터), 포털 평가기 (사용자 인가) | 5단계 | 대상 클러스터, 포털 |
| `observability` | Prometheus·Alertmanager, Loki, Grafana, Alloy, Tempo (provider `lgtm`, ADR 0029·0030) | 6단계 (1차는 nhncloud 에 구현, 2차 OTLP·Tempo·알림 진행 중) | 운영자, 포털 |
| `ingress-gateway` | Envoy Gateway (Gateway API) | 3단계 | 포털·사용자 앱·운영 도구 노출 (§6.1.1) |
| `dns` | 로컬: host-alias·엣지, `nhncloud`: NHN Cloud DNS Plus (`dnsplus-sync.py`) | 대상 프로필 [제안] | 외부 이름 해석. 레코드 원본은 프로필 선언 파일 |
| `certificate-issuer` | cert-manager. 로컬: 프로필 CA, `nhncloud`: ACME + DNS Plus DNS-01 솔버 (ADR 0025) | 대상 프로필 [제안] | Gateway 리스너 인증서 (§6.1.1) |

역할과 구현체의 선택은 프로필마다 `profiles/<프로필>/capabilities.yaml` 에 둔다. 켜지 않은 선택 역할은 설치·설정·네트워크 경로가 모두 생기지 않는다.

```yaml
# profiles/local/capabilities.yaml (예시)
capabilities:
  gitops-cd:          { provider: argocd,    enabled: true }
  ci-engine:          { provider: jenkins,   enabled: true }
  container-registry: { provider: harbor,    enabled: false }   # 3단계에서 켬
  package-repository: { provider: nexus,     enabled: false }   # 메모리 때문에 로컬 기본 끔
  code-quality:       { provider: sonarqube, enabled: false }
```

#### 3.16.2 역할마다 고정하는 계약

도구를 바꿀 때 아래 계약이 그대로면 나머지는 바뀌지 않는다.

| 계약 | 내용 | 도구를 바꿀 때 고치는 곳 |
|---|---|---|
| IAM 액션 | 역할 이름으로 쓴다: `artifact:Read`·`artifact:Publish`, `quality:Read`, `registry:Read` 등 (§3.13.4) | 없음 |
| 빌드 소비 방식 | 파이프라인은 도구 주소·명령을 직접 쓰지 않는다. 빌드 네임스페이스에 주입되는 설정(`telos-build-sources` ConfigMap: Maven `settings.xml`, `.npmrc`, `pip.conf`, 품질 서버 주소)과 Shared Library 단계(`telosBuild()`, `telosQualityGate()`, `telosPublish()`)만 쓴다 | 설정 ConfigMap, Shared Library 구현 |
| 포털·프로비저너 | 역할별 어댑터 인터페이스(예: `PackageRepository.createTenantRepo()`, `CodeQuality.getGateStatus()`) 뒤에 구현체 어댑터를 둔다 | 어댑터 하나 |
| 자격 증명 경로 | OpenBao `kv/platform/<역할>/...`, `kv/tenants/<tenant>/<역할>/...` (도구 이름을 경로에 쓰지 않는다) | 없음 |
| 네트워크 | 빌드 네임스페이스에서 역할 서비스로 가는 경로는 `telos.io/capability=<역할>` 라벨로 연다. `external` 배치는 프로필이 주는 주소 대역(ipBlock)으로 연다 | 새 네임스페이스에 라벨만, 또는 프로필 값 |
| 배치 | `capabilities.yaml` 의 `placement: in-cluster \| external`. `external` 이면 Argo CD 설치를 건너뛰고 기반 설정·테넌트 설정은 같은 API 로 한다. 상태 저장 도구(레지스트리, 패키지 저장소)는 대상 환경에서 클러스터 밖 VM(HA) 배치를 염두에 둔다 | 프로필 값 |

#### 3.16.3 도구 추가·교체 절차

새 구현체는 아래를 모두 채워야 들어온다. 하나라도 빠지면 추가하지 않는다. [제안]

1. 역할 결정: 기존 역할의 구현체인지, 새 역할인지. 새 역할이면 이 표와 IAM 액션을 먼저 정의한다.
2. ADR: 선택 이유, 라이선스·에디션 제약, 대안.
3. 설치: `telos-<도구>` 네임스페이스, `telos-gitops/clusters/mgmt/<도구>/` Application(Helm, 차트 출처·버전 고정), AppProject 목적지 추가, 프로필 `capabilities.yaml`.
4. 기반 설정: Ansible 역할 `<역할>_<도구>_baseline` (ADR 0007).
5. 테넌트 설정: 프로비저너 어댑터, 원하는 상태 형식, 드리프트 대조.
6. 빌드 연결: `telos-build-sources` 생성 규칙, NetworkPolicy 라벨, Shared Library 단계.
7. 운영: 메모리 예산(프로필별), 백업 대상(§6.2), 관측 지표, SSO 가능 여부(불가하면 break-glass 경로).
8. 검증: 해당 단계 `verify-*` 에 시험 추가.

교체는 같은 역할에 새 구현체를 나란히 올리고(`capabilities.yaml` 에서 테넌트 단위로 전환), 이전 구현체의 테넌트 데이터를 옮긴 뒤 제거한다.

#### 3.16.4 소스·GitOps 저장소 제공자

사용자 앱 소스와 GitOps 저장소는 GitHub 만이 아니라 GitLab, Gitea 일 수 있다. 앱 소스 저장소와 배포 정의(테넌트 GitOps 저장소, ADR 0012)를 분리해 두었으므로, 제공자는 저장소마다 따로 고를 수 있다(예: 소스는 사내 GitLab, GitOps 는 GitHub). [확정]

| 계약 | 제공자와 무관하게 고정하는 것 | 제공자마다 다른 것 (어댑터) |
|---|---|---|
| 저장소 주소 | Git URL(SSH·HTTPS). CI 는 일반 git SCM 으로 체크아웃하고, Argo CD 는 Git URL 로 읽는다 | |
| 읽기 자격 증명 | 저장소별 읽기 전용 자격 증명, OpenBao `kv/tenants/<tenant>/source-control/<app>` | 발급 수단: GitHub deploy key·GitHub App, GitLab deploy key·project access token, Gitea deploy key |
| 쓰기 자격 증명 (CI 봇) | 테넌트 GitOps 저장소 하나에만 쓰는 짧은 수명 토큰 | GitHub App 설치 토큰, GitLab project access token, Gitea 토큰 |
| 커밋 이벤트 | 포털이 받는 정규화된 이벤트(저장소, 브랜치, SHA, 작성자) | 웹훅 형식·서명 검증(GitHub HMAC, GitLab token 헤더, Gitea HMAC) |
| 변경 요청 | 승격·앱 추가는 "변경 요청"(PR/MR) 하나 | GitHub PR, GitLab MR, Gitea PR API |
| 저장소 생성 | 테넌트 등록 시 저장소·보호 브랜치·코드 소유자 설정 | 각 제공자 API |

- Jenkins 는 제공자 전용 플러그인(github-branch-source 등)에 기대지 않는 일반 git SCM 을 기본으로 쓰고, 멀티브랜치·PR 빌드가 필요할 때만 제공자 플러그인을 어댑터로 쓴다.
- Argo CD 저장소 자격 증명은 제공자와 무관한 형식(SSH 키 또는 HTTPS 토큰)이다.

#### 3.16.5 선택 역할 메모

| 역할 | 후보 | 주의 |
|---|---|---|
| `package-repository` | Nexus Repository Community Edition | 무료판에 사용량 상한(구성요소 수, 하루 요청 수)이 있다. 수치는 공식 사용량 문서로 확인 [미결정]. 공식 Helm 차트(`nxrm-ha`)는 외부 PostgreSQL이 필요하고 무료판을 공식 지원하지 않는다. 대안: Gitea/Forgejo 패키지, Reposilite + Verdaccio 조합. JVM 메모리 2~3 GB 추정 |
| `code-quality` | SonarQube Community Build | PostgreSQL 필요, 메모리 2 GB 이상 추정. 브랜치·PR 분석 기능 범위는 에디션별로 확인 [미결정] |

컨테이너 이미지와 서명은 `container-registry`(Harbor)가 맡고, `package-repository` 는 언어 패키지만 맡는다. 같은 아티팩트를 두 저장소가 원본으로 갖지 않는다.

---

### 3.17 Beta·Prod 확장 설계 [제안, 구축 보류]

PoC·개인 프로젝트 단계라 Beta·Prod 클러스터를 확보하지 않는다 (2026-11-28 사용자 결정). 이 절은 클러스터를 확보했을 때 그대로 따라갈 아키텍처만 정해 둔다. 항목은 모두 [제안]이고, 구축을 시작할 때 이 절을 [확정]으로 바꾸고 되돌리기 어려운 선택(승인 규칙, 동기화 정책, 취약점 차단)은 ADR 로 남긴다. 그때까지 Beta·Prod 관련 시험·실측은 하지 않는다.

#### 3.17.1 구성

```mermaid
flowchart LR
    subgraph mgmt ["Management (mgmt-kr1)"]
        Argo["Argo CD"]
        Bao["OpenBao"]
        Portal["Telos 포털"]
        Obs["관측 (Prometheus, Loki, Tempo)"]
    end
    subgraph tenant ["테넌트 GitOps 저장소"]
        Main["main: apps/*/envs/alpha-kr1"]
        Protected["main: apps/*/envs/beta-kr1, prod-kr1 (PR 만)"]
    end
    Argo -->|"사설 주소, argocd-deployer 토큰"| Alpha["alpha-kr1 (development)"]
    Argo -->|"사설 주소, 24h 토큰"| Beta["beta-kr1 (staging)"]
    Argo -->|"사설 주소, 24h 토큰"| Prod["prod-kr1 (production)"]
    Main --> Argo
    Protected --> Argo
    Beta -->|"Alloy, ingest.ops"| Obs
    Prod -->|"Alloy, ingest.ops"| Obs
    Prod -->|"ESO (JWT auth)"| Bao
```

| 항목 | Alpha (현재) | Beta [제안] | Prod [제안] |
|---|---|---|---|
| CLUSTER_ID / `stage` / `environment` | `alpha-kr1` / `alpha` / `development` | `beta-kr1` / `beta` / `staging` | `prod-kr1` / `prod` / `production` |
| 클러스터 | NKS, 노드 1대 | NKS, 워커 2대 이상, 가용성 영역 2곳 | NKS, 워커 3대 이상, 가용성 영역 2곳 이상. 앱 레플리카 2 이상, PDB 필수 |
| NHN Cloud 프로젝트 | 팀 공용 프로젝트 (ADR 0024) | Alpha 와 같은 프로젝트 가능 | 별도 프로젝트(별도 VPC 와 쿼터). 팀 자원과 섞지 않는다 |
| K8s API 노출 | 공개 (운영자 Mac 도구 때문, N-D6) | 사설만. 운영자는 bastion 또는 VPN 경유 | 사설만. 출발지 제한, 운영자 접근은 §3.17.6 |
| Argo CD 등록 경로 | VPC 사설 주소 | 같음 (Prod 가 별도 VPC 면 피어링 또는 사설 엔드포인트) | 같음 |
| 등록 토큰 | 720h 수동 회전 | 24h 자동 회전(§3.3.3 6-1 목표)이 선행 조건 | 같음 |
| 플랫폼 애드온 | `make configure` (Ansible, Argo CD 밖) | 같음. 6-1 Alpha 애드온 드리프트 점검이 같은 방식으로 적용된다 | 같음 |
| 외부 노출 | 테넌트 리스너 Gateway, `apps.<domain>` 아래 이름과 와일드카드 인증서 | `beta.apps.<domain>` 아래 별도 이름 공간과 인증서 | 짧은 이름(`apps.<domain>`)을 Prod 에 주고 Alpha 를 `alpha.apps.<domain>` 으로 옮길지 구축 때 정한다 |

- 대상 클러스터는 상태가 없다. 앱 데이터 저장소(DB)는 플랫폼 범위 밖이고 앱 팀이 관리형 서비스를 쓴다. 대상 클러스터를 잃으면 새 클러스터를 만들고 등록·프로비저닝으로 되살린다 (§3.17.7).
- 대상 클러스터를 늘려도 Argo CD 는 Management 하나다(hub-spoke). Prod 격리가 더 필요해지면 §8.1 "클러스터마다 Argo CD" 대안을 다시 본다.

#### 3.17.2 Git 쓰기와 승격

```mermaid
sequenceDiagram
    participant Bot as "CI 봇 (GitHub App)"
    participant Repo as "테넌트 GitOps 저장소"
    participant Portal as "포털"
    participant RM as "release-manager"
    participant Appr as "승인자 (CODEOWNERS)"
    participant Argo as "Argo CD"
    Bot->>Repo: "alpha-kr1 values-image.yaml 직접 커밋"
    Argo->>Argo: "Alpha 동기화, 배포 정상 확인"
    RM->>Portal: "승격 요청 (deploy:Promote)"
    Portal->>Repo: "같은 digest 로 beta-kr1 values-image.yaml PR"
    Appr->>Repo: "승인, 병합"
    Argo->>Argo: "Beta 동기화"
    RM->>Portal: "Prod 승격 요청"
    Portal->>Repo: "prod-kr1 PR (Beta 에서 정상이었던 digest 만)"
    Appr->>Repo: "승인 2인, 병합 (동기화 창 안)"
    Argo->>Argo: "Prod 동기화"
```

- 승격은 다시 빌드하지 않고 같은 digest 를 옮긴다 (§4.2 7번). 포털은 앞 환경에서 "배포 정상"으로 기록된 digest 만 승격 후보로 보여 준다. Beta 를 건너뛴 Prod 승격은 허용하지 않는다.
- Alpha 는 봇이 `main` 에 직접 커밋하고 Beta·Prod 는 PR 만 연다 (§3.5 표). 같은 `main` 안에서 경로마다 쓰기 규칙을 나누는 수단은 아래 순서로 고른다.
  1. **1안**: GitHub 규칙 집합(ruleset). `main` 에 PR 필수를 걸고 CI 봇만 우회 목록에 둔다. 동시에 푸시 규칙의 파일 경로 제한으로 `apps/*/envs/beta-*/**`, `apps/*/envs/prod-*/**` 직접 푸시를 막는다. CODEOWNERS 가 이 경로의 승인자를 정한다. 저장소 요금제가 푸시 규칙을 지원하는지 먼저 확인한다 (라이브 미검증).
  2. **2안 (1안이 안 될 때)**: Beta·Prod Application 의 values 출처를 보호 브랜치 `release` 로 둔다. `release` 는 PR 병합만 받고 봇은 우회 목록에 없다. 환경 공통 `values.yaml` 이 두 브랜치에 나뉘는 비용이 있다.
  3. 어느 안이든 게시 라이브러리(`io.telos`)도 직접 커밋 경로를 `envs/alpha-*` 로 한정해 두 겹으로 막는다.
- 승인 규칙: Beta 는 팀 `release-manager` 1인, Prod 는 `release-manager` 1인과 플랫폼 운영자 1인. 작성자는 자기 PR 을 승인할 수 없다. 롤백 PR 도 같은 규칙이다(긴급 롤백은 §7.2 Runbook 의 break-glass 기록 뒤 운영자 1인).
- 포털 기능: 승격(`deploy:Promote`)과 승인 대기 표시는 백로그 §6.2 에 있다. 권한은 이미 정책에 있다(§3.13.4, Prod Allow 는 `release-manager` 이상).

#### 3.17.3 동기화 정책

| 환경 | automated | prune | selfHeal | 동기화 창 |
|---|---|---|---|---|
| Alpha | 켬 | 켬 | 켬 | 없음 |
| Beta | 켬 | 켬 | 켬 | 없음 |
| Prod | 켬 | 끔. 삭제는 운영자가 확인 뒤 수동 동기화 | 켬 | AppProject `syncWindows` 로 평일 업무 시간만 허용, 수동 동기화는 창 밖에서도 허용 |

- Prod 도 자동 동기화를 켠다. 승인은 PR 병합에서 이미 끝났고, 병합 뒤 사람이 한 번 더 누르는 단계는 감사 가치보다 배포 지연과 누락 위험이 크다고 본다.
- Prod prune 을 끄면 지운 리소스가 남는다. 남은 리소스는 Argo CD OutOfSync(prune 대기)로 보이고 관측 알림 규칙에 "Prod prune 대기 24시간 초과"를 둔다.

#### 3.17.4 공급망과 어드미션

- 서명·SBOM 검증 정책(Kyverno, §3.8)은 Alpha 와 같은 정책을 그대로 Enforce 로 건다. 테넌트 검증 오브젝트는 프로비저너가 클러스터마다 만든다.
- 취약점 차단: Harbor 의 프로젝트 단위 차단(`prevent_vul`)은 Alpha pull 까지 막으므로 쓰지 않는다. 대신 게시 단계가 Trivy 스캔 결과를 cosign 취약점 attestation 으로 붙이고, Beta·Prod 클러스터의 Kyverno 가 Critical 0 건을 요구한다. 차단 수치와 허용 목록 운영은 §8.2 행을 따른다.
- 승격 증명(선택): Prod 정책이 "Beta 에서 배포 정상" attestation(포털이 Transit 키로 서명)을 요구하면 Git 쓰기 규칙을 우회한 digest 도 어드미션에서 막힌다. 비용(포털 서명 키, 정책 한 벌)을 보고 구축 때 정한다.

#### 3.17.5 비밀값과 신원

- OpenBao 는 Management 하나를 그대로 쓴다. 클러스터마다 JWT auth 마운트(`auth/jwt-telos-beta-kr1`, `auth/jwt-telos-prod-kr1`)와 테넌트 스토어를 둔다 (§3.13.7).
- 테넌트 비밀값 경로를 환경으로 나눈다: `kv/tenants/<tenant>/<stage>/...`. Prod 경로 쓰기는 팀 `team-admin` 과 운영자만. Alpha·Beta 자격 증명으로 Prod 값을 읽을 수 없다.
- Prod 클러스터에서 Management 로 가는 연결은 OpenBao(`openbao.ops`)와 관측 수집(`ingest.ops`) 두 경로만 연다.

#### 3.17.6 운영자 접근

§3.13.6 "운영자 kubectl 직접 접근 규칙"을 Beta·Prod 등록의 선행 조건으로 둔다.

- 사람별 신원: NKS API 서버 OIDC(Keycloak issuer)를 쓸 수 있는지 먼저 확인한다 (라이브 미검증). 안 되면 OpenBao Kubernetes secrets engine 이 사람별 기한 있는 SA 토큰(조회 전용, 1시간)을 발급하는 방식으로 대신한다.
- 평상시 Prod 직접 접근은 조회 전용이다. 쓰기와 cluster-admin 은 break-glass 로만 받고 사용 기록이 알림으로 남는다(6-1 감사 로그 연결).
- 공유 관리자 kubeconfig 는 Prod 에서는 break-glass 금고(OpenBao `kv/platform/kubernetes/break-glass`)에만 둔다. 운영자 Mac 에 두지 않는다.

#### 3.17.7 가용성과 복구

| 항목 | Beta [제안] | Prod [제안] |
|---|---|---|
| RTO (대상 클러스터 전체 상실) | 8시간 | 4시간 |
| RPO (배포 정의) | 0 (Git) | 0 (Git) |
| RPO (Management 상태: OpenBao, PostgreSQL, Jenkins, Harbor) | 6-4 백업 주기를 따른다 | 같음. Prod 등록 전 6-4 복구 시험 통과가 선행 조건 |

- 대상 클러스터 복구는 새 클러스터(Terraform) → `make configure`(애드온) → 등록 → `make provision` → Argo CD 동기화 순서다. 클러스터 백업 도구(Velero 등)는 두지 않는다. 대상 클러스터에 Git 밖 상태가 없기 때문이다.
- Management 가 멈춰도 Prod 워크로드는 그대로 돈다(§6.6). 멈추는 것은 신규 배포와 승격뿐이다.
- 관측 저장은 Beta·Prod 를 확보할 때 블록 PV 에서 Object Storage 로 옮긴다(Loki·Tempo 저장소, 메트릭 장기 저장 Mimir 또는 Thanos, §6.5 저장 매체). 관측 데이터를 백업하지 않는 원칙은 그대로다.
- 수치는 실제 서비스 요구가 생기면 다시 정한다. 그 전에는 "HA 완료"로 표시하지 않는다(§6.6).

#### 3.17.8 구축 착수 순서 (클러스터 확보 뒤)

1. 이 절을 [확정]으로 바꾸고 ADR(승인 규칙, 동기화 정책, 취약점 차단) 작성.
2. 선행 조건 확인: 6-1 토큰 24h 자동 회전, 6-1 애드온 드리프트 점검, 6-4 복구 시험, 운영자 접근 규칙(§3.17.6).
3. Terraform 에 `beta-kr1`(그리고 `prod-kr1`) 추가, 인벤토리에 `stage`·`environment` 기입, `make lint` 로 포털 환경 목록 대조.
4. 테넌트 저장소 규칙 집합·CODEOWNERS(§3.17.2) 적용, 봇 직접 푸시 거부를 대조군과 함께 시험.
5. 포털 승격 기능(백로그 §6.2) 구현, 승격 → 승인 → 동기화 시나리오를 verify 스크립트로 묶는다.
6. 점진 배포(§4.5)는 Alpha 에 먼저 구축한다. Beta·Prod 를 등록할 때는 `deploy:Advance` 를 `release-manager` 이상만 갖는지, 플러그인 바이너리 내부 미러를 둘지 정한다.

## 4) 동작 흐름 (Flow)

### 4.1 CI/CD 시퀀스

```mermaid
sequenceDiagram
    participant G as GitHub 소스
    participant J as Jenkins Controller
    participant E as 빌드 Agent
    participant R as 레지스트리
    participant D as GitOps 저장소
    participant A as Argo CD
    participant K as Alpha
    G->>J: push Webhook (서명 검증, 이벤트 ID 중복 제거)
    J->>E: 테넌트 빌드 네임스페이스에 임시 Pod 생성
    E->>G: 이벤트의 커밋 SHA 체크아웃
    E->>E: 테스트, 이미지 빌드
    Note over E: 실패 시 여기서 종료. GitOps 변경 없음
    E->>R: push (게시 단계 토큰)
    R-->>E: index digest
    E->>R: cosign 서명, SBOM 첨부
    E->>D: values-image.yaml 갱신 (순서 역전 검사 후)
    D-->>A: 새 리비전 감지
    A->>K: tenant-<tenant> 프로젝트 범위로 동기화
    K->>R: digest pull, Kyverno 서명 검증
    K-->>A: 롤아웃, Healthy 보고
    A-->>J: 동기화 결과 (notifications)
```

### 4.2 단계별 규칙

1. **연결.** 사용자는 소스 저장소, 브랜치, 대상 환경을 고른다. 플랫폼 API 도입 후에는 표준 Job과 Webhook 등록을 자동화한다.
2. **빌드.** Jenkins는 이벤트의 커밋 SHA로 빌드를 예약한다. 브랜치 이름으로 다시 체크아웃하지 않는다. 외부 기여자의 PR 빌드는 게시·서명·GitOps 자격 증명 없이 테스트만 한다.
3. **게시.** 보호 브랜치의 빌드만 게시 단계에 들어간다. 이 단계에서만 레지스트리 토큰, 서명키 접근, GitHub App 토큰을 받는다.
4. **순서 역전 방지.** GitOps 변경 직전에, 현재 `values-image.yaml`의 `trace.sourceSha`가 이번 빌드 커밋의 조상인지 확인한다(`git merge-base --is-ancestor <현재 배포 SHA> <이번 SHA>`). 조상이 아니면 오래된 빌드이므로 반영하지 않고 종료한다. push가 충돌하면 GitOps 저장소를 다시 읽고 같은 검사를 반복한다.
5. **동기화.** Argo CD가 새 리비전을 감지해 Alpha에 동기화한다. 정책은 §4.3.
6. **상태 표시.** 플랫폼은 **CI 성공**, **GitOps 반영**, **배포 정상**을 따로 표시한다. 배포 정상은 해당 리비전의 Synced, Healthy, 서비스 응답 확인까지를 뜻한다.
7. **승격.** Beta·Prod는 Alpha에서 검증한 **같은 digest**를 PR로 올린다. 다시 빌드하지 않는다.

### 4.3 Argo CD 동기화 정책

```yaml
# 플랫폼 ApplicationSet 이 테넌트 저장소 apps/* × 대상 클러스터로 만드는 Application (§3.5, §3.5.1)
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: <tenant>-<app>-alpha
  namespace: telos-argocd
spec:
  project: tenant-<tenant>
  sources:
    - repoURL: <registry>/telos-charts         # OCI, 표준 앱 차트
      chart: telos-app
      targetRevision: <app.yaml 의 chartVersion>
      helm:
        valueFiles:
          - $values/apps/<app>/values.yaml
          - $values/apps/<app>/envs/alpha/values.yaml
          - $values/apps/<app>/envs/alpha/values-image.yaml
        ignoreMissingValueFiles: true
        parameters:                            # 플랫폼 주입, 테넌트가 덮어쓸 수 없다
          - { name: global.tenant, value: <tenant> }
          - { name: global.app, value: <app> }
          - { name: global.clusterId, value: alpha }
    - repoURL: <telos-gitops-<tenant> 저장소>
      targetRevision: main
      ref: values
  destination:
    name: alpha
    namespace: app-<tenant>-<app>
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    retry:                     # 같은 커밋에서 실패한 자동 동기화는 다시 시도되지 않으므로 필수
      limit: 5
      backoff:
        duration: 10s
        factor: 2
        maxDuration: 3m
    syncOptions:
      - ServerSideApply=true
      - PruneLast=true
```

| 환경 | automated | prune | selfHeal | 상태 |
|---|---|---|---|---|
| Alpha | 켬 | 켬 | 켬 | [제안] |
| Beta | 켬 | 켬 | 켬 | [제안] (§3.17.3, 구축 보류) |
| Prod | 켬 (평일 업무 시간 동기화 창) | 끔 (삭제는 수동 확인) | 켬 | [제안] (§3.17.3, 구축 보류) |

---

### 4.4 애플리케이션 파이프라인 표준 [확정]

모든 사용자 앱은 같은 단계와 계약을 따른다. 근거는 [ADR 0012](adr/0012-tenant-gitops-repositories-and-pipeline-standard.md).

| 구간 | 담당 | 단계 | 실패하면 |
|---|---|---|---|
| CI | CI 엔진(Jenkins), 테넌트 빌드 cloud | Checkout(이벤트 SHA) → Test → Package → Image(BuildKit, 멀티 아키텍처, index digest. push 는 보호 브랜치만) → Sign → Record(digest·SHA·빌드 ID·push 여부) | 이후 단계 없음. 게시·GitOps 변경 없음 |
| 게시 (CD 트리거) | CI 의 마지막 단계, 보호 브랜치만 | `app.yaml` 의 `autoDeploy: true` 면 테넌트 저장소 `envs/alpha/values-image.yaml` 에 digest 커밋. `false` 면 포털 "배포" 가 같은 커밋을 만든다. §4.2-4 순서 역전 검사 | 커밋 없음. 이미지는 레지스트리에 남는다 |
| CD | Argo CD | 테넌트 저장소 변경 감지(GitHub 웹훅, 없으면 폴링) → 자동 동기화. **파이프라인은 sync 를 호출하지 않는다** (CI 에 Argo CD 권한을 주지 않는다, §3.6) | selfHeal·재시도, 포털에 실패 단계 표시 |
| 배포 확인 | Argo CD 통지 → 포털 | Synced·Healthy + 스모크(`/readyz`, `/version` 의 SHA 일치) 통과 시 "배포 정상" (§4.2-6) | "배포 실패", 롤백 제안 |
| 승격 | 포털 → 테넌트 저장소 PR | Alpha 에서 "배포 정상" 인 같은 digest 로 `envs/<beta·prod>/values-image.yaml` PR. 재빌드 없음. 보호 브랜치 승인자가 병합 | PR 미병합 |
| 롤백 | 포털 → Git revert | Alpha 는 revert 커밋, Beta·Prod 는 revert PR | |

- 사용자 Jenkinsfile 은 Shared Library 한 줄로 줄인다: `@Library('telos') _` 와 `telosPipeline(type: 'gradle' | 'maven' | 'go' | 'npm' | 'pnpm', app: '<app>')`. 툴체인 템플릿은 §3.7.1, 주입 계약은 §3.16.2 와 `pipeline-library/README.md`. [확정]
- Jenkinsfile 의 `app` 은 그 Job 의 앱(Job 경로 `<tenant>/<app>/<branch>` 의 두 번째)과 같아야 한다 [확정] (2026-11-28, W4 prove-connect, 라이브 미검증). `telosPipeline` 이 시작하자마자(Agent·체크아웃·이미지·게시 전) 대조하고 다르면 실패한다. 다르면 그 Job 이 다른 앱의 이미지·서명·`values-image.yaml` 을 게시하고 자기 앱은 배포 값이 생기지 않는다. Job 경로는 `env.JOB_NAME` 이 아니라 `Gate.inspect()` 의 소유 빌드 job 이다(`withEnv` 로 바꿀 수 없다). 이 대조는 실수 방지다. 같은 테넌트 안의 앱 사이 격리는 아니다: 게시 자격 증명(레지스트리 robot, GitOps 쓰기 키)은 테넌트 단위라, Jenkinsfile 이 `telosPipeline` 대신 게시를 직접 부르면 같은 테넌트의 다른 앱 배포 값을 쓸 수 있다(신뢰 경계는 테넌트, ADR 0016).
- 테스트·커버리지·정적 분석 결과는 Jenkins(운영자 진단)와 포털 요약에 같이 남긴다(§3.7.2).
- 한 이미지를 같은 테넌트의 여러 앱이 쓰면(포털 `portal-api` 와 클러스터 안 프로비저너 `portal-provisioner`, 계획 provisioner-in-cluster PI-D7) 빌드·서명은 한 번 하고 `telosPipeline(..., alsoPublish: ['<앱>'])` 으로 게시 단계가 같은 digest 를 앱마다 `values-image.yaml` 에 한 커밋으로 쓴다. `autoDeploy`·환경(`app.yaml environments`)·§4.2-4 순서 검사는 앱마다 따로 한다(롤백이 앱별 파일을 되돌리므로). 게시 기록 `deploy.json` 은 주 앱을 썼을 때만 남긴다 [확정] (2026-11-28 nhncloud 실측: `platform/portal-api` 빌드가 `portal-api`·`portal-provisioner` 를 한 커밋으로 게시). 포털 배포 기록은 함께 게시된 앱(자기 CI Job 이 없다)의 기록을 값 파일 `trace.buildId`(Jenkins `BUILD_TAG`)가 가리키는 게시 앱의 빌드로 연다. 넣는 빌드는 끝났고 그 환경에 반영했으며 `deploy.json` `apps` 에 그 앱이 있는 빌드뿐이다(진행 중·실패·다른 앱에만 쓴 빌드는 넣지 않는다. 진행 중에 연 기록은 그 앱 것이 아니면 영영 남기 때문이다). 화면은 빌드 출처 API(`GET .../builds/source`)로 빌드 실행을 막고, 빌드 번호에 게시 앱 이름을 붙이고, 게시 앱의 빌드로 안내한다 [확정] (2026-11-28 nhncloud 실측: `portal-api` 빌드 #20·#21 뒤 `portal-provisioner` 배포 기록이 빌드 → GitOps 반영 → 동기화 `DEPLOYED` 로 남음, 빌드 출처 `publishedBy: portal-api`, 화면 안내. 게시하지 않은 빌드 #11~#17 이 `CI_SUCCEEDED` 로 남던 결함을 고친 뒤 그 6건을 지웠고 다시 생기지 않음)
- 구현 상태: CI 구간(3단계), 게시·CD(4단계, 공유 라이브러리 `telos-platform/pipeline-library` 의 `telosPipeline`)까지 구현했다. 배포 확인 통지, 승격 PR, 포털 화면은 5단계다.
- 게시 단계 자격 증명(레지스트리 `ci-push`, 테넌트 GitOps 쓰기 키)은 5단계 전까지 테넌트 빌드 네임스페이스 Secret 이다. 같은 테넌트의 PR 빌드도 Jenkinsfile 을 바꿔 마운트할 수 있으므로, 5단계에서 OpenBao 로 옮기고 Jenkins Controller 가 보호 브랜치 빌드의 게시 단계에만 넘긴다 [확정]. 판정 세부와 예외는 §3.13.10.

#### 4.4.1 이미지 태그 정책 [확정]

배포 기준은 digest 이고, 태그는 사람이 읽고 보존 정책이 구분하기 위한 값이다. 근거는 [ADR 0013](adr/0013-image-tag-policy.md).

| 종류 | 형식 | 붙이는 단계 | 예 |
|---|---|---|---|
| 빌드 태그 | `<branch>-<YYYYMMDDHHmmss>-<sha7>` | CI Image (push 때 한 번) | `main-20261116143012-4ddd7f4` |
| 배포 태그 | `<env>-<branch>-<YYYYMMDDHHmmss>` | 게시·승격 (같은 digest 에 태그만 추가) | `alpha-main-20261116143547` |

- `<env>` 는 배포 대상 `CLUSTER_ID`, 시각은 UTC 다. 브랜치는 소문자, `[a-z0-9.-]` 밖 문자는 `-`, 30자에서 자른다.
- 테넌트 레지스트리 프로젝트는 두 형식(`*-*-*`)의 태그 불변 규칙을 둔다(`make configure`). `latest` 와 이동 태그는 쓰지 않는다.
- `values-image.yaml` 은 태그와 digest 를 함께 적고, 표준 앱 차트는 `<repository>:<tag>@<digest>` 로 렌더링한다.

```yaml
# envs/<CLUSTER_ID>/values-image.yaml (게시·승격 단계만 쓴다)
image:
  repository: harbor.telos.internal/team-sample/sample-app
  tag: alpha-main-20261116143547
  digest: sha256:<index digest>
trace:
  sourceSha: <40자 SHA>
  buildTag: main-20261116143012-4ddd7f4
  buildId: <CI 빌드 ID>
```

### 4.5 점진 배포 (블루그린·카나리) [확정]

근거는 [ADR 0035](adr/0035-progressive-delivery-with-argo-rollouts.md) (2026-11-30 채택, 실측 포함). 계획은 작업 공간 `docs/plans/portal-progressive-delivery/`. 이 절의 동작은 2026-11-30 nhncloud alpha-kr1 에서 실측했다: `make verify-progressive`(PASS 87, FAIL 0)와 포털 브라우저 시험(아래 "포털 실측"). "GitOps 예외"·"전환"·"포털 계정" 은 같은 날 mgmt-kr1 임시 환경에서 먼저 실측했다. 남은 (라이브 미검증): Beta·Prod 의 PR 경로, 쿼터 부족 경고의 실제 표시(시험 앱은 여유가 있어 경고가 없었다), 비율 불일치(`routeNotReady`) 경고의 실제 표시.

```mermaid
sequenceDiagram
    participant Dev as "개발자 (포털)"
    participant Portal as "portal-api"
    participant Repo as "테넌트 GitOps 저장소"
    participant Argo as "Argo CD"
    participant RO as "Argo Rollouts (alpha-kr1)"
    participant Route as "HTTPRoute"
    Dev->>Portal: "배포 전략: 카나리 (app:Configure)"
    Portal->>Repo: "apps/app/values-strategy.yaml 커밋"
    Note over Repo,Argo: "CI 게시가 새 digest 를 values-image.yaml 에 커밋"
    Argo->>RO: "Rollout 동기화"
    RO->>Route: "canary weight 20"
    RO-->>Argo: "일시정지, health Suspended"
    Portal->>Argo: "조회 계정: Rollout 단계·비율, HTTPRoute weight"
    Dev->>Portal: "다음 단계 (deploy:Advance)"
    Portal->>Argo: "액션 계정: resume"
    RO->>Route: "50 → 100"
    Argo-->>Portal: "Synced·Healthy, 배포 정상"
    Note over Dev,Repo: "중단(deploy:Abort, abort 액션) 뒤에는 롤백(Git revert)을 제안한다"
```

| 항목 | 내용 |
|---|---|
| 사용자 값 | 표준 앱 차트 `workload.strategy: RollingUpdate(기본) \| Recreate \| BlueGreen \| Canary`, `workload.progressive.{preset, manualGate}`. 점진 전략은 `service` 유형만. 포털이 쓰는 파일은 `apps/<app>/values-strategy.yaml` 뿐이고, 사람이 `envs/<id>/values.yaml` 로 환경별로 덮을 수 있다. 포털은 앱 `app.yaml` 의 차트 버전이 0.5.0 미만이면 점진 전략 변경을 422 `CHART_VERSION_UNSUPPORTED` 로 거부한다 |
| 렌더링 | 카나리: Rollout, 기존 Service `<app>`(stable), `<app>-canary`. 블루그린: Rollout, 기존 Service(active), `<app>-preview`, 미리보기 HTTPRoute `<app>-preview.<tenant>.<appsDomain>`. 차트 0.6.0 부터 `route.enabled` 인 앱은 전략과 무관하게(롤링·Recreate·블루그린·detach 포함) `<app>-canary` Service 와 운영 HTTPRoute 두 backendRef(`<app>` weight 100, `<app>-canary` weight 0)를 늘 만든다. 전략을 바꿔도 HTTPRoute 가 바뀌지 않아 카나리 Rollout 이 HTTPRoute 적용을 기다리는 관계가 없다(ADR 0035 실측 16). `<app>-canary` selector 는 stable selector 와 같고 카나리일 때만 Rollouts 가 해시를 더한다. 라우트 없는 카나리는 0.5.0 과 같다(Pod 수로 나눔). 점진 배포를 쓰는 앱은 0.6.0 이상을 권장한다 |
| 구현체 | 역할 `progressive-delivery`, 구현체 `argo-rollouts` + Gateway API 플러그인(주소·sha256 고정). 대상 클러스터 애드온(`make configure`, 네임스페이스 `telos-argo-rollouts`, ADR 0034 점검 대상) |
| GitOps 예외 | 테넌트 ApplicationSet `templatePatch` 가 차트 `telos-app` 0.5.0 이상 앱에만 건다(`semverCompare` 조건과 병합 동작은 2026-11-30 실측). ① `ignoreDifferences`: HTTPRoute `.spec.rules[].backendRefs[].weight`(없으면 selfHeal 이 weight 를 1초 만에 되돌린다). ② `syncOptions: ApplyOutOfSyncOnly=true`(없으면 다른 변경의 동기화가 weight 를 Git 값으로 덮고도 Synced 로 보인다). `RespectIgnoreDifferences` 는 쓰지 않는다: live 의 `rules[]` 배열을 통째로 가져와 Git 의 라우트 규칙 변경이 반영되지 않는다(실측). 남는 한계: 카나리 정지 중 라우트 규칙을 바꾸면 비율이 Git 값으로 돌아가고, 포털이 비율 불일치로 알린다. 차트는 HTTPRoute 기본값(group, kind, weight)을 모두 적는다. Service selector 해시 라벨은 예외 없이 Synced |
| 전환 | 롤링 → 점진은 한 번에 바꾼다: `PruneLast=true` 가 Rollout 이 Healthy 가 된 뒤 Deployment 를 지운다(실측 실패 0). 점진 → 롤링은 두 단계다: 1단계 `workload.progressive.detach: true`(Rollout 에서 Service 참조·라우팅 제거), Synced·Healthy 이고 selector 해시가 사라지면 2단계 `RollingUpdate`. 한 번에 바꾸면 약 2초 엔드포인트가 0개다(실측). 포털이 두 단계를 차례로 커밋한다. [확정] 1단계 전에 Rollout 소유 ReplicaSet 중 stableRS 밖이 `replicas > 0` 이면(중단 카나리·승격 직후 블루그린의 정리 지연 약 30초) 409 `ROLLOUT_SCALE_DOWN_PENDING` 으로 거부한다. 해시가 빠지는 순간 그 Pod 가 운영 Service 에 들어가기 때문이다(ADR 0035 실측 21, 2026-12-06 라이브 확인) |
| 포털 계정 | 상태 조회는 기존 조회 계정(`applications get`)으로 리소스 API 를 읽는다(실측 200, 액션 403). 진행·전환·중단은 새 Keycloak 서비스 계정 `telos-portal-cd-action`, Argo CD 역할 `applications, action/argoproj.io/Rollout/{resume,promote-full,abort}, tenant-*/*` 만 |
| 배포 기록 | 상태는 늘리지 않는다. 일시정지·진행 중은 기존 "진행 중", 중단(Degraded)은 `DEGRADED`, 완전 승격 뒤 Synced·Healthy 가 `DEPLOYED`. 기록은 빌드 단위라 같은 커밋 재빌드도 따로 보이고, 정지·미리보기 중인 새 빌드는 "진행 중", 운영 중인 앞 빌드가 "지금 배포된 버전" 이다(§3.11.3, 라이브 미검증). 상세에 Rollout 단계·비율·미리보기 주소를 붙이고, Rollout 비율과 HTTPRoute weight 가 다르면 경고한다. 경고(`trafficMismatch`)는 정상 진행에 뜨지 않도록 판정 시점을 늦췄다: 카나리이고 두 비율이 다르며, `PAUSED` 는 정지한 지, `PROGRESSING` 은 Progressing 조건이 바뀐 지 30초가 지난 뒤에만 켠다(액션 직후 컨트롤러가 라우트와 status 를 차례로 바꾸고 Argo CD 캐시가 늦어 잠깐 다른 것을 오탐하지 않는다. 라우트를 못 바꾸고 멈춘 경우는 계속 잡는다. 시계 차이만큼 어긋날 수 있다, 라이브 미검증). 카나리 단계는 pause 를 뺀 비율 단계로 보이고(`weightSteps` 표준 `[20, 50, 100]`, `currentWeightStep`, 예 "20% 단계 (1/3)"), 진행 중 안정 버전 이미지는 포털 런타임 조회 SA 로 ReplicaSet 을 읽어 채우며(ADR 0035 실측 17), 전략 변경 커밋 뒤 설정 탭은 목표 전략이 보일 때까지 5초 간격으로 다시 읽는다(상한 3분, 넘으면 Argo CD 동기화 대기 안내, 라이브 미검증) |
| 롤백 | `abort` 는 트래픽 복귀일 뿐이다. 롤백은 그대로 Git revert(`deploy:Rollback`)이고, 포털은 중단 뒤 롤백을 제안만 한다(자동 revert 없음) |
| 자원 | 블루그린은 전환하는 동안 Pod 가 두 배다. 포털이 전략 변경 때 앱 네임스페이스 ResourceQuota 여유(현재 레플리카 × Pod requests, Pod 수)를 계산해 부족하면 경고한다(차단 안 함). 조회는 포털 런타임 조회 SA(`resourcequotas`·`rollouts` 읽기 추가)이고, 권한·쿼터가 없으면 "확인 못함" 경고다. 부족한 채 진행하면 preview Pod 가 Pending 으로 보인다 |
| 정책 | AppProject 허용 목록에 `argoproj.io/Rollout`, Argo CD 배포 계정 ClusterRole 에 rollouts 쓰기와 `rollouts/status` patch(리소스 액션이 status 하위 리소스를 고친다, ADR 0035 실측 13). AnalysisTemplate·AnalysisRun 은 허용하지 않는다 |
| 검증 | `make verify-progressive` (`scripts/verify-progressive.sh`). 샘플 앱 네임스페이스에 임시 앱 `progressive-probe`(샘플 앱 digest, 리비전은 환경변수만 바꾼다)를 테넌트 저장소 임시 브랜치와 임시 Application 으로 배포한다. Application 동기화 정책은 live 테넌트 ApplicationSet 의 0.5.0 `templatePatch` 에서 만든다. 순서는 롤링 → 블루그린 → 롤링(두 단계) → 카나리 → 중단·Git 되돌리기 → 롤링(두 단계)이고, 전환마다 연속 요청 실패 0, PruneLast 순서, 미리보기 주소, Rollout 비율 = HTTPRoute weight, 무관한 변경 뒤 비율 유지, 라우트 규칙 변경 반영, detach 뒤 새 롤아웃 없음·selector 해시 제거를 본다. 진행·전환·중단은 포털 액션 계정으로 하고 권한 대조군(다른 액션·플랫폼 앱·조회 계정 거부)을 같이 본다. 끝나면 Application·브랜치를 지우고 잔여를 확인한다. 2026-11-30 nhncloud alpha-kr1 PASS 87, FAIL 0 (실측 13 권한 수정, 실측 14 커밋 뒤 hard refresh 반영 뒤). 블루그린 detach 는 새 롤아웃을 만들지 않고 selector 해시를 거둔다. 시험 앱 차트 기본값은 0.6.0 이고(`TELOS_PROBE_CHART_VERSION`), 롤링·detach 뒤 HTTPRoute 가 두 backendRef(100/0)이고 `<app>-canary` Service 가 있는지 더 본다. 카나리 전환 완료는 Rollout Healthy + Deployment 정리로 판정하고, `TELOS_PROGRESSIVE_STALL_WAIT_SEC` 안에 안 되면 진단(`stall_dump`)을 남기고 FAIL 뒤 복구한다(`TELOS_PROGRESSIVE_STALL_RECOVER`). 2026-11-30 실측: 샘플 앱 0.5.0 → 0.6.0 갱신 중 요청 318건 실패 0, `make verify-progressive` 전체 2회 PASS 90 FAIL 0(카나리 전환 멈춤 0, 롤링·detach 뒤 HTTPRoute 두 backendRef 유지, 롤링 복귀 뒤 `<app>-canary` selector 해시는 Rollouts 가 거둠) |
| 포털 실측 | 2026-11-30 nhncloud alpha-kr1, developer 계정(`team-sample/sample-app`), 브라우저. ① 설정 탭 롤링 → 블루그린: Alpha 즉시 커밋 뒤 hard refresh, Rollout Healthy 뒤 Deployment 제거. 새 빌드는 미리보기 주소에만 나가고 운영 주소는 이전 버전. "전환"(확인 창에 환경·새 digest) 동안 요청 222건 실패 0. ② 블루그린 → 카나리: 멈춤 없이 20% 정지, 실제 트래픽 20/100, 포털 비율 = HTTPRoute weight, "다음 단계" → 50%. ③ "중단": 트래픽 100/0 안정, Rollout Degraded, Application Synced/Degraded, 패널의 Git 되돌리기 안내 → 기존 롤백 확인 창(자동 revert 없음). ④ 되돌리는 커밋을 "끝까지 진행"으로 마무리하는 동안 206건 실패 0. ⑤ 카나리 → 롤링: 두 단계 자동(2단계 커밋은 약 36초 뒤), 끝날 때까지 설정 탭 "롤링으로 전환 중", 193건 실패 0, Deployment 복귀, Service selector 해시 없음. 시험 중 고친 것: Argo CD 는 desired 에만 있는 리소스를 404 가 아니라 400("... not found as part of application ...")으로 답하는데 포털이 오류로 처리했다(telos-portal #16, ADR 0035 실측 15) |
| 알려진 동작 | 중단 뒤 Git 되돌리기 커밋도 지금 전략으로 나간다. 카나리(`manualGate`)는 첫 단계(20%)에서, 블루그린은 전환 대기에서 멈추므로 사용자가 "끝까지 진행"·"전환"을 눌러 마무리한다. 되돌리기를 전략과 무관하게 바로 끝내는 선택지는 두지 않았다(사용자 결정 2026-11-30, 가이드에 안내, 자동 완료 선택지는 백로그) [확정] |
| 알려진 한계 | 배포 기록 키를 커밋에서 (커밋, 빌드 번호)로 바꿔 같은 커밋 재빌드 때 기록이 섞이던 한계를 고쳤다(2026-12-06, 라이브 미검증). 남는 것: V6 이전에 합쳐진 과거 기록은 고치지 않고, 옛 FE 와 새 BE 조합이면 상세가 그 커밋의 가장 새 빌드를 보이므로(배포 순서는 BE 먼저 그 직후 FE), 관측 배포 전후 비교 기준은 커밋의 가장 이른 `deployed_at` 이다(백로그 §6.9 후속). 안정 버전 `-` 와 저장 직후 설정 탭 선택이 이전 전략으로 보이던 것도 고쳤다(라이브 미검증). 차트 0.6.0 은 HTTPRoute weight 를 롤링에서도 비교에서 빼므로, 카나리 정지 중에 detach 하면 Rollouts 가 남긴 weight 가 그대로 남는다(두 Service 가 detach 뒤 같은 Pod 를 가리키면 응답에는 영향이 없다, 라이브 미검증). 포털은 롤링 전환을 Rollout 이 끝나고 이전 리비전 Pod 정리까지 끝난 상태에서만 한다(전환 행). 포털을 거치지 않고 Git 으로 detach 하면 이 조건을 강제하지 못한다(`make verify-progressive` 의 `abort-detach` 시나리오가 그 누수를 재현한다) |
| 범위 밖 | 자동 판정(AnalysisRun), 헤더 기반 라우팅, Management(포털 자신) 배포의 점진 배포 |

## 5) 예외/에러 처리

| 상황 | 감지 | 처리 | 복구 확인 |
|---|---|---|---|
| Agent Pending, 빌드 노드 장애 | Pod 이벤트, 대기열 시간 알림 | 라벨·테인트·요청량·디스크 압력 확인. 노드 복구 후 같은 SHA로 재실행 | 전용 노드 배치, 중복 게시 없음 |
| Webhook 중복, 완료 순서 역전 | 이벤트 ID 중복, §4.2-4 조상 검사 실패 | 중복은 버리고, 오래된 빌드는 GitOps 변경 없이 종료 | 오래된 빌드가 새 배포를 덮지 않음 |
| 게시 성공, GitOps 변경 실패 | 파이프라인 단계 실패 | digest와 서명을 확인하고 GitOps 단계만 재시도 | Git의 digest와 레지스트리 digest 일치 |
| 서명 실패 또는 서명 누락 | Kyverno 어드미션 거부 이벤트 | 배포 실패로 표시. 서명 단계 재실행 후 같은 digest로 재동기화 | 서명 검증 통과, Pod Running |
| 동기화 실패 (같은 커밋 재시도 소진) | Application `OutOfSync`·`Degraded` 지속 알림 | 원인을 고친 새 커밋을 넣거나 수동 sync. 자동 재시도에 기대지 않음 | Synced, Healthy |
| 롤아웃 실패 | Argo CD Degraded, readiness 실패 | 대상 리비전 → Alpha 이벤트 → 이미지 pull → readiness 순서로 확인. 필요하면 R1(Git revert) | 실제 Pod 이미지 digest, 서비스 응답 |
| 카나리 전환 동기화 멈춤 (차트 0.6.0 미만, ADR 0035 실측 14·16) | 포털 진행 패널 경고(HTTPRoute 에 `<app>-canary` backendRef 없음), Rollout 이벤트 `TrafficRoutingError: backendRef was not found in httpRoute`, 동기화 작업이 "waiting for healthy state of Rollout" 로 Running 지속 | 원인 확정(실측 16): 커밋 직후 Argo CD 가 이전 리비전의 차트 렌더링 캐시로 비교해 Synced 로 보고, 곧 이은 자동 동기화가 그 비교의 diff 를 재사용해 HTTPRoute 를 건너뛰었다(`ApplyOutOfSyncOnly`). 차트 0.6.0 은 HTTPRoute 가 전략마다 같아 이 멈춤이 생기지 않으므로 앱 `app.yaml` 차트 버전을 0.6.0 으로 올린다. 0.5.0 앱이 멈췄으면 운영자가 그 Application 의 동기화 작업을 종료하고 hard refresh 한다. 새 자동 동기화가 HTTPRoute 를 적용한다. 트래픽 영향은 없다(canary weight 0). 0.6.0 에서도 이전 리비전 비교 결과 때문에 새 커밋 반영이 다음 refresh 까지 늦어질 수는 있다(Argo CD 내부 동작, 멈춤은 아니다). 예방: 포털은 전략 파일을 커밋한 직후 hard refresh 를 건다 | Rollout 이 첫 정지 단계 또는 Healthy, HTTPRoute 두 backendRef, Application Synced |
| Argo CD의 Alpha 토큰 만료 | 클러스터 연결 실패, 만료 사전 알림 | R3 토큰 회전. 그 사이 Alpha 워크로드는 그대로 둠 | 클러스터 상태 Successful, 시험 동기화 |
| Alpha API 단절 | 클러스터 연결 실패 | Alpha 대상 동기화만 멈춤. 다른 클러스터는 계속. 자동 failover·drain 하지 않음 | 연결 회복 후 Synced 확인 |
| 수동 변경 감지 | selfHeal 이벤트, orphaned 경고 | §6.4 드리프트 분류에 따라 처리 | 기록 남김, Git과 일치 |
| Controller·제어 평면 장애 | 헬스체크 실패 | R4 Management 복구 순서 | 자격 증명, Agent 생성, Alpha 읽기, 시험 배포 순서로 확인 |

---

## 6) 운영 고려사항 (Operations)

### 6.1 네트워크

| 경로 | 규칙 |
|---|---|
| 외부 → Webhook | TLS 수신점에서 GitHub 서명 검증. Jenkins가 NAT 안(로컬 프로필 등)이면 인증된 중계 경로를 쓰거나 1차 구축은 수동 실행 |
| 사용자 → 플랫폼 | 사용자에게는 **포털만** 연다. Jenkins, Argo CD, Harbor, Grafana 웹 UI는 운영자 사설 경로에만 둔다 |
| 포털 → 도구 API | 포털 API에서 Jenkins, Argo CD, Harbor, GitHub, 대상 클러스터 API(읽기)로 가는 경로만 허용 |
| Management 내부 | Controller → Management API, Agent → Controller만 허용. 빌드 네임스페이스(`telos-build-<tenant>`)는 기본 차단 후 DNS, GitHub, 의존성 저장소, 레지스트리, OpenBao(게시 단계 키 접근)만 연다. CNI가 NetworkPolicy를 실제로 집행하는지 먼저 확인 |
| Agent → 대상 클러스터 | **차단.** Agent에서 Alpha API, Argo CD API, 플랫폼 관리 서비스에 닿지 않는지 시험한다 |
| Management → Alpha | Argo CD → Alpha API (사설 경로, CA 검증). OpenBao 는 JWT auth 를 쓰므로 OpenBao → Alpha API 경로는 열지 않는다 |
| Alpha → Management | Alpha ESO → OpenBao, Alpha 노드 → 레지스트리 |
| 주소 대역 | VM·Pod·Service·VPN 대역이 두 클러스터 사이에서 겹치지 않게 정한다. 예외: `nhncloud` 는 NKS 가 클러스터마다 Pod `10.100/16`·Service `10.254/16` 을 쓰고(생성 labels, 바꾸면 재생성) 두 클러스터 사이 경로가 API 주소·공개 LB·노드(VPC) 주소뿐이라 Pod·Service 대역 겹침을 허용한다. 인벤토리 `addressOverlap: cluster-internal-only` 로 선언하고, 대역을 라우팅으로 잇는 구성(VPN, 피어링, 멀티 클러스터 서비스)을 들이면 거둔다 [확정] (2026-11-26) |

#### 6.1.1 외부 노출: Gateway API [확정]

구현체와 무관하게 아래 계약을 고정한다. 구현체는 역할 `ingress-gateway` 의 구현체(현재 Envoy Gateway)로 교체할 수 있다(§3.16, [ADR 0010](adr/0010-gateway-api-with-envoy-gateway.md)).

| 항목 | 계약 |
|---|---|
| API 범위 | Gateway API standard 채널만 쓰고 CRD 버전을 고정한다. 테넌트 라우팅은 `HTTPRoute` 만 허용한다. experimental 리소스(TLSRoute, TCPRoute 등)는 플랫폼 내부 예외로만 쓰고 ADR 에 남긴다 |
| CRD 소유 | Gateway API CRD 는 Argo CD Application 하나가 설치한다. 구현체 차트의 CRD 설치는 끈다 |
| Gateway | 클러스터마다 `public`(포털, Keycloak, 사용자 앱)과 `ops`(Argo CD, Jenkins, Harbor, Grafana, OpenBao UI). 라우트는 이 이름을 참조하고 `GatewayClass` 를 직접 참조하지 않는다 |
| `ops` 접근 제한 [확정] | Envoy Gateway `SecurityPolicy` 의 OIDC 로 Keycloak 앞단 인증을 건다. 허용 그룹은 `telos-viewers`·`telos-operators`(§3.13.8). 도구 자체의 OIDC 로그인은 그대로 두고, Keycloak 세션이 있으므로 두 번째 로그인은 리다이렉트로 끝난다. 구현: Gateway `ops` 에 기본 거부 정책, 도구 UI 라우트마다 OIDC(client `ops-gateway`) + 쿠키의 ID 토큰 `groups` 클레임 판정, issuer 는 Envoy Gateway `Backend` + `BackendTLSPolicy`(프로필 CA). `ops` Gateway 는 브라우저 전용이고, 검증 스크립트·break-glass 의 도구 API 는 port-forward 로 클러스터 안 Service 에 붙는다 (2026-11-18 결정) (2026-11-18 실측: 미인증 302 → Keycloak, 운영자 그룹 통과, 그룹 없는 사용자 403) |
| `ops` 앞단 인증 예외 [확정] | 브라우저가 아닌 호출은 OIDC 리다이렉트를 받을 수 없으므로 경로 단위로 제외하고 각자의 인증을 쓴다: Harbor 레지스트리 API(`/v2/`, `/service/token`, robot 인증), 차트 OCI pull(Argo CD robot), 외부 웹훅 수신(서명 검증, §6.1), OpenBao API(`/v1/`, alpha ESO·CLI 가 OpenBao 토큰으로 호출). Harbor `/v2/` 는 Harbor 차트 라우트와 경로가 같아 예외 라우트에 HTTP 메서드 매치를 붙여 우선하게 한다. 클러스터 안 호출(Agent → Controller, 포털 → 도구 API)은 Gateway 를 거치지 않는다. 예외 경로 목록은 Git 에 두고 시험으로 고정한다 |
| 라우트 부착 | `public` 은 `telos.io/purpose=app` 네임스페이스와 포털·Keycloak 네임스페이스만, `ops` 는 플랫폼 도구 네임스페이스(`telos.io/purpose=platform-tool`)만 붙일 수 있다 (`allowedRoutes`) |
| 호스트 이름 | 사용자 앱 `<app>.<tenant>.apps.<도메인>`, 플랫폼 `<도구>.ops.<도메인>`, 포털 `portal.<도메인>`, Keycloak `sso.<도메인>`. Kyverno 가 `HTTPRoute.hostnames` 를 테넌트 도메인으로 제한해 다른 테넌트 이름을 가로채지 못하게 한다 |
| 구현체 고유 정책 | 속도 제한, 앞단 인증, 재시도 같은 구현체 정책은 플랫폼 디렉토리 한 곳에만 두고 테넌트 라우트에는 넣지 않는다 |
| TLS | cert-manager 가 Gateway 리스너 인증서를 발급한다(Gateway API 연동 옵션). 발급자는 프로필별 (로컬 자체 CA, `nhncloud` 는 ACME(Let's Encrypt) + DNS Plus DNS-01 솔버, ADR 0025). 차트의 발급자 이름·종류는 values 로 뺀다. (라이브 미검증) |
| DNS-01 솔버 이미지 [확정] | 2026-11-28 (계획 `infra-solver-backup-drift` S-D1·S-D2). 플랫폼 테넌트의 빌드 전용 앱(`telos-gitops-platform/apps/cert-manager-webhook-dnsplus`, 환경 없음)으로 Telos 파이프라인이 빌드·게시·서명·SBOM 한다. 부트스트랩은 인증서가 나오기 전(Harbor 가 뜨기 전)에 솔버를 받아야 하므로, 보호 브랜치 빌드의 Mirror 단계가 같은 digest 를 서명·attestation 째 GHCR 비공개 저장소로 복사하고(digest 불일치면 실패, 대상은 Jenkins Controller 환경 `TELOS_MIRROR_TARGETS`, 플랫폼 테넌트만), 배포 values 는 GHCR digest 를 운영자가 커밋한다. 솔버에는 어드미션 서명 검증을 걸지 않는다: 재구축하면 Transit 키가 바뀌고 부트스트랩 구성요소가 검증에 막히면 재구축이 멈춘다. 서명은 출처 확인(`cosign verify`)용이며 Management 백업 복구로 Transit 키가 보존되면 다시 판단한다. 운영자 Mac 수동 빌드는 최초 1회 비상 절차다. 미러 토큰은 개인 계정 classic PAT(`write:packages` 만, 90일 만료, 2026-11-28 발급)다: classic PAT 는 패키지 하나로 좁힐 수 없고 org 를 따로 만들어도 개인 계정 토큰이면 범위가 같다. 팀원이 생기거나 납품을 준비하면 org 와 봇 전용 계정(그 패키지만 쓰기)으로 바꾼다. 만료되면 Mirror 단계가 실패하므로 만료 전에 다시 발급해 `ghcr-mirror.env` 를 바꾸고 `make configure` 로 KV 를 갱신한다. 2026-11-28 W4 실측: main #1 빌드·서명·SBOM, GHCR 사본 `cosign verify`·`verify-attestation` 통과(amd64·arm64), 새 digest 로 바꾼 솔버가 DNS-01 인증서 재발급. 운영자 Mac 수동 빌드 절차와 토큰 만료 갱신은 실측하지 않았다 |
| 도메인 | 로컬 `telos.internal`, `nhncloud` 는 `telos-srep.cloud` (DNS Plus 위임 2026-11-24, 와일드카드 레코드 실측 2026-11-25). 와일드카드 `*.ops`·`*.apps` 와 앵커 A 레코드는 `profiles/nhncloud/dns.toml` |

프로필별 LoadBalancer:

| 프로필 | 방식 |
|---|---|
| `local` | `telos-local` 네트워크에 고정 IP 엣지 프록시(nginx stream, SNI 라우팅)를 두어 대상 환경의 "DNS → LB VIP" 를 흉내 낸다. `*.ops.<도메인>`·`harbor.<도메인>` → mgmt `ops` Gateway, `*.apps.<도메인>` → alpha `public` Gateway, 나머지 → mgmt `public` Gateway. 엣지는 호스트 443 만 열어 브라우저 URL 에 포트가 붙지 않는다. 노드·Pod 는 k3d `--host-alias` 로 같은 이름을 엣지 IP 로 찾는다. Gateway 는 ServiceLB 로 노드 포트(`public` 443, `ops` 8443)를 쓴다. 엣지는 노드 컨테이너 이름을 Docker 내장 DNS 로 주기적으로 다시 해석한다(`resolve`, 10초). 노드 IP 는 재기동 순서에 따라 바뀌기 때문이다 (2026-11-20 실측: 백엔드 IP 변경 10초 안 전환) (라이브 미검증) |
| `reference-vm` | MetalLB(L2) 또는 kube-vip, Gateway 마다 IP |
| `nhncloud` | Gateway(`public`, `ops`)마다 Envoy Gateway Service(`type: LoadBalancer`)를 보고 NKS CCM 이 NHN LB 를 만든다. annotation: TCP 리스너, 프록시 프로토콜, `shared`, LB 이름 `telos-<CLUSTER_ID>-<gateway>`, `keep-floatingip`. FIP 는 Terraform 이 소유하고 `spec.loadBalancerIP` 로 고정한다. TLS 는 Envoy 가 종단한다(LB `TERMINATED_HTTPS` 미사용). LB IP 접근 제어 annotation 이 없어 `ops` 출발지 제한은 Envoy `SecurityPolicy` 로 둔다 (ADR 0024) (라이브 미검증) |
| `target` (그 밖) | 클라우드 LB (예: AWS Load Balancer Controller). Gateway 마다 LB |

### 6.2 스토리지와 백업

| 데이터 | 백업 방법 | Git으로 복원되는가 |
|---|---|---|
| JENKINS_HOME | 영속 볼륨 + 정기 백업. JCasC·Job DSL·플러그인 목록은 Git | 설정은 예, 빌드 이력은 아니오 |
| Argo CD 클러스터 등록 Secret | OpenBao에 원본 보관, 등록 스크립트로 재생성 | **아니오.** 별도 백업 필수 |
| AppProject, Application | Git | 예 |
| 도구 내부 설정 (Harbor 프로젝트·robot, Keycloak realm·client·그룹, OpenBao 정책) | 원하는 상태(Git, 포털 DB)에서 Ansible·프로비저너로 재생성. 생성된 자격 증명은 OpenBao 백업에 포함 | 재생성 (§3.14) |
| PostgreSQL (Keycloak, 포털 배포 기록 등) | 덤프 또는 WAL 백업 | 아니오 |
| Harbor DB와 이미지 저장소 | Harbor DB 덤프 + 저장소 볼륨 스냅샷. 둘을 같은 시점으로 맞춘다 | 아니오 |
| OpenBao | 스냅샷과 unseal 키 분리 보관 | 아니오 |
| 레지스트리 이미지와 서명 | 보존 정책이 현재·직전 정상 digest와 그 서명을 지우지 않는지 확인 | 아니오 |

로컬 볼륨은 노드 장애 시 다른 노드에서 바로 열 수 없다. 공유 스토리지를 쓰거나 복원 절차를 시험한다.

### 6.3 빌드 작업 공간과 캐시

- 체크아웃·테스트 산출물은 Pod 단위로 회수한다. 컨테이너별 CPU·메모리·임시 디스크 요청량과 상한을 둔다.
- 캐시는 세 층이다. 근거와 비교는 [ADR 0015](adr/0015-build-cache-layers.md), `docs/reviews/build-and-registry-cache.md`. [확정]

| 층 | 방식 | 보호 브랜치 빌드 | PR 빌드 |
|---|---|---|---|
| 의존성 프록시 | `package-repository`(Nexus) 미러. 프로필이 역할을 끄면 이 층 없음 | 읽기 | 읽기 |
| 의존성 작업 캐시 | 테넌트 빌드 네임스페이스 캐시 PVC, 생태계별 하위 경로 | 읽기·쓰기 | 읽기 전용 마운트 (`GRADLE_RO_DEP_CACHE` 등) |
| 이미지 레이어 | BuildKit 레지스트리 캐시 → `<tenant>-cache` 프로젝트 | import·export (`cache-rw`) | import 만 (`cache-ro`) |

- 테넌트 사이 공유 금지. 캐시 경로에 자격 증명 파일을 두지 않는다. 캐시는 백업하지 않는다(§6.2).
- 기반·도구 이미지는 레지스트리 캐시(프록시 캐시와 노드 미러)로 받는다. 설계는 검토 문서 §4.4, 적용은 4~5단계. [제안]
- 캐시가 없으면 원본에서 다시 빌드한다. 효과는 콜드·웜 빌드 시간과 저장량으로 판단한다.

### 6.4 드리프트 통제

selfHeal은 클러스터에 직접 적용한 변경을 몇 분 안에 조용히 되돌린다. 되돌린 기록을 남기지 않으면 누가 무엇을 바꿨는지 알 수 없다.

| 분류 | 정의 | 처리 |
|---|---|---|
| expected | 설계상 생성되는 것 (ESO가 만든 Secret, cert-manager 인증서, API 서버 기본값) | 예외 목록을 Git에 두고 `ignoreDifferences`로 처리 |
| tolerated | 범위가 정해진 운영상 차이 (sync 훅 Job, Progressing 상태) | 보고만 |
| unauthorized | 그 밖의 모든 차이 | 알림 후 selfHeal 복구, 기록 |

- **알림과 기록**: Argo CD notifications로 sync 상태 변경을 채널과 로그에 보낸다. `argocd_app_info` 메트릭으로 일정 시간 이상 `Synced`가 아닌 앱을 알린다.
- **고아 리소스**: 모든 AppProject에 `orphanedResources.warn: true`.
- **범위 밖이던 대상 클러스터 애드온** [확정] (2026-11-28, [ADR 0034](adr/0034-target-addon-drift-detection.md). 같은 날 W4 재설치에서 감지·Loki 기록·경보·복구·해제를 실측): Argo CD가 관리하지 않는 대상 클러스터 애드온(cert-manager, Envoy Gateway·Gateway, ESO, Kyverno, 관측 수집기, §3.3.2 1안)은 대상 클러스터 CronJob `telos-drift/telos-addon-drift`(15분)가 **managedFields** 로 점검한다.
  - changed: 허용 목록 밖 관리자(kubectl-edit, kubectl-patch, kubectl-client-side-apply, kubectl scale 등)가 쓴 필드가 있다. status 하위 리소스 갱신은 보지 않는다. 출력은 오브젝트·관리자·필드 이름뿐이고 값은 없다.
  - missing: 마지막 `make configure` 가 기록한 오브젝트 목록(ConfigMap `telos-addon-drift-inventory`)에서 사라진 것.
  - 범위: 애드온 네임스페이스의 오브젝트, 클러스터 범위는 helm 릴리스 네임스페이스가 애드온 네임스페이스인 것, Ansible 이 직접 적용한 이름 목록, Gateway API·Envoy Gateway CRD. Secret 은 보지 않는다(권한도 없다).
  - 읽기 전용(get·list). 서버측 dry-run(`kubectl diff --server-side`)은 쓰기 권한이 필요해 쓰지 않는다. 기준선을 helm 릴리스 Secret 에서 읽지 않는다(Secret 값 접근).
  - 알림: Job 실패 → kube-state-metrics → mgmt Prometheus `TelosAddonDrift`(마지막 성공이 20분보다 오래됨: 드리프트가 남아 있는 동안 계속 울리고, 점검 오류·정지도 같은 경보), CronJob 지표가 없으면 `TelosAddonDriftCheckMissing`. 상세는 Loki `{namespace="telos-drift"}`.
  - 복구는 사람이 원인을 본 뒤 `make configure ADDON_RECONCILE=true` 로 한다. helm 모듈은 values·버전이 같으면 upgrade 를 건너뛰므로 이 플래그가 같은 차트·values 로 helm upgrade 를 다시 실행한다(three-way merge 로 manifest 필드를 되돌림). 직접 적용 오브젝트는 평소 configure 가 되돌린다. 값이 이미 같은 필드와 manifest 밖 필드는 관리자 기록이 남으므로 ADR 0034 Runbook 으로 그 항목 하나만 지운다. `kubectl rollout restart` 의 `restartedAt` 주석만 가진 기록은 무시한다. 자동 복구는 하지 않는다.
  - 한계: 사람이 `helm` 명령이나 허용된 관리자 이름(예: `--field-manager telos-ansible`)으로 바꾼 것은 잡지 못한다. 드리프트 점검은 통제가 아니라 기록이다. 운영자 Mac 에서 같은 판정은 `make drift-check`(MODE=report 로 관리자 이름 확인).
- **인프라 자원(Terraform)** [확정] (2026-11-28, 계획 `infra-solver-backup-drift` T. `make tf-drift` 분류는 같은 날 실측, apply 직전 state 사본과 외부 삭제 재생성 차단은 라이브 미검증): `nhncloud` 의 NKS·노드그룹·FIP·keypair 는 Terraform state 가 기준이다. state 는 운영자 Mac 로컬(ADR 0024)이라 무인 정기 점검은 하지 않고, 운영자가 `make tf-drift PROFILE=nhncloud` 로 본다(읽기 전용 plan, ENV 를 비우면 두 env. 2026-11-28 실측: NHN provider 가 원격 값을 다시 읽어 resource_drift 가 채워진다). 점검 시점은 콘솔 작업 뒤, `tf-apply` 전, 재설치 전후, 그리고 주 1회다.
  - 판정: plan JSON 의 `resource_drift`(Terraform 밖에서 바뀐 것), `resource_changes`(apply 하면 할 일), `checks`(노드 수 `node_count_drift`)를 합쳐 분류한다(`scripts/tf-drift-report.sh`). 바뀐 속성 이름만 출력하고 값은 출력하지 않는다(state 에 kubeconfig 가 있다). 종료 코드 0 할 일 없음, 1 처리할 차이, 2 점검 오류.
  - 보호: `tf-apply` 직전 state 를 `<state 디렉토리>/history/` 에 시각별로 복사한다(0600, 최근 20개). 로컬 backend 의 `.backup` 은 한 세대뿐이다. plan-guard 는 삭제·재생성에 더해 **Terraform 밖에서 지워진 자원을 다시 만드는 create** 도 막는다(FIP 는 주소가 바뀐다). 의도했으면 `ALLOW_DESTROY=1`.
  - 처리(Runbook). 원칙은 "실제 값이 맞으면 코드를 고치고, 코드가 맞으면 apply 로 되돌린다". 어느 쪽인지 원인(누가 콘솔에서 왜 바꿨나)을 먼저 본다. 자동 복구는 하지 않는다.

    | 분류 | 예 | 처리 |
    |---|---|---|
    | 외부 변경·기록만 | 콘솔 업그레이드(`labels.kube_tag`), 애드온, 노드 수(ignore_changes 필드), CCM 이 LB 에 붙인 FIP 연결(`port_id`, `fixed_ip`), 클러스터 상태 필드(`status`, `updated_at`, `node_addresses`) | apply 할 일 없음(종료 코드 0). FIP 연결과 상태 필드는 정상이라 둔다(2026-11-28 실측: 두 env 모두 이 분류만 나옴). 버전은 tfvars `kube_tag` 를 실제 값으로 맞춰 기록한다. 노드 수는 아래 check 실패로 본다 |
    | 외부 변경·되돌림 (update) | 코드가 소유한 속성을 콘솔에서 바꿈 | 코드가 맞으면 `make tf-apply` 로 되돌린다. 바뀐 값이 맞으면 코드·tfvars 를 고치고 `make tf-drift` 가 0 인지 본다 |
    | 외부 변경·되돌림 (재생성) | NKS labels(API 공개, user script, 노드 이미지)처럼 ForceNew 속성 | plan-guard 가 막는다. 재생성은 클러스터 재구축이므로 기본은 코드를 실제 값에 맞추는 것이다. 되돌려야 하면 재구축(§3.17.7, Management 는 R4)으로 계획해서 한다 |
    | 외부 삭제 | FIP·노드그룹·클러스터를 콘솔에서 지움 | FIP: `ALLOW_DESTROY=1 make tf-apply` 로 새로 만들고 새 주소를 `make dns-apply` 와 Gateway `loadBalancerIP`(telos-gitops)에 반영한다. 노드그룹: 다시 만든 뒤 `make bootstrap`(노드 라벨·테인트). 클러스터: 재구축(§3.17.7, Management 는 R4) |
    | 코드 미적용 | tfvars·모듈을 고쳤는데 apply 안 함 | `make tf-plan` 으로 검토하고 `make tf-apply` |
    | check 실패 | 실제 노드 수가 `node_counts` 와 다름, 노드그룹 `*_FAILED` | 콘솔에서 상태를 본 뒤 `node_counts` 를 실제 값에 맞추거나 Resize 를 다시 건다(한 apply 에 한 항목) |
    | state 유실·손상 | Mac 교체, 파일 삭제, apply 중단 | `history/` 의 가장 최근 사본을 `terraform.tfstate` 로 복원하고 `make tf-drift` 로 차이를 본다. 사본 뒤에 만든 자원과 사본이 없을 때는 FIP·keypair·노드그룹을 `import` 블록으로 다시 들인다. NKS 클러스터는 import 하면 labels 결함으로 재생성 plan 이 나오므로(ADR 0024) state 없이 Terraform 으로 다루지 않는다: 그 클러스터는 다음 재구축 때 새로 만든다 |
    | 잠금 남음 | apply 중 강제 종료 | 다른 terraform 프로세스가 없는지 확인한 뒤 `terraform -chdir=terraform/envs/nhncloud/<ENV> force-unlock <잠금 ID>` |

  - 범위 밖: Terraform 밖에서 새로 만든 자원(state 에 없는 `telos-` 자원), CCM 이 만드는 LB, DNS Plus 레코드(`make dns-plan` 이 같은 역할)는 이 점검이 보지 않는다. state 원격화(Object Storage 버저닝, 잠금)는 §8.2 "Terraform 원격 백엔드" 결정을 따른다.
- **범위 밖**: 그 밖에 Argo CD가 관리하지 않는 부트스트랩 구성요소(Management 부트스트랩 Secret, 노드 라벨·테인트)는 드리프트를 볼 수 없다. 이런 구성요소 목록을 따로 두고 버전을 고정해 정기 점검한다.

### 6.5 관측성

| 축 | 수집 항목 |
|---|---|
| Metrics | 빌드 대기열 시간, Agent Pod 생성 시간, 빌드 시간, 빌드 노드 디스크 압력, Argo CD 동기화 지연·실패 수, 클러스터 연결 상태, 토큰 만료까지 남은 시간 |
| Logs | 빌드 ID, 소스 SHA, 이미지 digest, GitOps 리비전을 구조화 키로 남긴다. 토큰·키 값은 마스킹 |
| Tracing | 플랫폼 API 도입 시 OpenTelemetry로 요청 → 빌드 → 배포를 traceId로 연결 |
| 확장 판단 | 대기열이 지속되면 빌드 워커 증설. 플랫폼 API 복제 수는 HPA 적용 여부를 따로 판단 |

관측 스택은 LGTM 중 필요한 것만 쓴다. 1차(메트릭·로그·대시보드·수집기)는 nhncloud 프로필에 [확정] (2026-11-25, ADR 0029, 2026-11-26 무개입 재구축으로 실측). 2차(앱 OTLP 수집, Tempo, Alertmanager·알림 규칙)는 [확정] (2026-11-26, ADR 0030, 같은 날 무개입 재구축 3회차와 `make verify-observe` 로 실측)

| 축 | 구성 | 배치 | 비고 |
|---|---|---|---|
| Metrics | Prometheus (kube-prometheus-stack) | Management 에 저장. 대상 클러스터는 Alloy가 수집해 remote_write. 경로는 Management ops Gateway 의 수집 호스트 `ingest.ops.<도메인>`(`/api/v1/write`, `/loki/api/v1/push`, 2차에 OTLP 경로 셋, 앞단 SSO 예외, 클러스터별 basicAuth, 자격 증명 원본 OpenBao, ADR 0029·0030) | 클러스터 두세 개 규모에서는 Mimir가 필요 없다. 장기 보관·멀티 테넌트가 필요해지면 다시 본다 |
| Logs | Loki 단일 바이너리, 파일시스템 저장 | Management | 빌드 ID·SHA·digest 처럼 값이 많은 키는 라벨이 아니라 structured metadata로 둔다 (카디널리티) |
| 수집기 | Grafana Alloy (OTel Collector 계열) | 각 클러스터 DaemonSet | 대상 클러스터의 유일한 수집기. 메트릭 scrape, 로그, OTLP(메트릭·로그·트레이스)를 받아 Management로 보낸다. Promtail은 지원 종료 |
| Traces | Tempo 단일 바이너리 (`grafana-community/tempo`, Tempo 3.x, Kafka 없음) | Management | 관측 2차(ADR 0030). 트레이스 출처는 샘플 앱·Jenkins, 포털 API 는 포털 작업 때 |
| 알림 | Alertmanager (kube-prometheus-stack 내장, 1 Pod) | Management | 규칙은 PrometheusRule(GitOps). 수신처는 포털 웹훅(D2), 그 전에는 null receiver 이고 운영자는 Grafana 에서 본다 |
| 대시보드 | Grafana | Management, 운영자용. 개발자는 `developer-viewer` 팀 폴더만 (§3.13.8) | |

#### 보관 주기 [확정]

로그·트레이스·메트릭은 **30일** 보관한다. 용량으로 지우는 상한은 Prometheus(`retentionSize`)에만 있다. Loki·Tempo 는 시간 기준으로만 지우므로, 30일이 되기 전에 디스크가 차지 않게 유입 상한과 디스크 사용률 알림으로 막는다(아래 "저장 매체와 디스크 방어"). PVC 크기와 상한 값은 6단계 실측으로 정한다.

| 데이터 | 설정 | 주의 |
|---|---|---|
| 메트릭 | Prometheus `retention: 30d` + `retentionSize: 16GB` (PVC 20Gi 의 약 80%, kube-prometheus-stack `prometheus.prometheusSpec`) | 둘 중 먼저 닿는 조건으로 지운다. PVC 를 늘리면 `retentionSize` 도 같이 고친다 |
| 로그 | Loki `limits_config.retention_period: 720h`, `compactor.retention_enabled: true` | compactor 보관 설정을 켜지 않으면 Loki는 지우지 않는다. 크기 기준 삭제는 없다 |
| 트레이스 | Tempo `compactor.compaction.block_retention: 720h` (차트 값 `tempo.retention`) | 크기 기준 삭제는 없다 |
| 수집기 버퍼 | Alloy WAL | 전송 실패 시 임시 버퍼일 뿐 보관 대상이 아니다 |
| 감사 기록 | 별도 (§3.13.9) | 30일 정책을 적용하지 않는다 |

#### 저장 매체와 디스크 방어

**전제.** Telos 는 서비스·SaaS 회사의 Internal Developer Platform 을 가정한다. 관리형 클라우드의 블록 볼륨과 Object Storage(S3 호환)를 쓸 수 있다고 본다. 기관 Object Storage 가 없고 공용 NAS 를 할당받는 공공 구축형 환경은 대상이 아니다. 그런 환경이 생기면 NAS 를 백엔드로 쓰지 말고, 전용 블록 디스크 위에 자체 S3 호환 저장소를 두는 안부터 본다.

| 단계 | 메트릭 | 로그 | 트레이스 |
|---|---|---|---|
| PoC (지금, 클러스터 2개, 30일) [확정] | Prometheus 블록 PVC 20Gi | Loki 블록 PVC 20Gi, 파일시스템 저장 | Tempo 블록 PVC 10Gi |
| 프로덕션 레디 (Beta·Prod 확보 §3.17, 클러스터 3개 이상, 또는 30일 넘는 보관) [제안] | Mimir 또는 Thanos + Object Storage. Prometheus 는 수집·단기 보관 | Loki 저장소를 Object Storage 로. PVC 는 WAL·캐시만 | Tempo 저장소를 Object Storage 로 |

StorageClass 는 nhncloud `cinder-csi`(블록, RWO, `WaitForFirstConsumer`)다. 관측 데이터는 보관 주기 데이터라 단계와 상관없이 백업하지 않는다(`reviews/management-backup-restore.md`).

| 매체 | 쓰는 곳 | 근거와 관리 부담 |
|---|---|---|
| 블록 PV | PoC 의 세 저장소 전부 | 가장 단순하고 지금 바로 동작한다. 크기를 미리 정해야 하고 차면 쓰기가 실패한다. 볼륨이 AZ 에 묶이고 클러스터를 다시 만들면 데이터가 같이 사라진다 |
| Object Storage | 프로덕션 레디의 로그·트레이스·메트릭 장기 저장 | 사실상 용량 제한이 없고 실제 저장량으로 과금된다. 클러스터를 다시 만들어도 남는다. 넘어갈 때 확인할 것: NHN Object Storage 는 S3 API 로 버전 관리·수명 규칙을 걸 수 없어 삭제는 Loki·Tempo compactor 가 맡는다(`reviews/management-backup-restore.md` §5.4), 관측 버킷 자격 증명은 백업 버킷과 나누고 OpenBao KV → ESO 로만 전달한다, 단가(저장량·요청·전송)는 콘솔 요금 계산기로 확인한다, 같은 프로젝트라 장애 영역이 같다 |
| NAS (NFS) | 쓰지 않는다 | Prometheus 는 TSDB 를 NFS 같은 비 POSIX 파일시스템에 두는 것을 지원하지 않는다. Loki·Tempo 도 잠금·fsync 위험이 있다. 관측에는 RWX 가 필요한 구성 요소가 없고, 할당량 과금이라 실제 사용량보다 비용이 크다 |

**디스크 방어 (PoC)**

| 대상 | 수단 | 상태 |
|---|---|---|
| Prometheus | `retentionSize: 16GB` | 적용 |
| Loki | 유입 상한 `ingestion_rate_mb: 8`, `ingestion_burst_size_mb: 16` | 적용 |
| 세 PVC 공통 | kube-prometheus-stack 기본 규칙 `KubePersistentVolumeFillingUp` (남은 공간 3% 미만, 또는 15% 미만이면서 4일 안에 찰 추세) | 기본 규칙 켜짐 (라이브 미검증) |
| Tempo | 수집 속도 상한 | 없음. 6단계 실측의 일 증가량을 보고 정한다 [제안] |
| PVC 확장 | `cinder-csi` 의 `allowVolumeExpansion` | [미결정] 확인 전. 디스크가 찼을 때 볼륨을 늘릴지, 보관 기간을 줄일지가 이 값에 달렸다 |
| 크기 산정 | 저장소별 일 증가량(GB/일) | 6단계 실측, `docs/profiles/nhncloud.md` 에 기록 |

#### OpenTelemetry 수용 규칙 [확정] (2026-11-26, ADR 0030)

Prometheus 3.x, Loki 3.x, Tempo 모두 OTLP를 직접 받으므로 위 스택은 OTel을 그대로 수용한다. 호환성보다 이름과 카디널리티가 문제이므로 다음을 처음에 정한다.

| 규칙 | 내용 |
|---|---|
| 신호별 단일 경로 | 클러스터 인프라 메트릭은 Prometheus scrape(kube-prometheus-stack 규칙), 앱 메트릭은 OTLP 가 기본이다. push 가 어려운 앱만 차트 `metrics.scrape` 로 Alloy 가 scrape 한다. 한 앱이 두 경로를 함께 쓰지 않는다 |
| 수신 위치 | 앱은 같은 클러스터 Alloy Service(`telos-observability`, 4317·4318)로만 보낸다. 주소는 테넌트 ApplicationSet 이 `global.otlpEndpoint` 로 넣는다(nhncloud). Alloy 는 메트릭을 Prometheus OTLP 수신, 로그를 Loki `/otlp/v1/logs`, 트레이스를 Tempo 로 형식 변환 없이 보낸다 |
| 범위 라벨 | `cluster`·`namespace`·`pod` 는 수집기가 연결 출발지 Pod 기준으로 정하고 앱이 보낸 값을 덮어쓴다. 포털이 팀 범위를 이 라벨로 좁히므로 앱이 다른 팀 네임스페이스를 사칭할 수 없어야 한다 |
| 클러스터 식별 | 수집기가 `k8s.cluster.name` 리소스 속성과 Prometheus `external_labels.cluster` 에 인벤토리 `CLUSTER_ID` 를 넣는다 (§3.3.1) |
| 이름 변환 | Prometheus `otlp.translationStrategy` 는 기본 `UnderscoreEscapingWithSuffixes` 로 고정하고 대시보드를 그 기준으로 만든다. 시간은 초 단위로 보낸다(Spring Boot 는 `management.otlp.metrics.export.base-time-unit=seconds`, 기본 밀리초면 `_milliseconds` 접미사가 붙는다). 앱은 cumulative 로 보낸다(Micrometer 기본). Alloy 의 delta 변환(`otelcol.processor.deltatocumulative`)은 experimental 이라 쓰지 않는다 (2026-11-26) |
| 라벨 승격 | Prometheus는 범위 라벨(`cluster`·`namespace`·`pod`)만 `promoteResourceAttributes` 로 올려 인프라 메트릭과 같은 이름으로 조인한다. `job` 은 `<service.namespace>/<service.name>` = `<테넌트>/<앱>`(표준 앱 차트가 `service.namespace` 에 테넌트를 넣는다). Loki는 `otlp_config` 로 색인 라벨을 1차와 같은 범위로 좁히고 Pod·traceId 같은 변동 값은 structured metadata로 둔다 |
| 마스킹 | 수집기에서 토큰·키·개인정보 속성을 지운다 (§6.8) |
| 자동 계측 | OTel Operator는 Java agent 자동 주입이 필요할 때만 설치한다 |

#### 1차 구현 (nhncloud, ADR 0029)

| 항목 | 값 |
|---|---|
| 역할·네임스페이스 | capability `observability`(provider `lgtm`), 두 클러스터 `telos-observability`. local 프로필은 끈다 |
| 단계 | Prometheus Operator CRD 는 P1(뒤 단계 도구의 ServiceMonitor), 저장·대시보드·수집기는 P6 도구 단계(gateway 라우트 grafana·ingest-* 의 백엔드라 P6 gateway Healthy 판정 전에 올라와야 한다, 2026-11-26), 수집 htpasswd KV 는 P3 |
| Management 신호 | 메트릭은 Prometheus 직접 scrape, Alloy 는 로그만 클러스터 Service 로 Loki 에 |
| Grafana | `grafana.ops.<도메인>`, ops 앞단 SSO + Keycloak OIDC 역할 매핑(`telos-operators` Admin, `telos-viewers` Viewer). `developer-viewer` 폴더는 후속 |
| 도구 메트릭 | Argo CD, Jenkins(prometheus 플러그인), Harbor(`metrics`), Keycloak ServiceMonitor |
| 취약점 | Harbor Trivy. 테넌트 프로젝트는 push 시 자동 스캔(프로비저너), Alpha 는 차단 없음(§3.12.2) |
| NKS 관리형 제어면 | etcd·scheduler·controller-manager 는 scrape 하지 않는다(관리형) |

#### 2차 구현 (nhncloud, ADR 0030)

| 항목 | 값 |
|---|---|
| 범위 | 앱 OTLP 수집(두 클러스터 Alloy), Tempo, Alertmanager·알림 규칙, 샘플 앱·Jenkins 계측. 포털 `observe` 모듈·웹훅 수신·FE 는 OSS 도구 구축이 끝난 뒤 한 번에 (2026-11-26 사용자 결정) |
| alpha 경로 | `ingest.ops` 에 OTLP 경로 셋(Prometheus `/api/v1/otlp/v1/metrics`, Loki `/otlp/v1/logs`, Tempo `/v1/traces`), 1차와 같은 basicAuth, POST 만 |
| 클러스터 안 OTLP | 인증 없음. 출발지 Pod 를 못 찾은 신호는 버리고, 범위 라벨은 출발지 Pod 로 정한다. 앱 네임스페이스는 egress 를 막지 않아 NetworkPolicy 변경이 없다 |
| Tempo | mgmt-kr1, 블록 PVC, `tempo.retention: 720h`, metrics-generator 끔(span 메트릭은 앱 SDK 메트릭과 겹친다), 단계 P6 |
| Alertmanager | 1 Pod, null receiver. 알림 라벨에 `cluster`·`namespace` 를 남겨 포털 웹훅이 팀·앱을 찾게 한다 |
| 알림 규칙 | 앱 골든 시그널(오류율, p95 지연, 재시작), 플랫폼(Argo CD 동기화 실패·지연, 클러스터 연결, 빌드 대기열, 토큰 만료) |
| 제외 | Argo CD notifications(수신처가 포털 웹훅), OTel Operator·Java 에이전트, Grafana `developer-viewer` 폴더 |

요청 → 빌드 → 배포 추적의 출처: 샘플 앱(Micrometer OTLP·Tracing, 관측 2차), Jenkins(OpenTelemetry 플러그인, 관측 2차), 포털 API(Boot OTel 스타터, 포털 관측 작업 때. 응답 `traceId` 가 이 트레이스 ID 다, ADR 0023 갱신, 라이브 미검증), Argo CD(OTLP 트레이스 내보내기, 미정).

로컬 프로필(24 GB Mac)에서는 관측 스택을 Harbor·빌드와 동시에 올리지 않는다. 6단계 시점 실측으로 Docker 메모리 증설 여부를 정한다.

#### 포털 조회 규칙 [확정] (계획 `portal-observe-mgmt-delivery`, 2026-11-27 nhncloud 실측. 범위 격리는 테넌트 ID 접두 규칙(ADR 0008 갱신)에 기댄다)

개발자의 관측 주 경로는 포털이다. 포털 API(`observe` 모듈)가 관측 백엔드를 대신 조회하고, 브라우저는 백엔드에 직접 붙지 않는다.

| 항목 | 규칙 |
|---|---|
| 범위 | 서버가 범위 라벨 `cluster="<CLUSTER_ID>"`, `namespace="app-<team>-<app>"` 를 붙인다. 인가는 TRN `trn:telos:<논리 환경>:<team>:app/<app>` (§3.13.4) |
| 질의 | 포털이 정해 둔 패널·질의 템플릿과 검사된 매개변수(기간, Pod 이름, 수준, 키워드, traceId)만 받는다. 임의 PromQL·LogQL·TraceQL 은 받지 않는다. 키워드·Pod 이름은 이스케이프해 값으로만 넣는다 |
| 기간 | 한 번에 최대 7일, 보관(30일) 밖은 거부. step 은 서버가 점 수 상한으로 정한다 |
| 상한 | 로그 한 번에 500줄, 줄 8 KiB. 도구별 동시 상한과 타임아웃, 실패는 그 패널만 실패(502) |
| 저장 | 로그 본문·트레이스는 포털 DB 에 저장하지 않는다. 결과 캐시는 메모리 30초. 알림은 저장(§3.11.3) |
| 감사 | 조회마다 사용자, 액션, TRN, 기간 |
| 백엔드 접근 | 클러스터 안 Service 주소. `telos-observability` 인입은 NetworkPolicy 로 포털, Grafana, 수집기, 관측 구성 요소 사이만 허용한다(팀 범위 우회 방지) |
| 끄기 | 관측 조회는 기능 플래그로 배포·런타임 조회와 따로 끈다 |

### 6.6 관리 평면 장애 원칙

- Management가 멈추면 **신규 빌드와 배포만 멈추고** 대상 클러스터 워크로드는 그대로 둔다. Management 헬스를 이유로 대상 워크로드를 지우거나 옮기지 않는다.
- 복구는 속도보다 **중복 변경 방지**가 우선이다. 순서는 R4를 따른다.
- 대상 클러스터 하나가 단절되면 그 클러스터 대상 작업만 멈춘다.
- 가용성 목표(RTO·RPO)는 수치를 정하기 전까지 "HA 완료"로 표시하지 않는다. 수치 없이 목표를 적지 않는다.

### 6.7 구축·검증 기록 규약

실패가 나면 아래 네 칸을 채워 남긴다. 판별자는 같은 증상이 다시 났을 때 원인을 구분하는 근거가 되고, 쌓이면 §5 표와 회귀 점검 항목으로 옮긴다.

| 날짜 | 사건 (증상) | 실제 원인 | 판별자 (비슷한 원인과 구분하는 법) | 회귀 점검 |
|---|---|---|---|---|

### 6.8 보안 체크리스트

- [ ] Jenkins Controller의 Pod 관리 권한이 빌드 네임스페이스(`telos-build-*`)로 제한된다.
- [ ] 테넌트 빌드 네임스페이스끼리 네트워크가 차단된다.
- [ ] Agent에서 Alpha API, Argo CD API, 플랫폼 관리 서비스로의 접근이 차단된다.
- [ ] PR·외부 기여 빌드에는 게시·서명·GitOps 자격 증명이 주입되지 않는다. PR Jenkinsfile 에서 게시 단계를 직접 호출해도 발급이 거부된다(§3.13.10 E1).
- [ ] 게시 자격 증명이 Jenkins Credentials 스토어(폴더·전역)에 없다. Agent Pod 용 OpenBao 역할이 없다.
- [ ] OpenBao root 토큰이 평상시 존재하지 않는다(R5).
- [ ] 게시 단계 토큰은 짧은 수명이고 저장소·레지스트리 프로젝트 단위 권한이다.
- [ ] Argo CD의 대상 클러스터 계정이 cluster-admin이 아니고, 클러스터 Secret에 CA가 있으며 `insecure`가 꺼져 있다.
- [ ] `default` AppProject를 쓰는 Application이 없다. 사용자 앱 프로젝트는 클러스터 범위 리소스가 금지다.
- [ ] Beta·Prod 경로는 봇이 PR만 열 수 있다.
- [ ] 대상 클러스터가 서명되지 않은 이미지와 digest 없는 참조를 거부한다.
- [ ] 호스트 Docker 소켓, 특권 컨테이너, hostPath가 차단된다.
- [ ] Git에는 Secret 참조만 있다. 로그·캐시·이미지 레이어에 인증정보가 남지 않는다.
- [ ] 클러스터 토큰과 kubeconfig가 Git, CI 로그, 채팅, 티켓에 남지 않는다.
- [ ] Keycloak 그룹 매핑이 없는 사용자는 Argo CD·Jenkins 권한이 없다.
- [ ] 사용자에게 OSS 도구 계정, API 토큰, kubeconfig를 발급하지 않는다. 사용자 자격 증명은 Keycloak 토큰 하나다.
- [ ] 사람 ID와 머신 ID가 분리되어 있다. 머신은 장기 정적 키 대신 OpenBao 동적·단기 자격 증명을 쓴다.
- [ ] 정책은 기본 거부, 명시적 거부 우선이다. 정책·바인딩 변경은 PR 리뷰를 거친다.
- [ ] 포털 메뉴 숨김에 기대지 않고 모든 API 요청에서 인가를 다시 평가한다.
- [ ] 운영자 계정은 MFA를 쓴다. break-glass 자격 증명은 OpenBao에 있고 꺼낼 때 감사 기록이 남는다.
- [ ] 관측 데이터 30일 삭제가 감사 기록 원본을 지우지 않는다.
- [ ] 서로 신뢰하지 않는 조직의 코드를 같은 Management에서 빌드할 경우, 전용 노드만으로 충분한지 검토하고 필요하면 빌드 클러스터를 분리한다.

---

## 7) 구축 순서, 완료 기준, Runbook

### 7.1 구축 순서

| 단계 | 범위 | 다음 단계로 넘어갈 기준 |
|---|---|---|
| 1 | 두 클러스터, `CLUSTER_ID`, 노드 역할, 네트워크, 스토리지 | 두 클러스터의 API·자격 증명이 분리되고, 테스트 Pod가 의도한 노드에만 배치된다. NetworkPolicy가 실제로 집행된다 |
| 2 | Jenkins, Kubernetes Plugin, GitHub 연동 | 정상·실패 빌드 모두 Agent가 회수된다. 두 번째 동시 요청은 한도에 따라 대기한다. Agent에서 대상 클러스터 접근이 막힌다 |
| 3 | 테스트, 이미지 빌드, Harbor | 성공한 소스 SHA에 대응하는 index digest를 Harbor에 기록하고 Alpha 의 테넌트 앱 네임스페이스가 그 테넌트 pull robot(imagePullSecret)으로 pull한다. 테스트 실패 시 GitOps 변경이 없다. 메모리 재측정 |
| 4 | GitOps 저장소, Argo CD, **AppProject 먼저**, 범위 제한 클러스터 등록, Alpha 앱 | 소스 변경 한 건으로 Alpha 응답이 바뀐다. Git revert로 이전 digest 복귀를 확인한다. `tenant-<tenant>` 프로젝트로 클러스터 범위 리소스와 표준 차트 밖 kind 생성이 거부된다 |
| 5 | 서명·검증, 인증·비밀 관리, Telos 포털 MVP | 서명 없는 이미지가 Alpha에서 거부된다. 사용자가 **OSS 도구 화면에 들어가지 않고 포털에서만** 저장소 연결, 빌드, 배포 추적, 롤백 요청, 런타임 상태(Pod·이벤트·최근 로그) 확인을 끝낸다. 허용되지 않은 앱·환경 요청은 거부되고, 메뉴·버튼이 §3.13.5 규칙대로 숨김·비활성된다. 포털은 BE·FE 별도 이미지로 같은 파이프라인을 거쳐 Management 에 배포된다. 팀 단위 도구 설정을 프로비저너가 넘겨받고 임시 Ansible 팀 단위 역할을 삭제한다 |
| 6 | 드리프트 알림, 캐시, 관측, 백업 복구 | 수동 변경이 알림과 기록으로 남는다. 캐시 전후 시간, 대기열, 백업 복구 시간을 기록한다. 메모리 재측정. Beta·Prod 등록 전에 승인자·권한·RTO·RPO를 정한다 |

### 7.2 Runbook

**R1. 배포 롤백**

자동 동기화를 켠 Application은 `argocd app rollback`이 막혀 있다. 롤백은 Git으로 한다.

```bash
# GitOps 저장소에서 문제 커밋을 되돌린다 (values-image.yaml 변경 커밋)
# 테넌트 저장소 telos-gitops-<tenant> 에서
git log --oneline -- apps/<app>/envs/alpha/values-image.yaml
git revert <문제 커밋>
git push origin main          # Alpha 는 봇과 같은 경로. Beta/Prod 는 PR
# 확인 (이전 배포 태그·digest 로 돌아간다, §4.4.1)
argocd app get <tenant>-<app>-alpha --refresh
kubectl --context telos-<profile>-alpha -n app-<tenant>-<app> get pods \
  -o jsonpath='{range .items[*]}{.status.containerStatuses[*].imageID}{"\n"}{end}'
```

⚠️ DB 스키마가 함께 바뀐 배포는 이미지 롤백만으로 복구되지 않는다. 호환성과 데이터 복구 절차를 따로 확인한다.

**R2. break-glass (긴급 직접 변경)**

1. 기록을 먼저 연다: 누가, 무엇을, 왜, 언제까지.
2. 해당 Application의 자동 동기화를 끈다. 정확한 방법은 사용 중인 Argo CD 버전 문서로 확인한다.
3. 클러스터에 변경을 적용한다.
4. **같은 변경을 Git에 커밋하고 push한다.** 로컬 커밋만으로는 반영되지 않는다.
5. 자동 동기화를 다시 켜고 Synced·Healthy를 확인한 뒤 기록을 닫는다.

**R3. 대상 클러스터 토큰 회전**

1. 대상 클러스터에서 같은 SA로 새 토큰을 만든다. 기존 토큰은 아직 지우지 않는다.
2. OpenBao `kv/clusters/<CLUSTER_ID>/argocd` 의 `config`(bearerToken)를 새 토큰으로 바꾼다. 로컬 프로필은 새 토큰 파일을 두고 `make configure` 를 돌리면 이관 역할이 KV 를 갱신한다.
3. Management 의 클러스터 Secret 은 ESO 가 갱신한다(`ExternalSecret cluster-<id>`, 기본 1시간 주기. 즉시 반영은 `force-sync` 주석).
4. Argo CD에서 클러스터 연결 상태와 시험 동기화를 확인한다.
5. 확인이 끝난 뒤에만 이전 토큰을 폐기한다. 유출이 의심되면 순서를 바꿔 **먼저 폐기**하고 클러스터를 `quarantined`로 둔다.

**R4. Management 복구 순서**

1. **격리**: Jenkins 신규 빌드를 막고 Argo CD 자동 동기화를 멈춘다. Alpha 워크로드는 건드리지 않는다.
2. **상태 복원**: 제어 평면 데이터 저장소 → PostgreSQL → OpenBao(unseal) → JENKINS_HOME 순서로 복원한다.
3. **자격 증명 복원**: Argo CD 클러스터 Secret을 OpenBao 원본으로 재생성한다. AppProject·Application은 Git에서 다시 동기화된다.
4. **읽기 확인**: Alpha 연결, 각 Application의 대상 리비전과 실제 상태를 비교한다. 이 단계에서는 쓰지 않는다.
5. **재개**: 시험 배포 한 건이 끝까지 통과한 뒤 자동 동기화와 빌드를 다시 연다.

**R5. OpenBao 초기화와 부트스트랩 신원 전환** (라이브 미검증)

1. **초기화**: `bao operator init` 으로 unseal 키와 root 토큰을 받는다. 로컬 프로필은 `$HOME/.telos/local/openbao/` (0700, 파일 0600)에 둔다. 대상 환경은 unseal 키를 여러 보관자에게 나누고 root 토큰과 다른 곳에 둔다. 화면·로그·셸 기록에 남기지 않는다.
2. **관리자 정책 토큰 발급**: root 로 정책 `telos-bootstrap`(인증 마운트·엔진·플랫폼 정책 관리)과 그 정책의 기한 있는 토큰을 만든다. 이후 Ansible 기반 설정은 이 토큰만 쓴다.
3. **root 폐기**: `bao token revoke` 로 root 토큰을 폐기하고 로컬 사본을 지운다.
4. **Keycloak 이후 전환 (5-3)**: OIDC auth 마운트를 켜고 `telos-viewers`·`telos-operators` 그룹에 정책을 묶는다. AppRole `telos-ansible` 을 만들고 secret_id 발급 권한만 `telos-operators` 에 준다(ADR 0020). 운영자 OIDC 로그인과 AppRole 로 Ansible 재실행(`changed=0`)을 확인한 뒤 `telos-bootstrap` 토큰을 폐기한다. 구현(2026-11-18): `make configure` 앞에서 `scripts/openbao-ansible-login.sh` 가 운영자 OpenBao 세션(OIDC, 8시간, `$TELOS_STATE_DIR/openbao/operator-token` 0600)을 확인하고 없으면 `bao login -method=oidc` 로 브라우저 로그인을 띄운다. 그 세션으로 `auth/approle/role/telos-ansible/secret-id` 를 응답 래핑(15분)으로 발급해 파일로 넘기고, Ansible 이 풀어 로그인한 뒤 실행 끝에 토큰을 폐기한다. `TELOS_OPENBAO_AUTH=approle` 은 bootstrap 토큰이 남아 있어도 AppRole 로 돈다(전환 확인용). 실측: viewer 는 secret_id 발급 403, operator 는 200, 둘 다 KV 비밀값·정책 읽기 403, 그룹 없는 사용자는 로그인 거부. AppRole 경로 configure 2회 연속 `changed=0`. 로컬 프로필은 2026-11-18 `telos-bootstrap` 토큰을 폐기했다(root 도 없음). nhncloud 는 재설치마다 같은 절차를 `make openbao-bootstrap-revoke CONFIRM=yes` 로 한다(§3.13.7, 2026-11-28).
5. **root 가 다시 필요할 때**: `bao operator generate-root` 로 unseal 키 보관자 정족수를 모아 재생성한다. break-glass(R2)처럼 기록을 먼저 열고, 작업 후 즉시 폐기한다.

---

## 8) 대안 및 트레이드오프

### 8.1 주요 대안

| 결정 | 이 설계의 선택 | 대안 | 대안을 고를 때 |
|---|---|---|---|
| Argo CD 배치 | Management 하나 (hub-spoke) | 클러스터마다 Argo CD | Prod 격리가 중요하거나 Management 침해 시 영향 범위를 줄여야 할 때. 대신 인스턴스 운영과 상태 취합 화면이 따로 필요 |
| digest 반영 주체 | CI 봇이 GitOps 커밋 | Argo CD Image Updater | CI에서 Git 쓰기 권한을 없애고 싶을 때. 순서 역전 처리와 감사 추적이 도구 동작에 묶이고, 소스 SHA 연결이 약해진다 |
| 이미지 빌드 | rootless BuildKit | Kaniko 계열, Buildah | seccomp 완화가 어려운 환경. 원본 Kaniko의 유지보수 상태를 채택 전에 확인한다 |
| 서명 방식 | cosign 키 기반 (OpenBao·KMS) | keyless (OIDC 신원) | CI가 OIDC 신원을 발급할 수 있는 환경(GitHub Actions 등)으로 옮길 때 |
| OpenBao 인증 | JWT auth | Kubernetes auth, AppRole | Kubernetes auth: 토큰 폐기의 즉시 반영이 중요할 때. AppRole: 클러스터 밖 자동화(대상 환경의 Terraform·Ansible 러너 등)가 OpenBao 를 써야 할 때. secret_id 전달 경로를 함께 설계한다 |
| 게시 자격 증명 발급 주체 | Jenkins Controller 가 받아 게시 단계에 주입 (§3.13.10) | 빌드 신원 기반 발급(Jenkins 가 빌드별 OIDC 토큰을 내고 OpenBao 가 `bound_claims` 로 브랜치 확인), 보호 브랜치 전용 SA | 테넌트별로 Controller 를 나누지 않으면서 Controller 권한을 줄여야 할 때. Jenkins OIDC 발급 플러그인의 claim 구성과 성숙도를 먼저 실측한다 |
| Keycloak 기반 설정 도구 | Ansible `community.general.keycloak_*` | keycloak-config-cli, Terraform Keycloak provider | realm 전체를 파일 하나로 선언·비교하고 싶을 때 keycloak-config-cli. Terraform 층에 IAM 을 모을 때 provider |
| 빌드 격리 | 전용 노드 + 테인트 | 별도 빌드 클러스터, 조직별 Controller | 서로 신뢰하지 않는 조직의 코드를 빌드할 때 |
| 외부 노출 구현체 | Gateway API + Envoy Gateway (ADR 0010) | Traefik, Istio(Gateway만), Cilium Gateway | Traefik: 메모리가 가장 큰 제약일 때. Istio: 메시 도입이 확정될 때. Cilium: CNI 를 교체할 때. 라우트는 그대로 두고 GatewayClass·Gateway 만 바꾼다 |
| 포털 인가 평가 | 포털 내장 평가기 + CEL 조건식 | Kyverno Authz Server(HTTP 모드), Cedar, OPA | Kyverno: 도구 수 줄이기가 최우선이고 HTTP 모드가 안정화됐을 때. Cedar: 정책 변경의 정적 분석이 필요할 때. OPA: 조건이 많은 ABAC나 다른 시스템과 정책을 공유할 때 |
| 사용자 권한 모델 | 단일 자격 증명 + 포털 중앙 정책 (ADR 0005) | 사용자 토큰을 도구에 그대로 전달 (도구별 OIDC 연동, token exchange) | 사용자가 도구 UI·API를 직접 써야 하는 요구가 생길 때. 도구마다 권한 매핑을 따로 맞춰야 하고 정책 원본이 흩어진다 |
| 배포 정의 형식 | Helm 차트 + Git values (ADR 0004) | Kustomize, Helm + Kustomize 후처리 | upstream 차트가 없는 도구가 대부분이거나, 차트가 노출하지 않는 필드를 자주 패치해야 할 때 |
| 메트릭 저장 | Prometheus (대상 클러스터는 Alloy remote_write) | Mimir, Thanos, VictoriaMetrics | 장기 보관·멀티 테넌트가 필요하거나 프로덕션 레디로 가면 Mimir나 Thanos(Object Storage, §6.5 저장 매체). 메모리가 가장 큰 제약이면 VictoriaMetrics. 단 단일 노드판은 블록 디스크 전용이다 (ADR 0029) |
| 로그 저장 | Loki 단일 바이너리 | VictoriaLogs, OpenSearch(EFK) | 전문(full-text) 검색이 핵심이면 OpenSearch. 메모리 절감이 우선이면 VictoriaLogs. 단 블록 디스크 전용이고 질의 언어가 LogsQL 이라 포털 `observe` 질의 템플릿을 다시 만들어야 한다 (ADR 0029) |
| 수집기 | Grafana Alloy | upstream OTel Collector(contrib) | 백엔드를 LGTM 밖으로 옮길 가능성이 클 때. 앱 계측은 OTLP 표준이라 수집기를 바꿔도 그대로 쓴다 |

### 8.2 미결정 사항과 선택 기준

| 결정할 것 | 선택 기준 |
|---|---|
| 대상 환경 호스트·배포판 (`nhncloud` 밖의 환경, `nhncloud` 는 ADR 0024 로 NKS 확정) | 빠른 로컬 검증은 k3d·kind, VM 참조 구성은 k3s, 노드·CNI 운영까지 직접 맡으면 kubeadm, 클라우드는 관리형(EKS 등). 실제 배포 대상이 정해지면 그 환경의 운영 주체·네트워크·스토리지에 맞춘다 |
| Terraform 원격 백엔드 | `nhncloud` 는 로컬 state(`$HOME/.telos/nhncloud/terraform/`)로 시작하고, IaC 계정으로 바꿀 때 NHN Object Storage(버저닝)로 옮긴다 (ADR 0024). 잠금 지원은 그때 확인한다 |
| Harbor 저장소와 볼륨 | 저장 이미지 수, 백업 공간, 노드 이동 필요성으로 StorageClass와 이미지 저장소(볼륨 또는 S3 호환 저장소)를 정한다 |
| Beta·Prod 취약점 차단 수치 | 구축 보류(§3.17). 수단은 취약점 attestation + Kyverno(§3.17.4) [제안]. 차단 심각도 Critical 을 출발점으로 기반 이미지 CVE 로 배포가 막히는 빈도와 허용 목록 운영 부담을 본다 |
| 운영자 kubectl 직접 접근 규칙 | §3.13.6 표. 기본 조회 전용, 권한 상승은 break-glass, 사람별 신원과 감사. kubectl OIDC 도입(6단계 이후)과 Beta·Prod 등록 전에 정한다 |
| 선택 역할의 구현체 | `package-repository`(Nexus 에디션 상한), `code-quality`(SonarQube 에디션) 채택 여부와 시점 (§3.16.4) |
| 환경별 승인 | Beta·Prod 보호 브랜치 승인자, Prod 자동 동기화·prune 허용 여부. 기준은 배포 속도, 변경 감사, 장애 영향 범위. 적용안은 §3.17.2·§3.17.3 [제안], 클러스터 확보 때 확정 |
| 동시 빌드·가용성 | 대표 프로젝트의 빌드 시간과 자원 피크로 동시 실행 한도 결정. Beta·Prod는 RTO·RPO 수치부터 정하고 제어 평면·워커·저장소 중복성을 산정. 출발 수치는 §3.17.7 [제안] |
| 서비스 메시 (Istio) | 지금은 도입하지 않는다. 첫 워크로드가 상태 없는 서비스 하나이고, 서비스 간 통신 제한은 NetworkPolicy로 이미 집행된다(1단계 검증). 도입 조건: Beta·Prod 등록 시 서비스 간 mTLS 의무화나 트래픽 비율 카나리가 요구사항이 될 때. 도입한다면 대상 클러스터에만 ambient 모드로 넣고, Management(CI)에는 넣지 않는다(sidecar가 Agent Pod 종료를 막을 위험). 대비로 Ingress는 Gateway API 구현체로 고르고, 카나리만 필요하면 Argo Rollouts를 먼저 검토한다. 카나리·블루그린은 Argo Rollouts 로 정했다(§4.5, ADR 0035). 메시를 도입하면 트래픽 라우터만 바꾼다 |
