# telos-platform

Telos 는 **멀티 클러스터 GitOps 배포 플랫폼**이다. 개발자는 저장소와 배포 환경만 고르고, 빌드 도구·실행 위치·자격 증명·배포 경로는 플랫폼이 맡는 셀프서비스 CI/CD 경로를 만든다.

이 저장소는 Telos 의 **플랫폼 운영자 저장소**다. 설계 문서와 ADR, 환경 프로필, 클러스터 부트스트랩(Terraform·Ansible), 단계별 검증 스크립트, Jenkins 공유 라이브러리, 가이드 사이트 원본을 둔다.

> Telos 는 개인 기술 검증을 위한 프로젝트다. 운영 서비스가 아니다.

- 가이드 사이트: <https://docs.telos-srep.cloud> (환경 종료 뒤에도 기록으로 유지)
- 설계 원본: [`docs/design.md`](docs/design.md)
- 결정 기록: [`docs/adr/`](docs/adr/README.md)

## 핵심 설계

1. **CI 는 이미지와 Git 변경까지, CD 는 Argo CD 만.** Jenkins 는 어떤 대상 클러스터에도 접근하지 않는다. Argo CD 도 클러스터마다 범위를 제한한 전용 계정으로만 접근한다.
2. **배포 경계는 세 겹이다.** GitOps 저장소의 브랜치 보호, Argo CD AppProject, 대상 클러스터의 RBAC 와 어드미션 정책.
3. **추적과 복구의 단위는 서명된 digest 다.** 소스 SHA, 빌드 ID, 이미지 digest, Git 리비전을 하나로 잇고, 복구는 Git revert 로만 한다.
4. **사용자 화면은 Telos 포털 하나다.** 사용자는 Keycloak 자격 증명 하나로 포털을 쓰고, OSS 도구 계정·토큰·kubeconfig 를 받지 않는다.

```mermaid
flowchart LR
    Dev["개발자"] -->|"push"| Src["소스 저장소"]
    Dev -->|"팀·앱 등록"| Portal["Telos 포털"]
    Portal -->|"설정 대조"| Prov["프로비저너"]
    subgraph mgmt ["Management 클러스터"]
        Jenkins["Jenkins"]
        Harbor[("Harbor")]
        Argo["Argo CD"]
        Bao["OpenBao·Keycloak"]
    end
    Src -->|"웹훅"| Jenkins
    Jenkins -->|"서명된 이미지"| Harbor
    Jenkins -->|"digest 커밋"| GitOps["테넌트 GitOps 저장소"]
    GitOps -->|"pull"| Argo
    Argo -->|"범위 제한 계정"| Alpha["Alpha 클러스터"]
    Alpha -->|"이미지 pull"| Harbor
    Prov --> Jenkins
    Prov --> Argo
    Prov --> Bao
```

주요 구성 요소: Argo CD, Jenkins(Kubernetes Plugin), Harbor, Keycloak, OpenBao, External Secrets Operator, Envoy Gateway(Gateway API), cert-manager, cosign, Prometheus·Loki·Tempo·Grafana·Alloy. 도구 선택과 근거는 ADR 에 있다.

## 현재 상태 (2026-12)

> **2026년 12월 NHN Cloud 검증 환경 자원을 내렸다.** 클러스터와 그 위의 포털(`https://portal.telos-srep.cloud`), 도구 화면은 더 이상 접속할 수 없다. 가이드 사이트는 기록으로 남긴다. 아래 표는 환경을 내리기 전 마지막 상태이고, 이후 다시 실측하지 않았다.

| 항목 | 상태 |
|---|---|
| 대상 프로필 | `nhncloud`: NHN Cloud NKS 두 클러스터 `mgmt-kr1`(Management)·`alpha-kr1`(Alpha), 도메인 `telos-srep.cloud`. 2026년 12월 자원 철수 |
| 무개입 재구축 | 클러스터 정리 뒤 `make bootstrap` 약 20분 → `make provision` 1분 → 첫 빌드 배포까지 사람 조치 없이 완료, Argo CD 전 Application Synced/Healthy |
| 통합 검증 | `make verify-all` PASS 395 / FAIL 0 (약 25분) |
| 로컬 프로필 (`local`, k3d) | 코드는 남아 있으나 2026-11-25 부터 진행하지 않는다 |
| Beta·Prod | 등록 규약만 설계한다 (설계서 §3.17) |

