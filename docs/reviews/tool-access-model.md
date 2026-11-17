# 검토: OSS 도구 공통 권한 체계

- 날짜: 2026-11-17
- 상태: 결정 (2026-11-17). §6 의 Q1~Q5 를 정해 design.md §3.13.8 과 [ADR 0017](../adr/0017-tool-access-model.md) 에 옮겼다. §4 대응표의 (라이브 미검증) 항목은 5-3·5-4 착수 때 실측한다.
- 관련: design.md §3.11.4, §3.12.1, §3.13.2, §3.13.4, §3.13.6, §3.13.7, §3.13.8, §3.14, ADR 0005·0007·0016
- 표기: `[제안]`, `[미결정]`, `(라이브 미검증)` 은 design.md §2.1 규약을 따른다.

## 1. 목적

- Jenkins, Argo CD, Harbor, Grafana, OpenBao, Keycloak, GitHub, Kubernetes 의 권한을 **같은 주체 분류와 같은 권한 수준**으로 정한다. 도구마다 따로 정하면 포털 MVP 가 도구 계정을 부를 때 권한 가정이 도구마다 달라진다.
- 5단계에서 도구에 Keycloak OIDC 를 붙이기 전에 "누가 어느 도구에서 무엇을 하는가" 를 한 표로 고정한다.
- 지금은 각 도구의 관리자 계정 하나로 혼자 쓰지만, 그 상태에서 목표 상태로 가는 차이를 단계별로 보인다.

## 2. 배경 (2026-11-17 실측)

| 도구 | 사람 로그인 | 머신 계정 | 권한 모델 |
|---|---|---|---|
| Jenkins | `admin` 하나 (다른 사용자 레코드 `songs4805`, `verify` 는 비밀번호 없는 SCM 작성자 기록) | 없음. 시스템 범위 SSH deploy key 2개 | `FullControlOnceLoggedIn`. 로그인하면 Replay·스크립트 콘솔까지 전부 |
| Argo CD | `admin` (`admin.enabled: true`) | 대상 클러스터 토큰, 저장소 키 3개, 차트 robot | `policy.default: ""`, `policy.csv` 비어 있음 |
| Harbor | `admin` (모든 프로젝트 `projectAdmin`) | 프로젝트 robot: `platform`·`team-sample` 의 `ci-push`·`pull`, `telos-charts` 의 `publish`·`argocd`. 시스템 robot 없음 | `db_auth`, 자가 가입 꺼짐 |
| Keycloak, OpenBao, Grafana | 미설치 (5·6단계) | | |

이미 정한 원칙 (design.md): 사람은 Keycloak, 머신은 OpenBao (ADR 0005). 개발자에게는 어떤 도구 역할도 주지 않는다 (§3.13.8). 포털은 도구별로 다른 계정을 쓴다 (§3.11.4). 시스템 수준 설정은 Ansible, 팀 단위 설정은 프로비저너 (ADR 0007).

## 3. 공통 체계

### 3.1 권한 수준 [제안]

모든 도구의 권한을 아래 다섯 수준 중 하나로 부른다. 도구별 구현은 §4 에서 대응시킨다.

| 수준 | 의미 | 예 |
|---|---|---|
| `none` | 접근 없음. 모든 주체의 기본값 | |
| `read` | 상태·로그·결과 조회. 비밀값 조회는 포함하지 않는다 | 빌드 로그, Application 상태, 이미지 목록 |
| `operate` | 정해진 운영 동작 실행. 원하는 상태(Git, 도구 설정)는 바꾸지 않는다 | 빌드 실행·중단, refresh·sync, 스캔 실행 |
| `configure` | 도구 설정·오브젝트 변경 | Job 정의, 프로젝트·robot 생성, 정책 |
| `admin` | 전체. 비밀값 조회, 스크립트 실행 포함 | Jenkins 스크립트 콘솔, OpenBao root |

규칙:

- 사람에게는 최대 `operate` 까지만 준다. `configure` 는 Git 이나 Ansible·프로비저너를 거친다. `admin` 은 break-glass 로만 쓴다.
- 머신에게는 하는 일에 필요한 최소 수준을 주고, 가능하면 테넌트·프로젝트 범위로 좁힌다.
- `read` 에 비밀값 조회를 넣지 않는다. 비밀값은 OpenBao 가 원본이고 도구 UI 로 보지 않는다.

