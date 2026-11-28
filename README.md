# telos-platform

Telos 플랫폼 운영자 저장소. 설계 문서, ADR, 환경 프로필과 부트스트랩을 둔다.

| 경로 | 내용 |
|---|---|
| `docs/design.md` | **설계 단일 원본** |
| `docs/adr/` | 되돌리기 어려운 결정 기록 |
| `docs/profiles/local-k3d.md` | 로컬 환경 프로필 (24 GB Mac, k3d) |
| `docs/profiles/nhncloud.md` | nhncloud 프로필 (NHN Cloud NKS) 노드 구성·메모리 예산·실측 |
| `docs/guides/local-access.md` | 로컬 프로필 접속 (CA 신뢰, 도구 로그인, kubectl) |
| `docs/reviews/` | 결정 전 검토 문서 |
| `docs/lessons-log.md` | 구축·검증 사건 기록 |
| `profiles/local/env.sh` | 로컬 프로필 환경 변수 (KUBECONFIG 격리) |
| `profiles/local/k3d/` | k3d 클러스터 정의 |
| `profiles/local/inventory.yaml` | 클러스터 인벤토리 (CLUSTER_ID) |
| `profiles/nhncloud/` | NHN Cloud NKS 대상 프로필 (ADR 0024): env.sh, inventory.yaml(노드 역할·StorageClass), capabilities.yaml, dns.toml |
| `terraform/` | nhncloud NKS·노드그룹·Gateway FIP 모듈과 env(`mgmt-kr1`, `alpha-kr1`). state 는 `$HOME/.telos/nhncloud/terraform/` |
| `cert-manager-webhook-dnsplus/` | DNS Plus DNS-01 솔버 (cert-manager webhook, ADR 0025) |
| `mise.toml` | 도구 버전 (kubectl, helm, terraform) |
| `scripts/` | preflight, up, status, verify-stage1~4, verify-tenancy, provision, verify-provisioner(-identity), portal-dev, verify-portal-identity, gitops-deploy-key, down (여기까지 local 전용), tf·plan-guard·nks-kubeconfig·dnsplus-sync (nhncloud) |
| `pipeline-library/` | Jenkins 공유 라이브러리 (표준 앱 파이프라인 `telosPipeline`) |
| `ansible/` | 공통 부트스트랩 플레이북과 역할 (ADR 0006) |
| `site/` | 가이드 사이트 원본 (Docusaurus, `https://docs.telos-srep.cloud`). `.github/workflows/guide-site.yml` 이 `site/**` 만 빌드해 GitHub Pages 로 배포한다. 작성 규칙은 `site/README.md` |

## 사용법

```bash
source profiles/local/env.sh        # 필수. KUBECONFIG=$HOME/.telos/local/kubeconfig
make preflight
make up
make verify-stage1     # 1단계 완료 기준 (design.md §7.1)
make verify-stage2     # 2단계 완료 기준
make verify-tenancy    # 멀티테넌시 실증 (design.md §3.15)
make verify-stage3     # 3단계 완료 기준 (빌드·Harbor·Alpha pull, 약 13분)
make chart-publish     # 표준 앱 차트 OCI 게시
make verify-stage4     # 4단계 완료 기준 (등록 범위, 프로젝트 경계, 소스 변경 -> 배포, revert, 약 10분)
make provisioner-login # 프로비저너 머신 신원 준비 (ADR 0022)
make provision         # 팀·앱 단위 설정 대조 (기본 드라이런, DRY_RUN=false 로 적용)
make verify-provisioner  # 프로비저너 등록·멱등·빌드 배포·테넌트 간 거부
make portal-dev         # 포털 BFF 로컬 개발 실행 (WEB=true 면 FE, PROVISIONER=true 면 대조 실행도)
make verify-portal-identity # 포털 머신 신원·도구 계정 권한 대조군
make status
make down CONFIRM=yes    # 로컬 프로필 리소스만 삭제
```

로컬 kubeconfig 는 current-context 를 비워 둔다. kubectl 은 항상 `--context telos-local-mgmt` 또는 `--context telos-local-alpha` 를 붙인다 (design.md §3.9.3).

