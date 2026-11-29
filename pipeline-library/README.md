# Telos Jenkins Shared Library (표준 앱 파이프라인)

사용자 앱 파이프라인 표준(design.md §4.4, ADR 0012·0013)을 Jenkins Shared Library 로 구현한다. 사용자 Jenkinsfile 은 한 줄이다.

```groovy
@Library('telos') _
telosPipeline(type: 'gradle', app: 'sample-app')
```

- `type`: `gradle` | `maven` | `go` | `npm` | `pnpm`
- `app`: 테넌트 GitOps 저장소의 `apps/<app>` 이름, 레지스트리 저장소 이름 (`[a-z0-9-]`). 그 Job 의 앱 이름(Job 경로 `<tenant>/<app>/<branch>` 의 두 번째)과 같아야 한다. 다르면 시작하자마자 실패한다(다른 앱으로 게시하는 것을 막는다, 2026-11-28). 포털 저장소 연결로 기존 저장소를 새 앱에 붙일 때 그 저장소 Jenkinsfile 의 `app` 이 새 앱 이름이어야 한다
- `dir` (선택, 기본 `.`): 툴체인 명령(시험·패키지)을 돌릴 저장소 안 하위 경로
- `context` (선택, 기본 `dir`): 이미지 빌드 컨텍스트이자 `Dockerfile` 위치
- `services` (선택): 시험 사이드카. `postgres` 는 빌드 Pod 에 PostgreSQL 18 을 붙이고(127.0.0.1, 비밀번호 없음) 시험에 `TELOS_TEST_POSTGRES_URL`·`TELOS_TEST_POSTGRES_USER` 를 넘긴다. 빌드 Pod 에는 Docker 가 없어 Testcontainers 를 못 쓰기 때문이다. 메모리 limit 512Mi 가 더해지므로 빌드 네임스페이스 쿼터에 여유가 있는 테넌트만 쓴다
- `buildMemory` (선택): build 컨테이너 메모리 limit (`1Gi`~`16Gi`, 기본은 툴체인 값 gradle 2560Mi). 여러 모듈 Gradle 저장소처럼 큰 빌드만 올리고, 빌드 네임스페이스 쿼터(limits.memory) 안이어야 한다. portal-api 는 2560Mi 에서 build-logic 컴파일 중 OOMKilled 였다(2026-11-24)
- `alsoPublish` (선택, 기본 빈 목록): 같은 이미지(같은 digest)를 함께 게시할 같은 테넌트 앱 이름 목록. 빌드·서명은 한 번이고 게시 단계가 `apps/<앱>/envs/<env>/values-image.yaml` 들을 한 커밋에 쓴다(4절). 이름은 RFC 1123 label(63자), 주 앱·중복은 거부. 테넌트 GitOps 저장소에 `apps/<앱>/app.yaml` 이 없으면 게시 단계가 실패한다. 예: `portal-api` 의 `alsoPublish: ['portal-provisioner']`(계획 provisioner-in-cluster PI-D7). 2026-11-28 nhncloud 실측: `platform/portal-api` 빌드가 두 앱을 한 커밋으로 게시
- `mirror` (선택, 기본 `false`): `true` 면 보호 브랜치 빌드가 서명·SBOM 을 붙인 digest 를 클러스터 밖 레지스트리(GHCR)로 그대로 복사한다(Mirror 단계, 3절). 플랫폼 테넌트 빌드이고 Jenkins Controller 환경 `TELOS_MIRROR_TARGETS` 에 앱이 있어야 한다. 대상 저장소는 Jenkinsfile 이 아니라 그 환경에서 정한다. 예: DNS-01 솔버 `telos-platform/cert-manager-webhook-dnsplus/Jenkinsfile` (계획 infra-solver-backup-drift S, ADR 0025). 2026-11-28 nhncloud W4 재설치 실측: 솔버 빌드가 서명·attestation 째 GHCR 로 복사, 부트스트랩이 GHCR digest 로 받아 인증서 발급
- 한 저장소에 앱이 여럿이면 앱마다 Jenkinsfile 을 두고 app.yaml `source.jenkinsfile` 로 경로를 준다 (5-5 D3). 예: `telos-portal` 의 `portal-app/Jenkinsfile`(`type: 'gradle', app: 'portal-api', context: 'portal-app', services: ['postgres'], buildMemory: '6Gi', alsoPublish: ['portal-provisioner']`), `frontend/Jenkinsfile`(`type: 'npm', app: 'portal-web', dir: 'frontend'`). `dir`·`context`·`services` 는 이 두 Jenkinsfile 로 실측했다(2026-11-24 local, 2026-11-28 nhncloud W4)
- Job 은 테넌트 폴더 아래 있어야 한다. 테넌트 = `JOB_NAME` 첫 경로 (`team-sample/sample-app` → `team-sample`), Agent cloud = `build-<tenant>`.

