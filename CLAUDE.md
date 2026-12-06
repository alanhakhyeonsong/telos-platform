# CLAUDE.md: telos-platform 작업 규칙

Telos 플랫폼 운영자 저장소다. 설계 문서, ADR, 환경 프로필, 부트스트랩(셸·Ansible), 단계별 검증 스크립트를 둔다. 배포 정의는 이 저장소가 아니라 `telos-gitops` 에 있다.

## 1. 설계 원본과 기록

- 설계의 단일 원본은 `docs/design.md` 다. 결정이 바뀌면 코드보다 이 문서를 먼저 고친다.
- 표기 규약 `[확정]`, `[제안]`, `[미결정]`, `(라이브 미검증)` 을 유지한다. 실측으로 확인한 항목만 `(라이브 미검증)` 을 지운다.
- 되돌리기 어려운 선택은 `docs/adr/` 에 ADR 로 남기고 `docs/adr/README.md` 목록을 갱신한다.
- 결정 전 비교·분석은 `docs/reviews/` 에 두고, 결정되면 design.md 와 ADR 로 옮긴다.
- 구축·검증 중 실패는 `docs/lessons-log.md` 에 사건, 원인, 판별자, 조치, 회귀 점검으로 기록한다. 최신이 위.
- 프로필 실측값(버전, 메모리, 소요 시간)은 `docs/profiles/<프로필>.md` 실측 기록 표에 남긴다.

## 2. 클러스터 접근 안전 (필수)

이 저장소를 쓰는 Mac 의 기본 kubeconfig 에는 사내 클러스터가 있을 수 있다. Telos 명령이 그쪽으로 가면 안 된다.

- 명령 전에 `source profiles/<프로필>/env.sh` 로 `KUBECONFIG=$HOME/.telos/<프로필>/kubeconfig` 를 쓴다. `~/.kube/config` 는 읽지도 쓰지도 않고, 프로필 kubeconfig 를 거기에 병합하지 않는다.
- 컨텍스트 이름은 `telos-<프로필>-<CLUSTER_ID>` 다 (로컬: `telos-local-mgmt`, `telos-local-alpha`, nhncloud: `telos-nhncloud-mgmt-kr1`, `telos-nhncloud-alpha-kr1`). 모든 kubectl·helm 호출에 `--context` 를 명시한다.
- 프로필 kubeconfig 의 current-context 는 비워 둔다. `kubectl config use-context` 로 채우지 않는다.
- 프로필 인벤토리(`profiles/<프로필>/inventory.yaml`)에 없는 컨텍스트에는 어떤 명령도 보내지 않는다. 이름 접두사로 판단하지 않는다.
- 스크립트에서 클러스터 호출은 `scripts/lib.sh` 의 `kctl` 만 쓴다. Ansible 은 `guard` 역할을 먼저 실행한다.
- `scripts/lib.sh` 는 셸에 source 한 프로필(`TELOS_PROFILE`)을 따른다. 클러스터를 만들고 지우는 스크립트(up, down, start, stop)는 `require_profile local` 로 local 전용이다. verify-*·provision 은 nhncloud 에서도 돈다(2026-11-26). 프로필을 바꿀 때는 새 셸을 연다.
- nhncloud(NHN Cloud NKS, ADR 0024)의 클러스터·FIP 생성과 삭제는 Terraform(`make tf-*`)만 쓴다. 콘솔에서 고치지 않는다. 같은 프로젝트의 팀 클러스터·자원에는 접근하지 않는다 (`telos-` 접두사 자원과 zone `telos-srep.cloud.` 만).
- 클러스터·네트워크를 지우는 명령은 `make down CONFIRM=yes` 만 쓴다. `docker system prune --volumes` 같은 일괄 정리는 쓰지 않는다.

## 3. 비밀값