실측 이력은 [`docs/profiles/nhncloud.md`](docs/profiles/nhncloud.md), 구축 중 겪은 실패와 원인은 [`docs/lessons-log.md`](docs/lessons-log.md) 에 있다.

## 관련 저장소

Telos 는 여러 저장소로 나뉜다. 이 저장소는 작업 공간의 다른 저장소와 나란히 clone 해 쓴다.

| 저장소 | 역할 |
|---|---|
| `telos-platform` (이 저장소) | 설계, ADR, 프로필, 부트스트랩, 검증 |
| `telos-gitops` | Argo CD 가 읽는 플랫폼 배포 정의 (도구 Application, 표준 앱 차트, 테넌트 원본) |
| `telos-gitops-<tenant>` | 테넌트별 앱 배포 값 (예: `telos-gitops-team-sample`, `telos-gitops-platform`) |
| `telos-portal` | Telos 포털 BE·FE 와 프로비저너 |
| `telos-sample-app` | 플랫폼으로 배포하는 샘플 애플리케이션 |

## 디렉토리 구조

| 경로 | 내용 |
|---|---|
| `docs/design.md` | 설계 단일 원본. 표기 `[확정]`·`[제안]`·`[미결정]`·`(라이브 미검증)` 로 결정 상태를 구분한다 |
| `docs/adr/` | 되돌리기 어려운 결정 기록 |
| `docs/reviews/` | 결정 전 비교·검토 문서 |
| `docs/profiles/` | 프로필별 노드 구성, 메모리 예산, 실측 기록 |
| `docs/guides/` | 운영자 가이드 (GitHub App, 테넌트 정리, 프로비저너 대체 경로, 로컬 접속) |
| `docs/lessons-log.md` | 구축·검증 사건 기록 (사건, 원인, 판별자, 회귀 점검) |
| `profiles/nhncloud/` | 대상 프로필: `env.sh`, 클러스터 인벤토리, capability 매핑, DNS 레코드 정의 |
| `profiles/local/` | 로컬 k3d 프로필 (진행 중단) |
| `terraform/` | NKS 클러스터·노드그룹·Gateway FIP 모듈과 env(`mgmt-kr1`, `alpha-kr1`) |
| `ansible/` | 단계별 부트스트랩 플레이북과 역할 (`bootstrap-phases.yml`) |
| `scripts/` | 부트스트랩·프로비저닝·검증 스크립트. 클러스터 호출은 `lib.sh` 의 가드를 거친다 |
| `pipeline-library/` | Jenkins 공유 라이브러리 (표준 앱 파이프라인 `telosPipeline`) |
| `cert-manager-webhook-dnsplus/` | NHN Cloud DNS Plus 용 cert-manager DNS-01 솔버 (ADR 0025) |
| `site/` | 가이드 사이트 원본 (Docusaurus). 작성 규칙은 [`site/README.md`](site/README.md) |
| `Makefile` | 모든 작업의 진입점. `make help` 로 목록을 본다 |
| `mise.toml` | 도구 버전 (kubectl, helm, terraform) |

## 시작하기 (nhncloud 프로필)

> 환경을 내리기 전까지 검증한 절차다. 다시 세우려면 아래 순서를 처음부터 따른다.

### 준비

- `mise install` 로 도구 버전을 맞추고, `make tools` 로 Ansible 실행 환경(`.venv`, 컬렉션)을 만든다.
- 자격 증명은 저장소 밖 `$HOME/.telos/nhncloud/` (디렉토리 0700, 파일 0600)에 둔다. `env.sh` 가 읽고, 값은 화면과 명령 인자에 남기지 않는다.

| 파일 | 내용 |
|---|---|
| `uak.env` | NHN Cloud User Access Key |
| `instance.env` | NKS 프로젝트 appkey |
| `dnsplus.env` | DNS Plus appkey |
| `ghcr-pull.env` | GHCR pull 토큰 |
| `ghcr-mirror.env` (선택) | 솔버 이미지 미러용 `GHCR_USER`, `GHCR_MIRROR_TOKEN`. 없으면 `make configure` 가 안내만 하고 넘어간다 |