상태: gradle·go·npm 과 게시·Mirror 단계는 nhncloud 에서 main 빌드부터 배포까지 실측했다. maven·pnpm 은 로컬 docker 로 test·package 명령만 확인했다 (라이브 미검증).

| type | 상태 | 근거 (Job) |
|---|---|---|
| gradle | 실측 | `team-sample/sample-app`, `team-prove/prove-app`, `platform/portal-api` (`context`·`services`·`buildMemory`·`alsoPublish`) |
| go | 실측 (2026-11-28 nhncloud) | `team-gopher/gopher-api` main 빌드 7단계 SUCCESS, 솔버 `platform/cert-manager-webhook-dnsplus` (`dir`·`mirror`) |
| npm | 실측 (2026-11-24 local, 2026-11-28 nhncloud) | `platform/portal-web` (`dir`) 빌드·서명·게시·Management 배포 |
| maven | (라이브 미검증) | 로컬 docker 최소 프로젝트로 UID 1000 test·package |
| pnpm | (라이브 미검증) | 로컬 docker 로 UID 1000 test·package |

- 2026-11-28 W4 재설치 첫 빌드 7건(`make provision` 6건 + 솔버)은 build 컨테이너 비 root(UID 1000) 전환 뒤 실행이라 비 root 실행도 gradle·go·npm 에서 확인됐다.

## 1. 적재

Jenkins 전역 라이브러리로 등록한다. `telos-platform` 저장소의 `pipeline-library/` 하위 경로를 쓴다.

| 항목 | 값 |
|---|---|
| 이름 | `telos` |
| 소스 | modernSCM git, 이 저장소 |
| libraryPath | `pipeline-library/` |
| 기본 버전 | `main` (운영은 태그 고정 [제안]) |

```text
pipeline-library/
├── vars/telosPipeline.groovy          # 진입점, 선언형 파이프라인
├── src/io/telos/
│   ├── Gate.groovy                    # 보호 브랜치 판정
│   ├── PublishCredentials.groovy      # OpenBao 에서 게시·미러 자격 증명을 받아 파일로 넘긴다
│   └── PortalEvents.groovy            # 포털로 빌드 이벤트 전달
└── resources/io/telos/
    ├── pod/base.yaml                  # 공통 Pod (jnlp 추가 마운트, buildkit, volumes)
    ├── pod/{gradle,maven,go,node}.yaml # 툴체인 build 컨테이너 (base.yaml 자리표시에 끼운다)
    ├── pod/services/postgres.yaml     # 시험 사이드카 (services: ['postgres'])
    ├── publish.sh                     # 게시 단계 (GitOps 커밋)
    ├── oci-tag.sh                     # 같은 digest 에 배포 태그 추가 (OCI Distribution API)
    ├── oci-mirror.sh                  # Mirror 단계 (digest·서명·attestation 복사)
    ├── cosign-attach.sh               # cosign 서명 형식으로 서명·attestation 올리기
    └── registry-common.sh             # 위 스크립트들이 source 하는 OCI 공통 함수
```

## 2. 빌드 네임스페이스 계약 (`telos-build-<tenant>`)