- 토큰, kubeconfig, deploy key, 비밀번호는 저장소에 커밋하지 않는다. 보관 위치는 `$HOME/.telos/<프로필>/` (디렉토리 0700, 파일 0600).
- 스크립트와 플레이북은 비밀값을 화면·로그·프로세스 인자에 남기지 않는다. curl 인증은 0600 설정 파일(`-K`)로, Ansible 은 `no_log: true` 로 다룬다.
- 예시에는 `<REDACTED>` 또는 `<...>` 자리표시를 쓴다.
- nhncloud 자격 증명은 `$HOME/.telos/nhncloud/` 의 `uak.env`(User Access Key), `instance.env`(NKS 프로젝트 Instance appkey), `dnsplus.env`(DNS Plus appkey), `ghcr-pull.env`·`ghcr-push.env`(GHCR 토큰), API 사설 주소는 `api-private/<id>.json` 이다. Terraform state 도 이 디렉토리에 둔다 (저장소 밖).
- 사내 프로젝트 이름·ID, 팀 자원 이름, 사설 IP 는 저장소(코드·문서·ADR)에 적지 않는다. Telos 가 소유한 공인 FIP 는 `telos-gitops` 에만 둔다.

## 4. 도구 경계 (ADR 0006, 0007, 0009)

| 계층 | 도구 | 이 저장소에서 하지 않는 것 |
|---|---|---|
| 인프라 자원 (관리형 Kubernetes) | Terraform | 클러스터 안 앱 설치 (`helm_release` 금지) |
| 클러스터 생성 (로컬) | `scripts/up.sh` (k3d) | |
| 클러스터 생성 (nhncloud) | Terraform (`terraform/`, `scripts/tf.sh`, plan-guard) | LB 직접 생성 (CCM 이 Gateway Service 로 만든다) |
| DNS 레코드 (nhncloud) | `scripts/dnsplus-sync.py` (`profiles/nhncloud/dns.toml`) | 레코드 삭제 (스크립트는 삭제하지 않는다) |
| 공통 부트스트랩, 도구 기반 설정 | Ansible (`ansible/`) | Argo CD 가 관리하는 리소스를 계속 고치기 |
| 클러스터 안 상태 | Argo CD (`telos-gitops`) | 이 저장소에서 kubectl apply 로 직접 배포하기 |

- 플랫폼은 도구가 아니라 역할(capability)에 의존한다. 새 코드·정책·경로에 도구 이름 대신 역할 이름을 쓴다 (`package-repository`, `code-quality` 등). 도구 추가·교체는 design.md §3.16.3 절차를 모두 채운다.
- 역할 선택은 `profiles/<프로필>/capabilities.yaml` 이다. 구현체를 새로 만들면 `ansible/vars/common.yml` 의 `telos_implemented_providers` 에 추가한다.
- 네임스페이스 규칙(ADR 0008): 플랫폼 도구 `telos-<도구>`, 테넌트 영역 `telos-<역할>-<tenant>`, 사용자 앱 `app-<tenant>-<app>`.

## 5. 명령