처음 한 번: `make tools` (Ansible 실행 환경), `make gitops-deploy-key` (Argo CD 용 읽기 전용 deploy key), 테넌트 GitOps 저장소 clone (`telos-gitops-team-sample`, `telos-gitops-platform` 을 작업 공간에), 포털 저장소 clone (`telos-portal`, 프로비저너·포털 로컬 실행). 그 다음 `make up` 이 클러스터 생성과 단계별 부트스트랩(도구 배포와 기반 설정, ADR 0026)을 함께 한다. 단계 순서는 `ansible/bootstrap-phases.yml` 이고, 중간에 멈추면 `make bootstrap PHASE_FROM=P<n>` 으로 그 단계부터 다시 실행한다. `make configure` 는 도구 기반 설정만 다시 맞출 때 쓴다. 브라우저 접속(CA 신뢰, 도구 로그인)은 [접속 가이드](docs/guides/local-access.md).

`make lint` 는 셸 스크립트를 `bash -n` 과 shellcheck 로, Ansible 을 ansible-lint 로 검사하고, 부트스트랩 단계 목록이 `telos-gitops` 의 Application 을 빠짐없이 한 번씩 담는지 대조한다.

Telos 포털은 Management 에 `https://portal.telos.internal` 로 배포돼 있다(5-5 P7, 플랫폼 테넌트 앱 `portal-api`·`portal-web`, 배포 값은 `telos-gitops-platform`). 접속은 [접속 가이드](docs/guides/local-access.md) §4.2.

## nhncloud 프로필 (NHN Cloud NKS)

클러스터 `mgmt-kr1`(Management), `alpha-kr1`(대상), 도메인 `telos-srep.cloud`. 결정은 ADR 0024(대상 프로필·소유 경계·LB), ADR 0025(DNS-01 솔버).

```bash
source profiles/nhncloud/env.sh        # 새 셸에서. local 전용 스크립트는 이 셸에서 멈춘다
make tf-init PROFILE=nhncloud ENV=mgmt-kr1
make tf-apply PROFILE=nhncloud ENV=mgmt-kr1 CONFIRM=yes   # alpha-kr1 도 같은 방식
scripts/nks-kubeconfig.sh mgmt-kr1     # alpha-kr1 도. 컨텍스트 telos-nhncloud-<id>
make dns-plan PROFILE=nhncloud && make dns-apply PROFILE=nhncloud
make bootstrap PROFILE=nhncloud        # 단계별 부트스트랩, 도구 기반 설정 포함 (ADR 0026)
make provision PROFILE=nhncloud DRY_RUN=false   # 테넌트·앱 대조 적용, 레지스트리에 없는 앱은 첫 빌드
make verify-all PROFILE=nhncloud       # 검증 스크립트 9종(관측 포함)과 PASS/FAIL 요약 (약 25분)
```

무개입 재구축 확인 (2026-11-26): 두 클러스터 정리 뒤 `make bootstrap` 21분 → `make provision` 1분 → 첫 빌드 4건 배포까지 사람 조치 없이 40분, Argo CD 32/32 Synced/Healthy, 두 번째 실행 변경 0, `make verify-all` PASS 294 / FAIL 0. 관측(Prometheus·Loki·Grafana·Alloy)은 두 클러스터 신호를 받는다 (`docs/profiles/nhncloud.md`).

관측 2차 (2026-11-26, ADR 0030): 앱 신호 OTLP 수집(두 클러스터 Alloy, 범위 라벨은 수집기가 정함), Tempo, Alertmanager(수신처는 포털 웹훅 전까지 없음)와 Telos 알림 규칙 12개, 샘플 앱·Jenkins 계측. 무개입 재구축 3회차에서 Argo CD 33/33, `make verify-all` PASS 326 / FAIL 0 (`make verify-observe` 32 포함).

필요한 자격 증명(`$HOME/.telos/nhncloud/`, 0600): `uak.env`, `instance.env`, `dnsplus.env`, `ghcr-pull.env`. 솔버 이미지 미러(파이프라인 Mirror 단계)를 쓰려면 `ghcr-mirror.env`(`GHCR_USER`, `GHCR_MIRROR_TOKEN`: classic PAT `write:packages`)도 둔다. 없으면 `make configure` 가 안내만 하고 넘어간다. Terraform 은 삭제·재생성 plan 을 거부한다 (재생성이 꼭 필요하면 `ALLOW_DESTROY=1`).