라이브러리는 도구 주소나 자격 증명을 직접 쓰지 않고, 빌드 네임스페이스에 주입된 아래 값만 쓴다(design.md §3.16.2).

### ConfigMap `telos-build-sources`

| key | 필수 | 쓰는 곳 | 용도 |
|---|---|---|---|
| `REGISTRY_HOST` | 예 | 모든 컨테이너 env | 레지스트리 호스트 |
| `REGISTRY_PROJECT` | 예 | 모든 컨테이너 env | 테넌트 레지스트리 프로젝트 |
| `ca.crt` | 예 | buildkit `/etc/telos/ca.crt`, jnlp `/home/jenkins/.telos/ca.crt` | 사설 CA |
| `buildkitd.toml` | 예 | buildkit `/etc/buildkit/buildkitd.toml` | 레지스트리 CA 설정 |
| `GITOPS_REPO` | 게시 시 | jnlp env | 테넌트 GitOps 저장소 ssh URL (`git@github.com:<org>/telos-gitops-<tenant>.git`) |
| `DEPLOY_ENV` | 게시 시 | jnlp env | 자동 게시 대상 `CLUSTER_ID` (로컬 프로필 `alpha`) |
| `GITOPS_BRANCH` | 아니오 | jnlp env | 기본 `main` |
| `ssh_known_hosts` | 게시 시 | jnlp `/home/jenkins/.telos/gitops/known_hosts` (0444) | GitOps 호스트 키 |

### 게시 자격 증명 (OpenBao, ADR 0016)

빌드 네임스페이스에 게시 자격 증명 Secret 을 두지 않는다. Jenkins Controller 가 OpenBao 에서 받아 **보호 브랜치 빌드의 Image·Publish 단계에만** 파일로 넘긴다 (`src/io/telos/PublishCredentials.groovy`).

| 용도 | OpenBao 경로 | 넘기는 곳 |
|---|---|---|
| 레지스트리 push robot | `kv/tenants/<tenant>/container-registry/ci-push` (username, password) | docker config 로 만들어 Image 단계 `DOCKER_CONFIG`, Publish 단계 `REGISTRY_AUTH_FILE` |
| 테넌트 GitOps 쓰기 키 | `kv/tenants/<tenant>/gitops-repository/ci` (ssh-privatekey) | Publish 단계 `GITOPS_SSH_KEY` |

| 규칙 | 내용 |
|---|---|
| 인증 | Controller ServiceAccount 의 projected 토큰(audience `openbao`, `/var/run/secrets/telos/openbao/token`)으로 `auth/<TELOS_OPENBAO_JWT_MOUNT>`(Controller 환경, local `jwt-telos-mgmt`, nhncloud `jwt-telos-mgmt-kr1`) 역할 `jenkins-controller` 로그인. 읽은 뒤 토큰을 폐기한다 |
| 판정 | 자격 증명에 닿는 모든 메서드가 첫 줄에서 `Gate.allowed()` 를 확인한다 |
| 신뢰 입력 | 테넌트는 실행 중인 빌드의 job 경로 첫 폴더, 레지스트리 호스트·OpenBao 주소는 Controller 프로세스 환경(`TELOS_REGISTRY_HOST`, `TELOS_OPENBAO_ADDR`). Pipeline 환경 변수(`JOB_NAME`, `REGISTRY_HOST`)는 `withEnv` 로 바뀌므로 쓰지 않는다 |
| 전달 | 값은 `hudson.util.Secret` 으로만 다루고 0600 파일로 쓴다. 위치는 작업 공간(= 이미지 빌드 컨텍스트) **밖**의 형제 디렉토리 `.telos-secret-<작업 공간 이름>`. 작업 공간 안에 두면 Dockerfile 의 `COPY . .` 이 이미지에 넣는다 |
| 마스킹 | `mask-passwords` 에 `Secret` 으로 넘긴다(비밀번호, base64 auth). 문자열 step 인자(`withEnv`, `writeFile`)는 빌드 기록에 평문이 남아 쓰지 않는다(2026-11-17 실측) |
| 정리 | 단계 `finally` 에서 자격 증명 디렉토리를 지운다. Agent Pod 는 빌드 뒤 삭제된다 |
| 남는 위험 | 빌드 실행 중 CPS 상태(`program.dat`, 빌드 종료 시 삭제)에 `Secret` 객체가 직렬화될 수 있다. Credentials Binding 과 같은 수준이다 |