```bash
source profiles/local/env.sh
make tools              # 처음 한 번: .venv (ansible-core, kubernetes, ansible-lint), 컬렉션
make gitops-deploy-key  # 처음 한 번: Argo CD 용 읽기 전용 deploy key
make up                 # cluster + bootstrap(도구 기반 설정, 차트 전체 버전 게시 포함)
make bootstrap PHASE_FROM=P4 # 멈춘 단계부터 다시 (앞 단계는 확인만, 단계 이름은 ansible/bootstrap-phases.yml)
make configure          # 도구 기반 설정만 다시 맞춤 (새 환경은 bootstrap 이 이미 실행한다)
make verify-stage1      # 1단계 완료 기준
make verify-stage2      # 2단계 완료 기준 (약 10분)
make verify-tenancy     # 멀티테넌시 실증 (약 2분)
make verify-stage3      # 3단계 완료 기준 (약 13분, 샘플 앱 빌드 2회)
make chart-publish      # 표준 앱 차트 OCI 게시 (telos-gitops 커밋 기준, 같은 버전 재게시는 내용이 같을 때만. ALL=true 면 이력의 모든 버전, bootstrap 끝에 자동)
make verify-stage4      # 4단계 완료 기준 (약 15분, 샘플 앱 빈 커밋·배포·revert 를 남긴다)
make provision          # 프로비저너 대조 (TARGET=all 기본, DRY_RUN=true 기본)
make verify-provisioner # 프로비저너 완료 기준 (새 테넌트 team-prove 등록·빌드·배포·테넌트 간 거부, 약 15분)
make verify-all PROFILE=nhncloud # 검증 스크립트 전체와 PASS/FAIL 요약 (약 1시간, VERIFY_ONLY="stage1 tenancy" 로 일부만)
make verify-observe PROFILE=nhncloud # 관측 2차 완료 기준 (ADR 0030, 약 5분. 관측이 꺼진 local 은 건너뛴다)
make drift-check PROFILE=nhncloud    # 대상 클러스터 애드온 드리프트 (ADR 0034, 읽기 전용. MODE=report 면 관리자 이름별 개수)
make configure ADDON_RECONCILE=true  # 대상 클러스터 helm 애드온을 같은 values 로 다시 upgrade 해 수동 변경을 되돌린다
make portal-dev         # 포털 BFF 로컬 개발 실행 (5-5, 127.0.0.1:18080, Ctrl-C 로 끝낸다. PROVISIONER=true 면 대조 실행, WEB=true 면 FE 도 띄운다)
make verify-portal-identity # 포털 머신 신원·도구 계정 권한 대조군 (5-5, configure 뒤, Jenkins 시험 빌드 1회)
make verify-progressive PROFILE=nhncloud # 점진 배포 완료 기준 (ADR 0035, 약 40분. 테넌트 저장소 임시 브랜치·임시 앱 progressive-probe 를 만들고 지운다. TELOS_PROGRESSIVE_SCENARIO=canary-switch|bluegreen-canary-switch 는 전환 재현용, abort-detach 는 중단 직후 Git 직접 detach 누수 재현용(약 10분, 누수가 보이면 FAIL). 동시 실행은 시작 시 거부한다. 연속 요청·엔드포인트 기록은 ~/.telos/<프로필>/verify/progressive-<RUN_ID>/ 에 남는다)
make lint               # 커밋 전 필수: bash -n, shellcheck, ansible-lint, 부트스트랩 단계 목록 대조
make down CONFIRM=yes
```

**nhncloud 프로필** (ADR 0024·0025, 계획: 작업 공간 `docs/plans/target-nhncloud-nks/`)

```bash
source profiles/nhncloud/env.sh                         # KUBECONFIG=$HOME/.telos/nhncloud/kubeconfig, NHN 자격 증명
make tf-plan  PROFILE=nhncloud ENV=mgmt-kr1             # 저장 plan + plan-guard (삭제·재생성, telos- 밖 이름 거부)
make tf-apply PROFILE=nhncloud ENV=mgmt-kr1 CONFIRM=yes # 재생성이 꼭 필요할 때만 ALLOW_DESTROY=1 (적용 전 state 사본을 history/ 에 남긴다)
make tf-drift PROFILE=nhncloud                          # Terraform 드리프트 분류 (읽기 전용, 처리는 design.md §6.4 Runbook)
scripts/nks-kubeconfig.sh mgmt-kr1                      # kubeconfig 와 API 사설 주소 수집 (클러스터마다)
make dns-plan PROFILE=nhncloud                          # DNS Plus 레코드 차이 (변경 있으면 종료 코드 2)
make dns-apply PROFILE=nhncloud                         # yes 입력 뒤 반영
make bootstrap PROFILE=nhncloud                         # 단계별 (ADR 0026). 기반 설정 토큰이 유효하면 그것, 폐기 뒤에는 운영자 세션 → AppRole
make openbao-bootstrap-revoke PROFILE=nhncloud CONFIRM=yes  # 재설치 뒤: AppRole configure 두 번째 changed=0 확인 후 기반 설정 토큰 폐기 (R5)
```