### 3.2 주체 분류 [제안]

| # | 주체 | 신원 | 자격 증명 위치 | 최대 수준 |
|---|---|---|---|---|
| P1 | break-glass | 도구별 로컬 관리자 1개 | OpenBao (꺼낼 때 감사 기록, 사용 후 회전) | `admin` |
| P2 | 운영자 | Keycloak 그룹 `telos-viewers`(`read`), `telos-operators`(`operate`) | 사람 OIDC 세션 | `operate` |
| P3 | 포털 API | 도구별 머신 계정, 조회용과 실행용 분리 | OpenBao | `operate` (도구별로 다름) |
| P4 | 프로비저너 | 도구별 머신 계정 | OpenBao | `configure` (팀 단위 오브젝트만) |
| P5 | Ansible 기반 설정 | 도구 관리자 자격 증명 (부트스트랩 시) | OpenBao (R5 이후) | `admin` (실행 시점에만) |
| P6 | CI·CD 머신 | Jenkins Controller SA, Argo CD SA, ESO SA | 클러스터 SA → OpenBao JWT (ADR 0016) | 하는 일 단위 |
| P7 | 테넌트 robot | 테넌트별 robot (`ci-push`, `pull`, `cache-rw`, `cache-ro`) | OpenBao → ESO 또는 게시 단계 주입 | 테넌트 프로젝트 범위 |
| P8 | 개발자 | Keycloak 사용자, 그룹 = 팀 | 사람 OIDC 세션 | 기본 `none`. 팀이 `developer-viewer` 를 연 도구만 팀 범위 `read` (§3.3) |

```mermaid
flowchart LR
    subgraph people ["사람 (Keycloak)"]
        Dev["P8 개발자"]
        Op["P2 운영자"]
    end
    subgraph machines ["머신 (OpenBao)"]
        Portal["P3 포털 API"]
        Prov["P4 프로비저너"]
        Ans["P5 Ansible"]
        CICD["P6 CI·CD"]
        Robot["P7 테넌트 robot"]
    end
    BG["P1 break-glass"]
    Tools["OSS 도구 (Jenkins, Argo CD, Harbor, Grafana, OpenBao, Keycloak)"]

    Dev -->|"포털 (주 경로)"| Portal
    Dev -.->|"developer-viewer, 팀 범위 read"| Tools
    Op -->|"OIDC SSO, operate 까지"| Tools
    Portal -->|"read, operate"| Tools
    Prov -->|"configure (팀 단위)"| Tools
    Ans -->|"admin (기반 설정)"| Tools
    CICD -->|"하는 일 단위"| Tools
    Robot -->|"테넌트 프로젝트"| Tools
    BG -.->|"admin (기록 후)"| Tools
```

## 4. 도구별 대응 [제안]

### 4.1 사람과 break-glass

| 도구 | P1 break-glass | P2 운영자 `read` (`telos-viewers`) | P2 운영자 `operate` (`telos-operators`) | P8 개발자 |
|---|---|---|---|---|
| Jenkins | `oic-auth` escape hatch 계정 1개 (OIDC 로 전환하면 로컬 계정 로그인이 막히므로) (라이브 미검증) | `matrix-auth`: Overall/Read, Job/Read, Job/Workspace 제외 | + Job/Build, Job/Cancel. **Job/Configure, Run/Replay, Overall/RunScripts, Credentials/View 는 주지 않는다** (ADR 0016) | 열지 않음 |
| Argo CD | `admin` 계정. 평시 `admin.enabled: false`, break-glass 때 Git 변경으로 켬 | `role:readonly` | 프로젝트별 `applications, get/sync` 와 refresh. `update`, `delete`, `override`, `exec` 는 주지 않는다 (원하는 상태는 Git) | `developer-viewer`: 테넌트 AppProject 조회 role |
| Harbor | `admin` (끌 수 없음, 비밀번호를 OpenBao 에 두고 회전) | §6 Q4 | 스캔 실행. 프로젝트·robot 생성은 프로비저너 | `developer-viewer`: 테넌트 프로젝트 `limitedGuest` |
| Grafana | 로컬 `admin` (로그인 폼 숨김) | `Viewer` | `Editor` (Explore 용). 대시보드는 ConfigMap 이라 UI 변경이 원본을 바꾸지 않는다 | `developer-viewer`: 팀 폴더 `Viewer` (6단계) |
| OpenBao | root 재생성 (`generate-root`, R5) | 메타데이터 목록 (`list`), 비밀값 `read` 없음 | 정해진 경로 회전 (R3 의 `kv/clusters/*` 쓰기 등) | 접근 없음 |
| Keycloak | `master` realm 관리자 | `telos` realm 사용자·그룹 조회 (`view-users`) | 없음. 그룹·구성원은 프로비저너, client 는 Ansible | 자기 계정만 |
| Kubernetes | 프로필 관리자 kubeconfig (§3.13.6 규칙은 6단계) | `view` 성격 ClusterRole | 플랫폼 네임스페이스 쓰기 | 6단계 이후 선택 |
| GitHub | 저장소 소유자 계정 | 저장소 읽기 | 보호 브랜치 승인자 (환경별 승인, §8.2) | 자기 팀 저장소 (GitHub 권한) |