- push robot 은 같은 digest 에 태그를 붙이려면 `push`(매니페스트 쓰기) 권한이 있어야 한다(ADR 0013).
- GitOps 호스트 키(`known_hosts`)는 공개 정보라 ConfigMap `telos-build-sources` 에서 jnlp `/home/jenkins/.telos/gitops/known_hosts` 로 마운트한다.
- OpenBao 를 쓰지 않는 프로필(역할 `secrets` 꺼짐)은 Ansible 이 예전처럼 빌드 네임스페이스 Secret 을 만들지만, 이 라이브러리는 OpenBao 경로만 구현한다 (라이브 미검증).

## 3. 단계

```mermaid
flowchart LR
    C["Checkout (jnlp)"] --> T["Test (build)"]
    T --> P["Package (build)"]
    P --> I["Image (buildkit, amd64+arm64, 보호 브랜치만 push)"]
    I --> R["Record (image.json)"]
    R --> W{"Gate: 보호 브랜치 빌드?"}
    W -->|"예, mirror: true"| M["Mirror (jnlp, oci-mirror.sh)"]
    M --> PUB["Publish (jnlp, publish.sh)"]
    W -->|"예"| PUB
    W -->|"아니오"| E["끝"]
```

| 단계 | 컨테이너 | 하는 일 |
|---|---|---|
| Checkout | jnlp | `checkout scm`, `SOURCE_SHA`, `BUILD_TIME`(UTC), `BRANCH_SLUG`, 빌드 태그 `IMAGE_TAG=<branch>-<UTC YYYYMMDDHHmmss>-<sha7>`. 판정 결과 한 줄 `TELOS_GATE allowed=<true|false> head=<브랜치> type=<SCM head 종류> changeRequest=<true|false>` |
| Test | build | 아래 표. JUnit 결과 수집 |
| Package | build | 아래 표 |
| Image | buildkit | `${REGISTRY_HOST}/${REGISTRY_PROJECT}/<app>:<IMAGE_TAG>` 멀티 플랫폼 빌드, `image-metadata.json`. 레지스트리 push 는 보호 브랜치 빌드만 (아래 판정) |
| Record | build | `image.json` {image, tag, digest, sourceSha, buildId, buildTime, pushed} 보관, 설명 `<빌드 태그> -> <digest 앞 19자>` (push 안 했으면 ` (not pushed)`) |
| Mirror | jnlp | `mirror: true` 이고 보호 브랜치 빌드만. `oci-mirror.sh` 가 서명한 저장소(`<신뢰 레지스트리>/<테넌트>/<app>`)의 digest 를 인덱스·하위 매니페스트·블롭·`.sig`·`.att`·빌드 태그까지 받은 바이트 그대로 대상으로 복사하고, 대상 digest 가 원본과 다르거나 서명·attestation 이 없으면 실패한다. 자격 증명은 `PublishCredentials.mirrorRegistry`(원본 ci-push, 대상 OpenBao `kv/platform/container-registry/ghcr-mirror`)가 0600 파일로 넘긴다. `mirror.json` 보관, 설명에 ` \| mirror <대상>` 추가 |
| Publish | jnlp | 보호 브랜치 빌드만 (아래 판정). `publish.sh` 실행, 커밋했으면 `deploy.json` 보관, 설명에 ` \| <배포 태그>` 추가 |

판정 (`src/io/telos/Gate.groovy`, design.md §3.13.10, ADR 0016):