- 노드 역할 라벨·테인트와 기본 StorageClass 는 bootstrap 의 `cluster_baseline` 이 인벤토리 `nodeRoles`·`storageClass` 로 건다. NKS 노드를 교체·증설한 뒤에는 `make bootstrap` 을 다시 실행한다.
- NKS labels(API 공개 여부, user script, 이미지)는 바꾸면 클러스터·노드그룹이 다시 만들어진다. keypair 는 RSA 만 받는다.
- 인증서는 Let's Encrypt + DNS Plus DNS-01 솔버(`cert-manager-webhook-dnsplus/`, ADR 0025)다. 솔버 이미지는 플랫폼 테넌트 빌드 전용 앱(`platform/cert-manager-webhook-dnsplus`)이 빌드·서명하고 Mirror 단계가 GHCR 비공개로 복사한다. 배포는 GHCR digest 이고 운영자가 `telos-gitops` values 에 커밋한다. 미러 토큰은 `$HOME/.telos/nhncloud/ghcr-mirror.env`(`GHCR_USER`, `GHCR_MIRROR_TOKEN`) 이다.

- 버전은 고정한다: `mise.toml`(kubectl 1.35, helm 3.19.5, terraform), `ansible/requirements.txt`, `ansible/requirements.yml`, k3d 정의의 k3s 이미지.
- helm 은 Argo CD 내부 Helm 과 같은 v3 를 쓴다. helm 설정·캐시는 `env.sh` 가 프로필 상태 디렉토리로 격리한다.
- `make bootstrap` 은 `telos-gitops` 작업 사본이 깨끗하고 원격 main 과 같을 때만 돈다. Argo CD 는 원격을 읽는다.
- 부트스트랩 순서의 원본은 `ansible/bootstrap-phases.yml` 이다 (ADR 0026). P0(가드·초기 비밀값·Argo CD) 뒤 P1~P7 단계마다 Application 적용, Synced/Healthy·준비 조건 확인, 도구 기반 설정을 하고 끝에 루트 Application 을 적용한다. `telos-gitops` 에 Application 디렉토리를 추가하면 단계 목록에도 넣는다 (`make lint` 와 부트스트랩 시작 검사가 누락을 막는다). 공통 변수는 `ansible/vars/common.yml`, 공통 사실값은 `ansible/tasks/common-facts.yml` 이다.
- 팀·앱 단위 오브젝트는 프로비저너가 만든다(5-4, `make provision`, 기본 드라이런. 적용은 `DRY_RUN=false`). `make bootstrap`·`make configure` 는 테넌트 저장소 작업 사본을 읽지 않는다. 새 환경은 `make bootstrap` 뒤 `make provision DRY_RUN=false` 다 (포털 ExternalSecret 은 그 뒤 Ready). 적용이 성공하면 `scripts/ci-first-build.sh` 가 이미지가 레지스트리에 없는 앱의 첫 main 빌드를 건다(`TELOS_FIRST_BUILD=false` 로 끈다, 판정만 보려면 `scripts/ci-first-build.sh true`). Management 포털 검증 정책 `telos-verify-portal` 의 공개키도 provision 이 맞춘다(ADR 0027). 대상 클러스터 테넌트 오브젝트(스토어, 검증 정책, Gateway 리스너)도 프로비저너가 만든다.
- 프로비저너 실행에는 `telos-portal` 작업 사본(작업 공간)과 JDK 25 가 필요하다 (`TELOS_JAVA_HOME` 또는 macOS `java_home -v 25`).
- 공유 라이브러리는 이 저장소의 `pipeline-library/` 다. Jenkins 는 원격 main 을 읽으므로, 고친 뒤 push 해야 빌드에 반영된다.
  - push 하는 순간 모든 팀 빌드에 닿는다. 바꾸면 샘플 앱 빌드 회귀를 함께 본다.
  - 인자 `dir`·`context`·`services`·`buildMemory` 는 `pipeline-library/README.md` 에 있다(한 저장소 여러 앱, 시험 PostgreSQL 사이드카, 큰 빌드 메모리).
  - Gradle 은 컨테이너 안에서 일꾼 2개, Kotlin 컴파일은 Gradle 프로세스 안이다(노드 CPU 수만큼 띄우면 메모리 limit 을 넘는다).