### 4.2 머신

| 도구 | P3 포털 조회 | P3 포털 실행 | P4 프로비저너 | P6 CI·CD | P7 테넌트 robot |
|---|---|---|---|---|---|
| Jenkins | Job/Read (테넌트 폴더) | Job/Build, Job/Cancel (테넌트 폴더). 파라미터로 브랜치·SHA 를 받지 않는다 | API 쓰지 않음. 테넌트 폴더·Job 은 Job DSL PR (§3.14) | Controller SA: 빌드 네임스페이스 Pod 관리, OpenBao 게시 경로 | 해당 없음 |
| Argo CD | 테넌트 AppProject 의 project role `get` (JWT 토큰, OpenBao 보관) | 없음 (`sync` 도 호출하지 않는다, §4.4) | API 쓰지 않음. AppProject·Application 은 GitOps PR | 대상 클러스터 `argocd-deployer` SA, 저장소 읽기 키 | 해당 없음 |
| Harbor | 시스템 robot, 테넌트 프로젝트 `artifact`·`scan` 조회 (라이브 미검증) | 없음 | 시스템 robot: 프로젝트·robot·멤버 생성 (Harbor 버전별 시스템 robot 권한 범위 확인 필요) (라이브 미검증) | 해당 없음 | `ci-push`, `pull`, `cache-rw`, `cache-ro` (ADR 0011·0015) |
| Grafana | 쓰지 않음. 포털은 Prometheus·Loki·Tempo 를 직접 조회 (§3.13.4 `observe`) | 없음 | 없음 (운영자 전용 도구) | 해당 없음 | 해당 없음 |
| OpenBao | 포털 도구 계정 경로 `read` (`kv/platform/portal/*`) | 없음 | `kv/tenants/<tenant>/*` 쓰기, 템플릿 팀 정책 쓰기 (`sys/policies/acl/team-*`) | ESO: 클러스터별 경로 `read`. Jenkins: 게시 경로 `read` | 해당 없음 |
| Keycloak | 토큰 검증만 (공개키) | 없음 | 서비스 계정 client: 팀 그룹·구성원 관리만 (realm 전체 `manage-users` 보다 좁게, fine-grained 권한 사용 가능 여부 확인) (라이브 미검증) | 해당 없음 | 해당 없음 |
| Kubernetes | 대상 클러스터별 읽기 SA (§3.13.6) | 없음 | 네임스페이스·쿼터는 GitOps PR | Argo CD deployer, Jenkins Controller, ESO | 해당 없음 |
| GitHub | 저장소 메타데이터 읽기 | GitOps 앱 경로 PR (롤백·승격) | 테넌트 저장소 생성, App 설치 (§8.2 테넌트 범위) | CI 봇 App: 테넌트 GitOps 저장소 쓰기 | 해당 없음 |

### 4.3 매핑 원본