- 입력은 현재 실행의 소유 빌드 → job → SCM head 다. `env.BRANCH_NAME`·`BRANCH_SLUG`·빌드 파라미터는 사용자 Jenkinsfile 이 바꿀 수 있어 판정에 쓰지 않는다.
- 허용 조건: head 가 브랜치(변경 요청 아님)이고 `Gate.PROTECTED_BRANCHES`(1차 `main`)에 있다. multibranch 가 아닌 job 은 head 가 없어 항상 거부된다.
- 자격 증명을 만들거나 쓰는 코드는 쓰는 시점에 `Gate.allowed()` 를 직접 부른다. 판정 없이 자격 증명을 만드는 공개 메서드를 라이브러리에 두지 않는다(사용자 코드가 라이브러리 공개 메서드를 부를 수 있다).
- 5단계 전까지 게시 자격 증명은 빌드 네임스페이스 Secret 이라 Pod 에는 마운트된다. 판정은 사용 단계를 막고, 마운트 자체를 없애는 것은 5-1(OpenBao 이관)이다.

브랜치 정규화는 ADR 0013 규칙이다(소문자, `[a-z0-9.-]` 밖은 `-`, 연속 `-` 하나로, 앞뒤 `-`·`.` 제거, 30자). 포털도 같은 규칙을 구현해야 한다.

### 툴체인

| type | 이미지 (digest 고정) | Test | Package | JUnit |
|---|---|---|---|---|
| gradle | `eclipse-temurin:25-jdk` | `./gradlew --no-daemon test -Ptelos.failTest=<FORCE_TEST_FAILURE>` | `./gradlew --no-daemon bootJar -x test` | `build/test-results/test/*.xml`, 비면 실패 |
| maven | `eclipse-temurin:25-jdk` | `./mvnw -B test` (`./mvnw` 필수) | `./mvnw -B -DskipTests package` | `target/surefire-reports/*.xml`, 비면 실패 |
| go | `golang:1.27` | `go test ./...` | `go build ./...` | `test-results/**/*.xml`, 비어도 통과 |
| npm | `node:26` | `npm ci && npm test` | `npm run build --if-present` | `test-results/**/*.xml`, 비어도 통과 |
| pnpm | `node:26` | corepack 활성화 후 `pnpm install --frozen-lockfile && pnpm test` | `pnpm run --if-present build` | `test-results/**/*.xml`, 비어도 통과 |