- Telos 포털은 Management 에 플랫폼 테넌트 앱(`portal-api`·`portal-web`)으로 배포된다(5-5 P7). 배포 값은 `telos-gitops-platform`, 실행 바탕은 `telos-gitops/clusters/mgmt/portal`, 포털 비밀값 스토어 `openbao-portal`·역할 `eso-portal` 과 alpha 런타임 조회 kubeconfig(KV `platform/portal/runtime/<id>`)는 `make bootstrap`(P3, P7)이 만들고 `make configure` 가 다시 맞춘다.

## 6. 코드 규칙

**셸**
- macOS 기본 `/bin/bash` 3.2 에서도 돌아야 한다 (`mapfile` 금지, BSD `sed`·`stat`).
- `set -euo pipefail` 아래에서 명령 치환 실패가 요약 없이 스크립트를 끝내지 않게, 조회는 `|| true` 후 빈 값을 FAIL 로 판정한다.
- `A && pass || fail` 대신 `if/else` 를 쓴다 (shellcheck SC2015).

**검증 스크립트 (`scripts/verify-stage*.sh`)**
- design.md §7.1 완료 기준과 1:1 로 대응시키고, 결과는 `PASS n, FAIL m` 으로 끝낸다.
- 차단을 시험할 때는 같은 대상이 열려 있음을 보이는 대조군을 함께 둔다.
- 로그 문자열로 판정할 때는 작업이 성공했을 때만, 줄 전체 일치(`grep -x`)로 판정한다. 실패 로그에는 스크립트 원문이 찍혀 거짓 통과가 난다.
- 로컬 포트는 고정하지 않는다 (`port-forward :<포트>` 로 빈 포트를 받는다).
- 만든 리소스(`telos-verify` 네임스페이스, 임시 키)는 `trap` 으로 지운다.

**Ansible**
- 역할 변수는 역할 이름을 접두사로 쓴다. 여러 역할이 쓰는 사실값은 플레이북 `pre_tasks` 에서 만든다.
- 모든 작업은 멱등이어야 한다. 재실행 결과가 `changed=0` 인지 확인한다.
- 인벤토리는 명령행 `-i localhost,` 이고, 인터프리터는 `ansible_playbook_python`(.venv)이다.

**알려진 함정**
- yq 의 `//` 는 `false` 도 대체값으로 바꾼다. 불리언 판정에 쓰지 않는다.
- Jenkins 는 대기 시간 중인 같은 Job 요청을 합친다. 시험에서 빌드를 연달아 걸 때는 `delay=0sec` 를 붙이고 빌드 생성을 확인한다.
- NHN Cloud IaaS 토큰의 project id 자리에는 콘솔 주소의 프로젝트 ID 가 아니라 Instance appkey 를 넣는다 (그 밖의 값은 401).

## 7. 문서

- 한국어 Markdown. 구조와 흐름은 Mermaid 로 그리고, 노드·엣지·subgraph 라벨은 모두 큰따옴표로 감싼다. 새 다이어그램은 렌더링을 확인한다.
- 본문에 em-dash 를 쓰지 않는다. 저장 전에 `grep "—"` 로 확인한다.
- "박았다", "박아둔" 같은 표현을 쓰지 않는다.
- 이 프로젝트는 대상 환경 배포가 전제다. "실습", "lab" 같은 표현 대신 "로컬 프로필", "구축·검증" 을 쓴다.

## 8. Git

- 커밋과 push 는 사용자가 요청할 때만 한다.
- 커밋 전에 `git config --show-origin user.email` 로 작성자를 확인한다. 회사 메일이 나오면 커밋하지 않는다.
- 커밋 전에 staged diff 에 개인키·토큰·사내 식별자가 없는지 확인한다.
- 커밋 메시지는 한국어, `<type>: <요약>` 형식이다 (`feat`, `fix`, `docs`, `refactor`, `chore`).