- 처음 한 번 `make gitops-deploy-key` 로 Argo CD 용 읽기 전용 deploy key 를 만들고, 관련 저장소를 작업 공간에 clone 한다.

### 구축과 검증

```bash
source profiles/nhncloud/env.sh                 # 새 셸에서. KUBECONFIG=$HOME/.telos/nhncloud/kubeconfig

# 1. 인프라 (Terraform). alpha-kr1 도 같은 방식
make tf-init  PROFILE=nhncloud ENV=mgmt-kr1
make tf-plan  PROFILE=nhncloud ENV=mgmt-kr1
make tf-apply PROFILE=nhncloud ENV=mgmt-kr1 CONFIRM=yes
scripts/nks-kubeconfig.sh mgmt-kr1              # 컨텍스트 telos-nhncloud-mgmt-kr1

# 2. DNS
make dns-plan PROFILE=nhncloud && make dns-apply PROFILE=nhncloud

# 3. 클러스터 안 (도구 설치와 기반 설정, ADR 0026)
make bootstrap PROFILE=nhncloud                 # 중간에 멈추면 PHASE_FROM=P<n> 으로 이어서

# 4. 팀·앱 설정 대조 (기본 드라이런)
make provision PROFILE=nhncloud DRY_RUN=false

# 5. 전체 검증
make verify-all PROFILE=nhncloud
```

자주 쓰는 다른 명령:

| 명령 | 용도 |
|---|---|
| `make configure` | 도구 기반 설정만 다시 맞춘다 |
| `make drift-check` | 대상 클러스터 플랫폼 애드온 드리프트 점검 |
| `make tf-drift` | Terraform state·코드·실제 인프라 차이 분류 (읽기 전용) |
| `make help` | 전체 목록 |

### 안전 장치

- 프로필 kubeconfig 의 current-context 는 비워 두고, 모든 호출에 `--context telos-<프로필>-<CLUSTER_ID>` 를 붙인다. 인벤토리에 없는 컨텍스트로는 스크립트가 명령을 보내지 않는다.
- `~/.kube/config` 는 읽지도 쓰지도 않는다.
- `make tf-apply` 는 plan 에 `telos-` 접두사 밖 자원이 있으면 멈춘다 (`scripts/plan-guard.sh`). 삭제·재생성 plan 도 거부한다 (꼭 필요하면 `ALLOW_DESTROY=1`).

## 개발

```bash
make lint      # shellcheck, bash -n, ansible-lint, 부트스트랩 단계와 telos-gitops Application 대조
make tf-test   # terraform fmt -check, validate, mock 테스트 (자격 증명 불필요)
```

- 결정이 바뀌면 코드보다 `docs/design.md` 를 먼저 고치고, 되돌리기 어려운 선택은 ADR 로 남긴다.
- 가이드 사이트는 `main` 에 `site/**` 변경이 들어가면 GitHub Actions(`.github/workflows/guide-site.yml`)가 빌드해 GitHub Pages 로 배포한다.

## 문서 읽는 순서

1. [`docs/design.md`](docs/design.md) §0~§2: 목적, 요약, 결정 현황
2. [`docs/adr/README.md`](docs/adr/README.md): 결정 목록과 상태
3. [`docs/profiles/nhncloud.md`](docs/profiles/nhncloud.md): 실제 환경 구성과 실측
4. [`docs/lessons-log.md`](docs/lessons-log.md): 구축 중 실패와 원인

## 로컬 프로필 (k3d, 진행 중단)

24 GB Mac 에서 k3d 로 Management·Alpha 두 클러스터를 띄우는 프로필이다. 2026-11-25 부터 검증을 nhncloud 로 옮겨 더 진행하지 않지만 코드는 남겨 둔다. 구성은 [`docs/profiles/local-k3d.md`](docs/profiles/local-k3d.md), 접속은 [`docs/guides/local-access.md`](docs/guides/local-access.md).

```bash
source profiles/local/env.sh    # KUBECONFIG=$HOME/.telos/local/kubeconfig
make preflight && make up       # 클러스터 생성과 단계별 부트스트랩
make verify-all
make down CONFIRM=yes           # 로컬 프로필 리소스만 삭제
```

## 라이선스

[Apache License 2.0](LICENSE). Copyright 2026 HakHyeon Song.