- go·npm·pnpm 은 JUnit 리포터를 표준으로 강제하지 않는다(별도 이미지·의존성이 필요). 앱이 `test-results/` 아래 JUnit XML 을 남기면 수집한다. 테스트 성패는 명령 종료 코드로 판정한다.
- Node 25 부터 corepack 이 Node 배포본에서 빠졌다. pnpm 은 corepack 이 없으면 `npm install -g corepack` 으로 사용자 영역에 설치한 뒤 `packageManager` 버전을 쓴다(패키지 저장소 접근 필요).
- go 는 `GOFLAGS=-buildvcs=false` 다. 소스 커밋은 `SOURCE_SHA` 로 추적하고 이미지 빌드 컨텍스트에 `.git` 이 없어 VCS 정보를 넣지 않는다(team-gopher/gopher-api #1 실패, lessons-log 2026-11-28).
- build 컨테이너는 4종 모두 비 root 다(UID·GID 1000, `runAsNonRoot`, `allowPrivilegeEscalation: false`). jnlp 가 체크아웃한 작업 공간과 소유자가 같다. golang 이미지는 UID 1000 사용자가 없어 `HOME=/home/jenkins/agent` 를 준다. temurin(`ubuntu`)·node(`node`)는 이미지 사용자의 HOME 을 쓴다.
- 매개변수 `FORCE_TEST_FAILURE` 는 gradle 만 받는다(샘플 앱의 `telos.failTest` 속성). 다른 type 은 무시한다.
- 옵션: timestamps, ansiColor, 빌드 30개 보관, 30분 제한.
- 의존성 미러(`init.gradle`, `settings.xml`, `.npmrc`, `GOPROXY`)와 빌드 캐시는 아직 넣지 않았다(design.md §3.7.1, §6.3, ADR 0015).

## 4. 게시 규칙 (`publish.sh`)

```mermaid
sequenceDiagram
    participant J as "Jenkins jnlp"
    participant G as "테넌트 GitOps 저장소"
    participant S as "소스 작업 사본"
    participant R as "레지스트리"
    J->>G: "clone (depth 50, StrictHostKeyChecking)"
    J->>G: "apps/app/app.yaml 의 autoDeploy 확인"
    J->>G: "envs/env/values-image.yaml 의 trace.sourceSha 읽기"
    J->>S: "merge-base --is-ancestor 현재 SHA 이번 SHA"
    J->>R: "oci-tag.sh: 같은 digest 에 배포 태그"
    J->>G: "values-image.yaml 커밋, push"
    Note over J,G: "push 거부 시 fetch 후 검사부터 다시 (최대 3회)"
```

1. `apps/<app>/app.yaml` 이 없거나 `autoDeploy: true` 가 아니면 생략(성공). `false` 면 포털 "배포" 가 같은 커밋을 만든다(design.md §4.4).
2. 순서 역전 검사(design.md §4.2-4). 현재 `trace.sourceSha` 가
   - 없으면 첫 게시,
   - 이번 SHA 와 같으면 할 일 없음(성공),
   - 이번 SHA 의 조상이 아니면 "순서 역전" 으로 생략(성공),
   - 소스 이력에 없으면 실패(얕은 체크아웃 또는 이력 재작성, 운영자 확인). 소스 체크아웃은 전체 이력이어야 한다.
3. 배포 태그 `<DEPLOY_ENV>-<branch>-<UTC YYYYMMDDHHmmss>` 를 같은 digest 에 추가한다(재빌드·재push 없음). 시각은 게시 요청 때 한 번 정한다.
4. `apps/<app>/envs/<DEPLOY_ENV>/values-image.yaml` 을 통째로 다시 쓴다. 변경이 이 파일 하나가 아니면 실패한다.
5. 커밋 작성자 `telos-ci-bot <ci-bot@telos.invalid>`, 메시지 `deploy(<app>): <env> <배포 태그> (<sha7>)`.
6. push 가 거부되면 원격을 다시 받아 `reset --hard` 한 뒤 1번부터 반복한다(같은 파일을 두고 경합하므로 rebase 대신 다시 쓴다). 3회 실패하면 단계 실패.
7. 커밋했으면 작업 공간에 `deploy.json` {env, deployTag, digest, gitopsCommit} 을 쓴다.

`alsoPublish` 가 있으면 (`ALSO_PUBLISH`, 공백 구분):

- 1·2번을 앱마다 따로 한다. 순서 검사는 앱마다 자기 `values-image.yaml` 의 `trace.sourceSha` 로 한다. 포털 롤백이 앱 하나의 파일만 되돌리므로(앱별 기록) 주 앱 기준으로 한꺼번에 판단하면 다른 앱 파일이 뒤로 가거나 앞으로 못 간다.
- 함께 게시할 앱은 `app.yaml` `environments` 에 `- clusterId: <DEPLOY_ENV>` 가 없으면 생략하고, `app.yaml` 이 없으면 실패한다(이름 오타). 생략한 앱은 로그에 `<앱>: ... 게시 생략` 으로 남는다. 쓸 앱이 하나도 없으면 생략(성공).
- 배포 태그는 한 번, 쓰는 파일은 고른 앱 전부다. 변경이 이 파일들 밖이면 실패한다. 메시지는 `deploy(<앱1>,<앱2>): ...`, 로그 줄 앞에 앱 이름이 붙는다.
- `deploy.json` 은 이 Job 의 앱(주 앱) 기록이라(포털 `GITOPS_APPLIED`) 주 앱을 썼을 때만 쓰고, 쓴 앱 목록 `apps` 를 더한다. 함께 게시할 앱만 쓴 커밋은 `deploy.json` 이 없다(그 앱의 배포 기록은 포털이 동기화 리비전의 `trace.sourceSha` 로 맞춘다).
- `alsoPublish` 가 없으면 로그·커밋·`deploy.json` 이 예전과 바이트 단위로 같다.

```yaml
# 게시·승격 단계만 쓴다 (design.md §4.4.1, ADR 0013). 사람이 고치지 않는다.
image:
  repository: <IMAGE>
  tag: <배포 태그>
  digest: <DIGEST>
trace:
  sourceSha: <SOURCE_SHA>
  buildTag: <빌드 태그>
  buildId: "<BUILD_TAG>"
```

- 파이프라인은 Argo CD sync 를 호출하지 않는다(ADR 0012). 반영은 Argo CD 가 저장소 변경을 감지해 한다.
- 태그를 붙인 뒤 순서 검사에서 생략되면(경합) 레지스트리에 배포 태그만 남는다. 실행 이미지는 GitOps 의 digest 를 따르므로 영향은 없다.

### `oci-tag.sh`

`oci-tag.sh <host>/<repo> <sha256:digest> <tag>`. 레지스트리 제품 전용 API 없이 OCI Distribution API 만 쓴다.

1. `REGISTRY_AUTH_FILE`(docker config.json)의 `auths[host].auth` 를 jq 없이 읽는다(jnlp 이미지에 jq·python3 가 없다).
2. `GET /v2/` 의 `WWW-Authenticate` 가 Bearer 면 realm 에서 `repository:<repo>:pull,push` 토큰을 받고, Basic 이면 그대로 쓴다.
3. digest 로 매니페스트를 받아 바이트와 Content-Type 을 그대로 `PUT manifests/<tag>` 한다. 태그가 이미 같은 digest 면 바로 성공(멱등). 응답 `Docker-Content-Digest` 가 다르면 실패.
4. 자격 증명과 토큰은 umask 077 curl 설정 파일(`-K`)로만 넘긴다. 사설 CA 는 `REGISTRY_CA_FILE`(`--cacert`).

## 5. 로컬 시험

```bash
cd pipeline-library/resources/io/telos
bash -n publish.sh oci-tag.sh oci-mirror.sh
mise x shellcheck@0.10.0 -- shellcheck -x publish.sh oci-tag.sh oci-mirror.sh cosign-attach.sh
```

`oci-mirror.sh` 는 `telos-platform/scripts/tests/test-oci-mirror.sh` 가 로컬 Docker 로 시험한다(TLS registry 두 개, 두 아키텍처 인덱스와 `cosign-attach.sh` 로 만든 서명·attestation, 멱등, 서명 없는 digest 거부와 대조군).

`publish.sh` 는 `GITOPS_REPO` 가 `file://` 또는 `/` 로 시작하면 SSH 설정 없이 동작하고, `TELOS_OCI_TAG_CMD` 로 태그 명령을 바꿀 수 있다. 임시 bare 저장소와 두 커밋짜리 소스 저장소로 첫 게시, 같은 SHA 재실행, 오래된 SHA, `autoDeploy: false`, push 경합을 시험한다. `ALSO_PUBLISH` 는 두 앱, 두 번째 앱 `autoDeploy: false`, 두 번째 앱 환경 없음, 두 번째 앱 `app.yaml` 없음(실패)을 더한다.

## 6. 운영 메모

- 게시 단계 실패는 이미지에 영향이 없다. 레지스트리에 이미지가 남아 있으므로 원인(키, known_hosts, 권한)을 고치고 같은 커밋으로 다시 빌드하거나 포털 "배포" 로 반영한다(design.md §5).
- 롤백은 GitOps 저장소의 게시 커밋을 revert 한다. 새 태그를 만들지 않는다(ADR 0013).
- `alsoPublish` 게시 커밋은 여러 앱 파일을 함께 바꾸므로 그 커밋을 revert 하면 모든 앱이 같이 돌아간다. 앱 하나만 되돌리려면 포털 롤백(앱별 `values-image.yaml` 되살리기)을 쓰거나 그 파일만 되돌린다.
- 이미지 digest 는 분기마다 갱신한다(design.md §3.7.1). 갱신은 `docker buildx imagetools inspect <image:tag>` 의 index digest 로 한다.