| 대상 | 원본 | 반영 주체 |
|---|---|---|
| 운영자 그룹 → 도구 역할 | Ansible 변수 (도구당 고정, 테넌트와 무관) | Ansible 기반 설정 |
| 포털·프로비저너 머신 계정 생성 | Ansible 기반 설정 (도구당 1회) | Ansible, 자격 증명은 OpenBao |
| 테넌트 robot, 테넌트 정책 경로 | 테넌트 등록 요청 (포털 DB, 테넌트 저장소) | 프로비저너 |
| 개발자 권한 | `telos-gitops/iam/` 정책 (§3.13.4) | 포털 평가기 |
| 개발자 도구 조회 (`developer-viewer`) | `iam/` 정책의 `console:Read` | 프로비저너가 도구별 팀 범위 `read` 매핑으로 파생 |

`developer-viewer` 를 열지 않은 팀은 도구 쪽 매핑이 없다. 연 팀만 도구별 팀 매핑이 생기고, 이 매핑도 정책에서 파생하므로 권한 원본은 `iam/` 하나로 남는다.

## 5. 현재 → 목표 차이와 단계

| 단계 | 할 일 | 닫는 공백 |
|---|---|---|
| 5-1 | 도구 관리자 비밀번호를 `$HOME/.telos/local/secrets/` 에서 OpenBao `kv/platform/<역할>/break-glass` 로 옮김 (ESO 로 도구에 공급) | 로컬 파일 보관 |
| 5-1 | 포털·프로비저너용 머신 계정 생성 자리를 Ansible 에 만들고 자격 증명을 OpenBao 에 둠 (포털이 아직 없어도 계정 계약을 먼저 고정) | 포털 설계 시 계정 가정 |
| 5-3 | Jenkins `matrix-auth` + `oic-auth`, Argo CD OIDC + `policy.csv`, Harbor `oidc_auth`, OpenBao OIDC auth, 각 도구 break-glass 경로 확인 | `FullControlOnceLoggedIn`, Argo CD `admin` 평시 사용 |
| 5-4 | 프로비저너가 테넌트 robot·정책 경로·Keycloak 팀 그룹을 만들고, 시스템 범위 deploy key 를 폴더 범위로 옮김 | 임시 Ansible 팀 단위 역할, 시스템 범위 키 노출 |
| 5-5 | 포털이 §4.2 의 P3 계정만으로 시나리오 수행, OSS UI 접속 기록 없음 | |
| 6-3 | Grafana OIDC (`Viewer`·`Editor`) | |

verify-stage5 후보 시험 (도구마다 같은 모양):

| 시험 | 대조군 |
|---|---|
| 개발자 그룹 사용자는 각 도구 로그인 후 권한 없음 | 운영자 그룹 사용자는 `read` 성공 |
| 운영자는 `configure`·`admin` 동작 거부 (Jenkins Replay·스크립트 콘솔, Argo CD app 삭제, Harbor 프로젝트 생성, OpenBao 비밀값 읽기) | 운영자 `operate` 동작 성공 (빌드 실행, sync) |
| 포털 조회 계정은 실행 동작 거부 | 포털 실행 계정은 성공 |
| 프로비저너 계정은 시스템 수준 설정 변경 거부 | 팀 단위 오브젝트 생성 성공 |

## 6. 결정 (2026-11-17)

| # | 질문 | 결정 |
|---|---|---|
| Q1 | 운영자 그룹 단계 | 2단계: `telos-viewers`(`read`), `telos-operators`(`operate`) |
| Q2 | 포털 도구 계정 범위 | 도구당 조회용·실행용 하나씩, 전 테넌트 공유. 인가는 포털 평가기 |
| Q3 | 도구 로컬 관리자 | break-glass 1개, 끌 수 있는 도구는 평시 비활성 |
| Q4 | Harbor 운영자 조회 | 프로비저너가 테넌트 프로젝트마다 운영자 그룹을 `limitedGuest`·`guest` 멤버로 추가 |
| Q5 | 포털 추상화 수준과 개발자 도구 조회 | 포털 중심 + 선택적 viewer. 개발자는 기본 `none`, 확장 슬롯 `developer-viewer` 로 팀 범위 `read` 를 정책에서 파생. 순서 Grafana → Argo CD → Harbor, Jenkins 는 열지 않음 |

Q5 배경: ADR 0005 의 "개발자에게 도구 역할 없음" 은 도구 접근 차단이 목적이 아니라 권한 원본 단일화, Telos 개념 단위 제어, 도구 교체 가능성이 목적이었다. 정책에서 파생하고 테넌트 범위로만 여는 조회는 이 목적과 충돌하지 않는다.
