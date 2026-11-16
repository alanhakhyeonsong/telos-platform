# 검토: 빌드 캐시, 이미지 레이어 캐시, 레지스트리 캐시와 빌드 Agent 부하

- 날짜: 2026-11-16
- 상태: 일부 결정 (2026-11-17). 의존성 캐시는 PVC 와 의존성 프록시 둘 다, 레이어 캐시는 테넌트 캐시 전용 프로젝트로 정해 ADR 0015, design.md §3.12, §6.3 에 옮겼다. 나머지(§8 목록의 [제안], §9 미결정)는 해당 단계에서 정한다.
- 관련: design.md §3.7, §3.7.1, §3.7.2, §3.12, §3.15, §3.16, §4.4, §6.3, §8.2, ADR 0008·0009·0011
- 표기: `[제안]`, `[미결정]`, `(라이브 미검증)` 은 design.md §2.1 규약을 따른다. 실측이 아닌 수치는 모두 "추정" 으로 적는다.

## 1. 목적

1. 3단계 실측에서 빌드 시간 대부분이 **매번 반복되는 내려받기**(Gradle 배포판·의존성, Agent 이미지, 기반 이미지)였다. 생태계별 의존성 캐시, BuildKit 레이어 캐시, 레지스트리 캐시의 선택지를 비교하고 권장안을 정한다.
2. 캐시가 테넌트 격리(ADR 0008)와 신뢰 수준 분리(§6.3 "PR 빌드는 읽기만")를 깨지 않는 구조를 정한다.
3. 서비스·테넌트가 늘었을 때 Agent 동시성, 공정성, 빌드 노드 용량을 어떻게 잡을지 산정 방법과 대략의 수치를 남긴다.
4. 로컬 프로필에서 지금(4단계 전) 할 일과 이후 단계로 미룰 일을 나누고, design.md·ADR 반영 목록을 만든다.

## 2. 배경

- 빌드 하나는 일회용 Agent Pod 하나다(§3.7). 그 안에 `jnlp`, 빌드 컨테이너(Gradle 등), rootless BuildKit 사이드카가 있고, BuildKit 은 `--oci-worker-no-process-sandbox` 로 돈다. 즉 `RUN` 단계가 buildkitd 와 PID 네임스페이스를 공유한다(§3.7 채택 [확정]). 이 사실은 BuildKit 을 여러 빌드가 공유할지 판단할 때 결정적이다(§4.5).
- 툴체인은 java/kotlin(Gradle·Maven), Go, npm, pnpm 다섯 가지를 필수로 지원한다(§3.7.1). 의존성 미러 설정은 `telos-build-sources` ConfigMap 으로 주입하고, `package-repository`(Nexus)는 선택 역할이라 로컬은 꺼져 있다(§3.16, `profiles/local/capabilities.yaml`).
- Harbor 는 `container-registry` 의 구현체이고 로컬은 `in-cluster`, 대상 환경은 클러스터 밖 VM(HA) `external` 이 후보다(§3.12.3, ADR 0011). 노드는 레지스트리 CA 만 신뢰하고 자격 증명을 갖지 않는다(ADR 0011).
- §6.3 은 "Gradle·Maven 은 프로젝트별 PVC 또는 원격 캐시, BuildKit 레이어는 레지스트리 캐시를 후보" 로만 적고, 구체 구조와 캐시 쓰기 권한 집행 방법이 없다.
- §3.7.1 은 "빌드 이미지는 레지스트리 캐시(§3.12)로 미리 받아 둔다" 고 적었지만 §3.12 에는 레지스트리 캐시(프록시) 설계가 없다. 이 문서가 그 빈칸을 채운다.

## 3. 현재 상태 (실측)

출처는 [로컬 환경 프로필](../profiles/local-k3d.md) 실측 기록, [lessons-log](../lessons-log.md), `telos-gitops`, `telos-sample-app` 의 현재 파일이다.

### 3.1 측정값

| 항목 | 값 | 출처 |
|---|---|---|
| `make verify-stage3` 정상 빌드 | 8분 4초. Gradle 배포판을 매번 내려받음 | local-k3d.md 실측 기록 |
| 실패 빌드 (테스트 실패) | 3분 56초 | 같음 |
| 새 노드 첫 빌드의 `jenkins/inbound-agent`(jdk25) 내려받기 | 약 2분 40초. Agent 연결 대기 기본 100초를 넘겨 Pod 재생성과 쿼터 초과 연쇄 | 같음, lessons-log 3단계 |
| 클러스터 재생성 직후 Argo CD 이미지(218 MB, quay.io) | 10분 이상 걸린 사례 | 같음, lessons-log 2단계 |
| BuildKit 이미지 빌드 자체 | 약 10초 (rootless, 단순 이미지) | design.md §3.7 |
| 3단계 완료 시점 k3d 메모리 | 합계 약 6.0 GiB. 빌드 노드(agent-1)는 빌드가 없을 때 0.23 GiB | local-k3d.md |
| Docker 할당 | CPU 10, 메모리 약 13.7 GiB | 같음 |
| 빌드 중 메모리 최고치 | 미측정 | 같음 |

### 3.2 현재 구성에서 캐시가 사라지는 지점

| 대상 | 현재 위치 | 결과 |
|---|---|---|
| Gradle wrapper 배포판, 의존성 | `GRADLE_USER_HOME=/home/jenkins/agent/.gradle` (작업 공간 emptyDir) | 빌드마다 처음부터 내려받는다 |
| BuildKit 상태(레이어, 기반 이미지) | `buildkit-state` emptyDir | 빌드마다 기반 이미지(`eclipse-temurin:25-jre`, amd64·arm64 두 벌)를 다시 받는다 |
| 노드 이미지(inbound-agent, JDK, buildkit) | 노드 containerd. 레지스트리 미러 없음 (`registries.yaml` 은 Harbor CA 신뢰만) | 같은 노드에서는 남지만 클러스터를 다시 만들거나 새 노드가 생기면 Docker Hub·quay.io 에서 다시 받는다 |
| Harbor 자신 | `in-cluster`, local-path | `make down` 하면 이미지와 함께 사라진다 (ADR 0011 의 알려진 손실) |

### 3.3 현재 동시성·자원 값

| 항목 | 값 | 위치 |
|---|---|---|
| 테넌트 cloud 동시 빌드 | `containerCap: 1` (cloud `build-platform`, `build-team-sample` 각각) | `clusters/mgmt/jenkins/values.yaml` |
| 전역 동시 빌드 한도 | **없음.** 테넌트 cloud 마다 1이라 테넌트 2개면 최대 2 | 같음 |
| 샘플 앱 Agent Pod 요청량 | jnlp 200m/256Mi, gradle 1 CPU/1536Mi, buildkit 500m/512Mi, 합계 **1.7 CPU, 2.25 GiB** | `telos-sample-app/Jenkinsfile`, values `agent.resources` |
| 샘플 앱 Agent Pod 메모리 상한 | 512Mi + 2560Mi + 1536Mi = **4.5 GiB** | 같음 |
| `team-sample` 쿼터 | pods 2, requests.cpu 2, requests.memory 3Gi, limits.memory 5Gi (Agent Pod 1개만 들어간다) | `tenants/team-sample.yaml` |
| `platform` 쿼터 | pods 4, requests.cpu 4, requests.memory 6Gi, limits.memory 10Gi | `tenants/platform.yaml` |
| Agent 연결 대기 | 600초 | values `agent.connectTimeout` |
| Controller | executors 0, 힙 1 GB, 빌드 기록 30개(샘플 앱 Jenkinsfile) | values, Jenkinsfile |
| 빌드 네임스페이스 송신 | 기본 차단, DNS·CI 엔진·공인 인터넷만. 사설 대역 역할 서비스는 `privateEgress` 로 개별 허용 | `charts/telos-build-namespace` |

관찰:

- 샘플 앱 Dockerfile 은 `RUN` 이 없고 JAR 을 파이프라인이 만든다. 그래서 지금은 **BuildKit 레이어 캐시의 이득이 작고, 기반 이미지 내려받기와 Gradle 쪽 비용이 대부분이다.** 레이어 캐시는 Dockerfile 안에서 빌드하는 생태계(Go·Node 다단계 빌드)에서 커진다.
- 빌드 시간 8분 중 의존성·배포판 내려받기 비중은 단계별 시간을 따로 재지 않았다. 4단계 전 측정 항목으로 둔다(§7).

## 4. 선택지 비교

### 4.1 의존성·빌드 캐시 보관 방식 (생태계 공통)

| 선택지 | 동작 | 장점 | 단점·위험 | 판단 |
|---|---|---|---|---|
| A. 캐시 없음 (현재) | 매 빌드 원본에서 받음 | 오염 위험 없음, 단순 | 빌드 시간·외부 트래픽·공개 저장소 장애 노출 | 기준선 |
| B. 테넌트 RWO PVC | 테넌트 빌드 네임스페이스에 캐시 PVC 하나, Agent Pod 가 마운트 | 구현 단순, 네임스페이스 단위라 테넌트 격리가 자연스럽다 | RWO 는 한 노드에 묶임. local-path 는 용량을 강제하지 않음. 동시 쓰기는 도구별 잠금에 의존 | **로컬 프로필 권장** |
| C. 테넌트 RWX PVC (NFS, CephFS, EFS 등) | 여러 빌드 노드에서 같은 캐시 | 노드 수와 무관 | Gradle 은 네트워크 파일시스템 위 공유 홈의 잠금을 보장하지 않는다(라이브 미검증). 지연이 커서 이득이 줄어든다. k3s local-path 는 RWX 미지원 | 비권장 |
| D. hostPath·노드 로컬 공유 디렉토리 | 노드 디스크를 여러 빌드가 공유 | 가장 빠름 | hostPath 는 Kyverno 로 금지(§3.7). 테넌트 경계를 넘는다 | **제외** |
| E. 캐시 아카이브 (오브젝트 저장소) | 시작 시 키(잠금파일 해시)로 내려받아 풀고, 보호 브랜치 빌드만 끝에 올림. Jenkins Job Cacher 플러그인 류 | 노드 무관, 키 단위라 오염 범위가 좁고 만료가 쉽다. 쓰기 권한을 자격 증명으로 분리 가능 | 압축·전송 시간, 오브젝트 저장소 필요, 플러그인 추가(§3.7.2) | **대상 환경 후보** |
| F. 의존성 프록시 (`package-repository`) | Nexus 등이 공개 저장소를 프록시. 빌드는 매번 받지만 사내망에서 받음 | 노드·테넌트 무관, 공개 저장소 장애·속도 제한 완화, PR 빌드도 안전하게 이득 | 압축 해제·해석 시간은 남는다. 로컬은 메모리 때문에 꺼져 있음(JVM 2~3 GB 추정) | **대상 환경 기본 층**, 로컬은 선택 |
| G. 캐시를 이미지에 포함 | 빌드 이미지에 자주 쓰는 배포판·의존성 미리 포함 | 내려받기 0 | 테넌트·프로젝트마다 의존성이 달라 일반화 불가. 이미지 비대 | Gradle **배포판** 만 부분 적용 가능 |
| H. 원격 빌드 캐시 (Gradle HTTP build cache 노드) | 태스크 출력 재사용 | 다중 모듈·대형 프로젝트에서 큰 효과 | 테넌트별 캐시·자격 증명 필요, 운영 대상 추가. 작은 앱은 효과 미미 | 후속 [제안] |

### 4.2 생태계별 세부

| 생태계 | 캐시 대상 | 동시 접근 | 읽기 전용 소비 방법 (PR 빌드) | 정리 |
|---|---|---|---|---|
| Gradle | `caches/modules-2`(의존성), `wrapper/dists`(배포판), `caches/build-cache-1`(로컬 빌드 캐시) | 같은 노드 여러 프로세스는 Gradle 파일 잠금으로 안전 | `GRADLE_RO_DEP_CACHE` 로 읽기 전용 의존성 캐시 지정, 쓰기 홈은 emptyDir. wrapper 배포판은 읽기 전용 경로에서 쓸 수 있는지 미검증 (잠금 파일 생성 문제) | Gradle 자동 정리(init script `caches { ... removeUnusedEntriesAfterDays }`) |
| Maven | `~/.m2/repository` | 기본 로컬 저장소는 다중 프로세스 안전이 약하다. Maven 3.9 의 resolver 파일 잠금(`aether.syncContext.named.factory=file-lock`)을 켠다 | Maven 3.9+ `maven.repo.local.tail` 로 읽기 전용 꼬리 저장소 지정 (라이브 미검증) | 주기 삭제 또는 PVC 재생성 |
| Go | `GOMODCACHE`(모듈), `GOCACHE`(컴파일) | go 명령이 잠금. 동시 사용 가능 | `GOPROXY=file://<캐시>/cache/download,<원래 GOPROXY>` 로 모듈 캐시를 읽기 전용 프록시처럼 사용, `GOCACHE` 는 emptyDir | `go clean -modcache` 주기 또는 재생성 |
| npm | `~/.npm/_cacache` (내용 주소, 무결성 해시 검증) | cacache 는 동시 쓰기에 비교적 안전 | 연쇄 캐시 기능이 없다. PR 은 의존성 프록시(F)로 받거나 캐시 없이 `npm ci` | `npm cache verify` |
| pnpm | store (`store-dir`), 내용 주소 | store 잠금 지원 | 연쇄 기능 없음. npm 과 같음 | `pnpm store prune` |

생태계 공통 주의:

- **비밀값을 캐시에 두지 않는다.** 캐시는 홈 전체가 아니라 하위 경로만 마운트한다(`GRADLE_USER_HOME/caches/modules-2`, `wrapper/dists`). `gradle.properties`·`init.gradle`·`settings.xml`·`.npmrc`·`.netrc` 처럼 자격 증명이 들어갈 수 있는 파일은 캐시 밖(ConfigMap·Secret 마운트, 환경변수)에 둔다. 캐시 PVC 를 주기적으로 `grep` 으로 점검하는 것은 보조 수단이다.
- pnpm 은 store 와 `node_modules` 가 다른 파일시스템이면 하드링크 대신 복사한다. 캐시 PVC 를 쓰면 이득이 내려받기 시간에만 생긴다.
- npm·pnpm 은 잠금파일 무결성 해시로 내용을 검증하므로 내용 변조 위험은 작다. Gradle·Maven 은 의존성 검증(`gradle/verification-metadata.xml`, 체크섬 정책)을 켜지 않으면 캐시 변조를 잡지 못한다. 표준 템플릿에서 Gradle 의존성 검증을 권장 항목으로 둔다 [제안].

### 4.3 BuildKit 이미지 레이어 캐시

| 선택지 | 동작 | 장점 | 단점·위험 |
|---|---|---|---|
| L1. 캐시 없음 (현재) | emptyDir 상태 | 단순, 오염 없음 | 기반 이미지·레이어 매번 처리 |
| L2. 레지스트리 캐시 `--export-cache/--import-cache type=registry` | Harbor 에 캐시 매니페스트 저장, 다음 빌드가 가져옴 | 일회용 Pod 와 맞다. 노드 무관. 쓰기 권한을 robot 으로 분리 가능 | Harbor 저장 공간, 정리 정책 필요. `--mount=type=cache` 내용은 내보내지 않는다 |
| L3. inline 캐시 (`--export-cache type=inline`) | 결과 이미지에 캐시 메타데이터 포함 | 추가 저장소 없음 | `mode=min` 만 가능(최종 단계 레이어만). 다단계 빌드 이득이 작다 |
| L4. buildkitd 상태 PVC | 테넌트 PVC 를 buildkitd 상태 디렉토리로 | `--mount=type=cache` 도 유지 | buildkitd 상태는 한 데몬만 열 수 있다. 동시 빌드 2개면 PVC 가 2개 필요. 오염 시 정리 어려움 |
| L5. 공유 원격 buildkitd (§4.5) | 상태가 데몬에 남음 | 가장 빠름 | 프로세스 샌드박스가 꺼진 지금은 격리 문제(§4.5) |

`mode` 선택:

| 모드 | 내보내는 것 | 판단 |
|---|---|---|
| `min` | 최종 이미지에 들어간 레이어 | COPY 만 있는 현재 Dockerfile 이면 충분. 저장량 작음 |
| `max` | 중간 단계(빌드 스테이지)까지 모든 레이어 | Go·Node 다단계 빌드에서 의존성 설치 단계를 재사용. 저장량이 커진다 |

권장 설정 [제안] (Harbor 2.16 과 조합은 라이브 미검증):

```sh
# 보호 브랜치 빌드: 가져오고 내보낸다
buildctl-daemonless.sh build ... \
  --import-cache type=registry,ref="${CACHE_REGISTRY}/${CACHE_PROJECT}/${APP}:main" \
  --export-cache type=registry,ref="${CACHE_REGISTRY}/${CACHE_PROJECT}/${APP}:main",mode=max,image-manifest=true,oci-mediatypes=true,ignore-error=true

# PR 빌드: 가져오기만 한다 (쓰기 자격 증명 없음)
buildctl-daemonless.sh build ... \
  --import-cache type=registry,ref="${CACHE_REGISTRY}/${CACHE_PROJECT}/${APP}:main"
```

- `image-manifest=true` 는 캐시를 이미지 인덱스가 아닌 단일 매니페스트로 쓴다. 인덱스 형태 캐시를 거부하는 레지스트리용이며, BuildKit v0.21 부터 기본값이다(출처: Docker 문서). 사용 중인 v0.35.0 이면 생략해도 되지만 의도를 드러내려고 명시한다.
- `ignore-error=true` 로 캐시 내보내기 실패가 빌드 실패가 되지 않게 한다. §6.3 "캐시가 없으면 원본에서 다시 빌드" 와 같은 원칙이다.

캐시 저장 위치:

| 선택지 | 예 | 장점 | 단점 |
|---|---|---|---|
| C1. 테넌트 프로젝트 안 하위 저장소 | `<tenant>/<app>/buildcache` | 프로젝트·robot 을 늘리지 않는다 | **§3.12.2 정책과 충돌.** 태그 불변 규칙이 같은 태그(`:main`) 덮어쓰기를 막고, "서명 없는 이미지 pull 금지" 프로젝트 설정이 서명 없는 캐시 매니페스트의 가져오기를 막는다. 보존 규칙도 이미지와 섞인다. `ci-push` robot 이 이미지와 캐시를 함께 쓰므로 PR 빌드에 줄 읽기 전용 자격 증명을 따로 만들 수 없다 |
| C2. 테넌트 캐시 전용 프로젝트 | `<tenant>-cache/<app>:main` | 태그 불변·서명 강제·취약점 차단을 끈 채로 둘 수 있다. 저장 쿼터·보존·GC 를 따로 건다. robot 을 `cache-rw`(보호 브랜치), `cache-ro`(PR) 로 나눈다 | 테넌트당 프로젝트 2개, robot 2개 추가. 프로비저너(5단계) 범위 증가 |

판단: **C2** [제안]. 캐시는 배포 산출물이 아니므로 산출물 정책(불변·서명·보존)과 분리하는 편이 맞다. 캐시 프로젝트 이미지는 대상 클러스터가 pull 하지 않는다(대상 클러스터 `pull` robot 에 권한을 주지 않는다).

정리 정책 [제안]:

- 캐시 프로젝트에 저장 쿼터(테넌트당 시작값 10 GiB, 추정)를 건다.
- 보존 규칙: 저장소별 "최근 push 된 태그 N개(시작값 3)" 와 "최근 14일 안에 pull 된 것" 유지. 같은 태그를 덮어쓰면 이전 매니페스트는 태그 없는 산출물이 되므로, GC 에서 태그 없는 산출물 삭제를 켠다. 보존 규칙은 태그만 지우고 공간은 GC 가 회수한다.
- 태그 불변 규칙은 캐시 프로젝트에 두지 않는다.

멀티 아키텍처 비용:

- 현재 샘플 앱은 `RUN` 이 없어 에뮬레이션 없이 amd64·arm64 index 가 나온다(Dockerfile 주석, 3단계 실측).
- `RUN` 이 있는 Dockerfile 을 다른 아키텍처로 빌드하면 QEMU 에뮬레이션이 필요하다. 에뮬레이션 단계는 네이티브보다 수 배에서 수십 배 느리다(추정, 컴파일 위주 단계일수록 크다). 로컬은 Docker Desktop VM 이 amd64 에뮬레이션을 제공해 동작하지만(호스트 실측), 대상 환경 amd64 노드에서 arm64 를 에뮬레이션하려면 노드에 binfmt 등록이 필요하고, 그 등록은 특권 컨테이너가 한다. 빌드 네임스페이스 특권 금지 원칙(§3.7)과 충돌하므로 플랫폼 운영자 DaemonSet 으로 분리해야 한다.
- 표준 템플릿 권장 [제안]: Dockerfile 은 "빌드 단계 `FROM --platform=$BUILDPLATFORM` 에서 교차 컴파일(Go `GOOS/GOARCH`, JVM·Node 는 아키텍처 독립 산출물) → 실행 단계는 COPY 만" 형태로 쓴다. 이러면 에뮬레이션 비용이 사라지고 레이어 캐시도 아키텍처별로 두 번 쌓이지 않는다. 네이티브 실행이 꼭 필요한 빌드(네이티브 애드온)는 아키텍처별 빌드 노드 풀을 두는 방식으로 미룬다 [미결정].

### 4.4 기반·도구 이미지용 레지스트리 캐시

pull 주체가 두 종류라는 점이 중요하다.

| pull 주체 | 무엇을 받나 | 어떤 설정을 따르나 |
|---|---|---|
| 노드 containerd (kubelet) | Agent 이미지(inbound-agent, JDK, Go, Node, buildkit), 플랫폼 도구 이미지(Argo CD, Harbor 등) | 노드 `registries.yaml` (k3s), 관리형 K8s 는 노드 containerd 설정 |
| Pod 안 BuildKit | Dockerfile 의 `FROM` 기반 이미지 | `buildkitd.toml` 의 `[registry."docker.io"] mirrors`. **노드 미러 설정은 적용되지 않는다** |

선택지:

| 선택지 | 내용 | 장점 | 단점 |
|---|---|---|---|
| R1. 캐시 없음 (현재) | 노드·BuildKit 이 원본에서 받음 | 단순 | Docker Hub 비인증 상한(IPv4 주소당 시간당 10회, 출처 참고), 원본 장애·지연이 그대로 빌드 실패로 옴 |
| R2. Harbor 프록시 캐시 프로젝트 | `dockerhub-proxy`, `quay-proxy`, `ghcr-proxy`, `k8s-proxy` 프로젝트. 원본 엔드포인트에 Docker Hub 계정 자격 증명을 둬 인증 상한을 쓴다 | 설계의 레지스트리 하나로 모인다. 원본 장애 시 캐시된 것은 계속 제공. 매니페스트 확인 HEAD 요청은 Docker Hub 상한에 세지 않는다 | Harbor 가 내려가면 미러도 내려간다. 새 프록시 프로젝트는 기본 보존 규칙(7일)이 생긴다. 로컬은 `make down` 마다 사라진다 |
| R3. 클러스터 밖 pull-through 캐시 (CNCF distribution `registry` 프록시 모드) | 원본마다 컨테이너 하나, Docker 볼륨에 보관 | Harbor·클러스터와 수명이 분리돼 **닭과 달걀 문제가 없고 클러스터 재생성 후에도 남는다.** 메모리 수십 MB 수준(추정) | 인스턴스 하나에 원본 하나. 운영 대상이 하나 늘고, 대상 환경에서는 Harbor 와 중복 |
| R4. 노드 사전 적재 (k3d `image import`, k3s `agent/images` tarball) | 노드에 이미지를 넣어 둠 | 네트워크 없음 | 템플릿이 digest 로 고정돼 있는데 `docker save` 로 옮긴 이미지는 레지스트리 매니페스트 digest 가 보존되지 않아 결국 다시 받을 수 있다(라이브 미검증). 노드마다 반복 |
| R5. 사전 받기 DaemonSet (워밍) | 빌드 노드에 Agent 이미지들을 initContainer 로 가진 DaemonSet | 새 노드 첫 빌드 대기(2분 40초 실측)를 빌드 경로에서 뺀다 | 이미지 목록을 템플릿 카탈로그와 같이 관리해야 한다. 미러(R2·R3)와 함께 써야 빠르다 |
| R6. k3s 내장 P2P 미러 (Spegel, `--embedded-registry`) | 노드끼리 이미지 공유 | 추가 서비스 없음 | k3s 전용. 첫 pull 은 여전히 원본. 관리형 K8s 에서 쓸 수 없다 |

노드 미러 설정 예 (k3s, [제안], 라이브 미검증):

```yaml
# profiles/<프로필>/k3d/registries.yaml (빌드 노드·대상 클러스터 노드용)
mirrors:
  docker.io:
    endpoint: ["https://harbor.telos.internal"]
    rewrite:
      "^(.*)$": "dockerhub-proxy/$1"     # library/eclipse-temurin → dockerhub-proxy/library/eclipse-temurin
  quay.io:
    endpoint: ["https://harbor.telos.internal"]
    rewrite:
      "^(.*)$": "quay-proxy/$1"
  ghcr.io:
    endpoint: ["https://harbor.telos.internal"]
    rewrite:
      "^(.*)$": "ghcr-proxy/$1"
configs:
  "harbor.telos.internal":
    tls:
      ca_file: /etc/telos/ca.crt          # 인증 정보는 넣지 않는다 (ADR 0011)
```

- k3s 는 미러가 실패하면 기본 엔드포인트로 되돌아간다(`--disable-default-registry-endpoint` 를 쓰지 않는 한). 이 되돌아감이 닭과 달걀 문제의 안전장치다. 폐쇄망 대상 환경에서는 되돌아감을 끄고, 대신 플랫폼 노드 이미지를 별도 경로로 공급해야 한다 [미결정].
- docker.io 재작성은 기본 Docker Hub 엔드포인트에는 적용되지 않는다는 k3s 문서 사례가 있다. 재작성 규칙이 실제로 프록시 경로로 가는지 Harbor 접근 로그로 확인한다(라이브 미검증).
- k3s 2026 하반기 릴리스부터 시스템 이미지를 ghcr.io 에서 받는다는 공지가 있다(출처). `ghcr-proxy` 가 필요한 이유가 하나 더 생긴다.
- 프록시 프로젝트는 공개(익명 pull)로 둔다 [제안]. 노드가 자격 증명을 갖지 않는다는 ADR 0011 을 지키면서 미러를 쓸 수 있다. 내용이 원래 공개 이미지라 테넌트 격리 문제는 없다. 대신 Harbor 에 닿는 누구나 원본 상한을 소모할 수 있으므로 `ops` Gateway 접근 제한(§6.1.1, §8.2)이 전제다. 대상 환경에서 공개 프로젝트를 허용하지 않으면 노드에 프록시 전용 pull robot 을 두는 예외를 ADR 0011 에 적는다 [미결정].
- BuildKit 쪽은 `telos-build-sources` 의 `buildkitd.toml` 에 미러를 추가한다. 미러 값에 경로(`harbor.telos.internal/dockerhub-proxy`)를 쓸 수 있는지 v0.35.0 에서 확인한다(라이브 미검증). 안 되면 Dockerfile 기반 이미지를 `ARG BASE_REGISTRY` 로 받는 표준 Dockerfile 규칙으로 대체한다.

닭과 달걀 (Harbor 가 자기 미러에 의존하지 않게):

- Harbor, 그 앞단(Envoy Gateway, cert-manager), Argo CD, CoreDNS·k3s 시스템 이미지는 미러가 없거나 내려가도 받아져야 한다.
- 방법 1 [제안]: 미러 설정을 **빌드 노드와 대상 클러스터 노드에만** 둔다. 플랫폼 노드(Harbor 가 사는 노드)는 미러 없이 원본에서 받는다. k3d 는 노드별 `registries.yaml` 마운트(nodeFilters)로 나눈다.
- 방법 2: 모든 노드에 미러를 두고 기본 엔드포인트 되돌아감에 기대기. Harbor 가 내려간 동안 pull 마다 실패 후 재시도 지연이 붙는다.
- `external` 배치(클러스터 밖 VM HA)에서는 Harbor 가 클러스터 수명과 분리되므로 이 문제는 크게 줄어든다. 단 VM 쪽 Harbor 컨테이너 이미지는 VM 프로비저닝(Ansible)이 원본이나 오프라인 묶음에서 받는다.

`external` Harbor HA 와의 관계:

- 프록시 캐시 프로젝트도 Harbor 저장소(S3 호환 또는 공유 볼륨)에 쌓이므로 HA 구성의 저장소 외부화를 그대로 따른다.
- 여러 클러스터(Management, Alpha, Beta, Prod)가 같은 프록시를 쓰게 되어 캐시 적중률이 오른다. 반대로 Harbor 장애가 모든 클러스터의 새 이미지 pull 에 영향을 주므로, 대상 환경의 되돌아감 정책을 Harbor 가용성 목표와 같이 정한다 [미결정].

### 4.5 BuildKit 배치: 빌드마다 사이드카 대 공유 buildkitd

| 선택지 | 격리 | 캐시 | 자원 | 판단 |
|---|---|---|---|---|
| K1. 빌드마다 사이드카 (현재, §3.7) | 빌드 하나가 Pod 하나. 샌드박스가 꺼진 영향이 그 Pod 에서 끝난다 | 레지스트리 캐시(L2)로 보완 | 빌드마다 buildkitd 기동(수 초, 추정), 요청 500m/512Mi | **유지 [제안]** |
| K2. 테넌트별 buildkitd Deployment + 상태 PVC, mTLS | 같은 테넌트의 빌드가 한 데몬을 공유. `--oci-worker-no-process-sandbox` 라 한 빌드의 `RUN` 이 같은 데몬의 다른 빌드 프로세스·환경(빌드 비밀값 포함)을 볼 수 있다. PR 빌드와 보호 브랜치 빌드가 섞이면 신뢰 수준 분리가 깨진다 | 데몬 상태와 `--mount=type=cache` 유지, 가장 빠름 | 데몬이 상시 메모리 점유(추정 1~2 GB), mTLS 인증서 발급·회전 | 조건부 후속 |
| K3. 전 테넌트 공유 buildkitd | 테넌트 경계를 넘어 같은 문제 | 최고 적중률 | 가장 적음 | **제외** |

K2 를 다시 볼 조건: 사용자 네임스페이스 안 root buildkitd 실험(§3.7 후속 실험)으로 프로세스 샌드박스를 되살렸을 때, 그리고 데몬을 "테넌트 × 신뢰 수준(보호 브랜치 전용)" 단위로 둘 때. 그 전까지 BuildKit 이 빌드 시간의 주된 원인이 되면 레지스트리 캐시 `mode=max` 와 교차 컴파일 Dockerfile 로 먼저 줄인다.

## 5. 권장안

### 5.1 요약

| 층 | 로컬 프로필 (지금) | 대상 환경 | 상태 |
|---|---|---|---|
| 노드 이미지 | 클러스터 밖 pull-through 캐시(R3) + 빌드 노드 사전 받기(R5) | Harbor 프록시 캐시 프로젝트(R2) + 노드 미러, 빌드 노드 풀 사전 받기 | [제안] |
| BuildKit 기반 이미지 | `buildkitd.toml` 미러 → Harbor 프록시 프로젝트(R2) | 같음 | [제안] (라이브 미검증) |
| 의존성 | 테넌트 RWO PVC(B), 보호 브랜치 쓰기 / PR 읽기 전용 | 의존성 프록시(F) 기본 + 캐시 아카이브(E) 또는 노드 고정 PVC | [제안] / [미결정] |
| 이미지 레이어 | 레지스트리 캐시(L2), 테넌트 캐시 전용 프로젝트(C2) | 같음 | [제안] |
| BuildKit 배치 | 빌드마다 사이드카(K1) 유지 | 같음. 샌드박스 복구 후 K2 재검토 | [제안] |

로컬 프로필에서 노드 이미지 층을 Harbor 가 아니라 클러스터 밖 캐시로 두는 이유: 측정된 가장 큰 지연(Argo CD 10분 이상, inbound-agent 2분 40초)은 모두 **클러스터를 새로 만든 직후** 에 났다. 그 시점에는 `in-cluster` Harbor 도 비어 있거나 아직 없다. 클러스터 밖 캐시는 이 지연을 없애고, Harbor 프록시 경로(대상 환경 설계)는 BuildKit 기반 이미지로 로컬에서도 검증한다. 이 차이는 로컬 프로필 문서에 "프로필 차이" 로 기록한다. TLS 는 로컬 CA 로 발급한다(HTTP 레지스트리 금지 [확정], §3.12.3).

### 5.2 캐시·레지스트리 데이터 경로

```mermaid
flowchart LR
    subgraph upstream ["공개 원본"]
        DH["docker.io"]
        QY["quay.io"]
        GH["ghcr.io"]
        PKG["Maven Central, Gradle Plugin Portal,<br/>proxy.golang.org, npm registry"]
        GDIST["services.gradle.org<br/>(wrapper 배포판)"]
    end

    subgraph hostcache ["로컬 프로필 전용: 클러스터 밖 pull-through 캐시"]
        RC["registry 프록시 x 원본별<br/>Docker 볼륨, 로컬 CA TLS"]
    end

    subgraph harbor ["Harbor (container-registry)"]
        PX["프록시 캐시 프로젝트<br/>dockerhub-proxy, quay-proxy, ghcr-proxy<br/>공개, 자격 증명은 원본 엔드포인트에만"]
        TP["테넌트 프로젝트 tenant<br/>앱 이미지, 서명, 불변"]
        CP["테넌트 캐시 프로젝트 tenant-cache<br/>BuildKit 레이어 캐시, 쿼터, 보존+GC"]
    end

    NX["package-repository (Nexus)<br/>공용 프록시 저장소, 선택"]

    subgraph buildns ["telos-build-tenant 네임스페이스"]
        subgraph pod ["Agent Pod (일회용)"]
            JN["jnlp"]
            BC["빌드 컨테이너<br/>Gradle, Maven, Go, Node"]
            BK["buildkit rootless"]
        end
        PVC[("테넌트 캐시 PVC<br/>보호 브랜치 RW, PR RO")]
    end

    NODE["빌드 노드 containerd<br/>registries.yaml 미러"]

    NODE -->|"Agent 이미지 pull"| RC
    RC -->|"캐시 없음"| DH
    RC -->|"캐시 없음"| QY
    RC -->|"캐시 없음"| GH
    NODE -.->|"대상 환경: 미러"| PX
    BK -->|"FROM 기반 이미지 (buildkitd.toml 미러)"| PX
    PX -->|"캐시 없음 또는 매니페스트 확인"| DH
    BC -->|"의존성 해석"| PVC
    BC -->|"캐시 없음"| NX
    BC -.->|"Nexus 꺼짐"| PKG
    NX --> PKG
    BC -->|"wrapper 배포판"| PVC
    PVC -.->|"캐시 없음"| GDIST
    BK -->|"import-cache (모든 빌드)"| CP
    BK -->|"export-cache (보호 브랜치만, cache-rw robot)"| CP
    BK -->|"push (게시, ci-push robot)"| TP
```

### 5.3 캐시 쓰기 권한 집행 (§6.3 "PR 빌드는 읽기만")

| 캐시 | 보호 브랜치 빌드 | PR 빌드 | 집행 수단 |
|---|---|---|---|
| 의존성 PVC | `readOnly: false` 마운트 | `readOnly: true` 마운트 + 도구별 읽기 전용 지정(§4.2) | Pod 템플릿 볼륨의 `readOnly` (커널이 집행). 템플릿 선택은 Shared Library 가 `CHANGE_ID` 로 한다 |
| 레이어 캐시 | `cache-rw` robot 마운트, export | `cache-ro` robot 마운트, import 만 | Harbor robot 권한 |
| 앱 이미지 | `ci-push` (게시 단계) | 마운트하지 않음 | Secret 마운트 여부 (§3.12.1) |

- 전제: 포크 PR 은 Jenkinsfile 을 기준 브랜치의 것으로 실행해야 한다(GitHub Branch Source 의 신뢰 정책). 그렇지 않으면 PR 작성자가 Jenkinsfile 을 고쳐 쓰기 마운트를 요청할 수 있다. 신뢰 정책 값은 멀티브랜치를 도입할 때 Job DSL 기본값으로 고정한다 [제안].
- 테넌트 안에서 오염이 나도 영향은 그 테넌트의 캐시에서 끝난다. 캐시는 테넌트 네임스페이스·테넌트 프로젝트 단위라 **테넌트 사이에는 공유하지 않는다** [제안].
- 오염 의심 시 복구: 캐시 PVC 를 지우고 다시 만들거나(차트가 재생성), 캐시 프로젝트 저장소를 비운다. 캐시는 언제 지워도 되는 것으로 취급한다. 런북에 넣는다.
- CI 엔진 계정은 빌드 네임스페이스의 PVC 생성·삭제 권한을 이미 가진다(`rbac.yaml`). 캐시 PVC 는 차트(GitOps)가 만들고, CI 엔진 권한에서 PVC `delete` 를 뺄지 검토한다 [미결정]. 빼면 Kubernetes 플러그인의 동적 작업 공간 PVC 기능을 못 쓴다.

### 5.4 로컬 캐시 PVC 구체안 [제안]

- `telos-build-namespace` 차트에 `cache.enabled`, `cache.size`(시작값 10Gi), `cache.storageClass` 를 추가하고 PVC `build-cache` 를 만든다. `tenants/<id>.yaml` 이 값을 덮어쓴다.
- ResourceQuota 에 `persistentvolumeclaims`(시작값 2)와 `requests.storage` 를 추가한다.
- local-path 는 용량을 강제하지 않는다. 크기 상한은 도구 자동 정리(Gradle 정리 설정 등)와 "사용량이 상한을 넘으면 PVC 를 지우고 다시 만든다" 로 지킨다. `make status` 에 캐시 사용량을 넣는다.
- 하위 경로 구조: `gradle/caches/modules-2`, `gradle/wrapper/dists`, `maven/repository`, `go/mod`, `go/build`, `npm`, `pnpm-store`. 생태계별 표준 템플릿이 자기 하위 경로만 `subPath` 로 마운트한다.
- 로컬은 빌드 노드가 하나라 RWO 로 충분하다. 대상 환경에서 빌드 노드가 여럿이면 RWO PVC 가 첫 사용 노드에 묶이므로 E(캐시 아카이브)나 F(의존성 프록시)로 바꾼다(§7 3기).

## 6. 부하·용량 산정

### 6.1 동시성 구조

```mermaid
flowchart TD
    EV["커밋 이벤트, 수동 실행"] --> Q["Jenkins 대기열 (FIFO)"]
    Q --> TC{"테넌트 cloud 한도<br/>containerCap"}
    TC -->|"한도 초과"| QW["대기열에 남음<br/>(빌드 Pod 를 만들지 않음)"]
    QW --> TC
    TC -->|"여유"| GC{"전역 한도<br/>(합계 상한 또는 Throttle)"}
    GC -->|"초과"| QW
    GC -->|"여유"| RQ{"테넌트 ResourceQuota"}
    RQ -->|"거부"| FAIL["Pod 생성 실패, 재시도<br/>(쿼터와 한도 불일치 신호)"]
    RQ -->|"통과"| SCH{"스케줄러<br/>ci-build 노드 여유"}
    SCH -->|"부족"| PEND["Pending<br/>connectTimeout 600초 안에 해소돼야 함"]
    PEND -->|"대상 환경"| CA["노드 자동 확장<br/>(Cluster Autoscaler, Karpenter)"]
    CA --> SCH
    PEND -->|"600초 초과"| FAIL
    SCH -->|"배치"| RUN["Agent 실행<br/>빌드 노드, 일회용 Pod"]
    RUN --> DONE["종료, Pod 회수"]
```

원칙 [제안]:

- **대기는 Jenkins 대기열에서 한다.** 스케줄러 Pending 이나 쿼터 거부에 기대면 `connectTimeout` 과 맞물려 Pod 재생성·쿼터 점유 연쇄가 난다(lessons-log 3단계와 같은 모양). 그래서 테넌트 `containerCap` 은 테넌트 쿼터 안에 들어가는 Pod 수 이하, 전역 동시 빌드 합계는 빌드 노드 풀이 받을 수 있는 수 이하로 둔다.
- 불변식: `containerCap × Pod 요청량 ≤ 테넌트 쿼터` (테넌트마다), `Σ containerCap × Pod 요청량 ≤ 빌드 노드 풀 할당 가능량` (자동 확장이 없을 때). `make verify-tenancy` 에 이 검사를 넣는다.
- 전역 한도 방식:

| 방식 | 장점 | 단점 |
|---|---|---|
| 정적 분할 (cloud 한도 합계 ≤ 용량) | 플러그인 추가 없음. 테넌트별 몫이 보장돼 공정 | 쉬는 테넌트 몫이 놀아 활용률이 낮다 |
| Throttle Concurrent Builds 등 전역 범주 한도 | 합계를 직접 제한, 초과 몫 허용 | 플러그인 추가(§3.7.2), 범주를 Shared Library 가 붙여야 함 |
| 노드 자동 확장에 맡김 | 활용률 높음 | 확장 상한과 비용 상한을 따로 둬야 함. 확장 지연이 `connectTimeout` 안이어야 함 |

  로컬은 정적 분할, 대상 환경은 "테넌트 cloud 한도(상한) + 노드 자동 확장(상한 있음)" 을 권장한다 [제안].
- 공정성: 테넌트별 `containerCap` 이 한 테넌트의 독점을 막는다. 같은 테넌트 안 순서는 FIFO. 보호 브랜치 빌드를 PR 빌드보다 먼저 돌리고 싶으면 Priority Sorter 류 플러그인이 필요하다. 지금은 넣지 않는다 [미결정].
- 스케줄링: 빌드 Pod 에 `PriorityClass` `telos-build`(플랫폼보다 낮음, `preemptionPolicy: Never`)를 준다. 빌드는 전용 노드라 플랫폼과 경쟁하지 않지만, 우선순위를 명시하면 공유 클러스터(사내 NKS 등)에서 안전하다. 빌드 노드가 여럿이면 `topologySpreadConstraints`(노드 기준, `whenUnsatisfiable: ScheduleAnyway`)로 퍼뜨린다. 노드 로컬 캐시(RWO PVC)를 쓰면 퍼뜨리기와 캐시 노드 고정이 충돌하므로 대상 환경에서 E·F 를 고르는 이유가 된다.
- 자동 확장 중 축소가 실행 중 빌드를 죽이지 않게 Agent Pod 에 `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"`(Karpenter 는 `karpenter.sh/do-not-disrupt: "true"`)를 붙인다 [제안].

### 6.2 Jenkins Controller 부하

| 항목 | 현재 | 권장 [제안] |
|---|---|---|
| 내장 executor | 0 | 유지 |
| 파이프라인 내구성 | 기본(MAX_SURVIVABILITY) | 전역 기본 `PERFORMANCE_OPTIMIZED`. Controller 재시작 시 실행 중 빌드를 잃을 수 있으나 빌드는 다시 실행하면 같은 결과다(digest 기록은 Record 단계에서만). 디스크 쓰기가 크게 준다 |
| 빌드 기록 보존 | 샘플 앱 Jenkinsfile 에 30개 | build-discarder 전역 기본(예: 30개, 30일)으로 옮겨 사용자 Jenkinsfile 이 빠뜨려도 쌓이지 않게 |
| 로그 | 제한 없음 | 빌드 로그는 Loki 로 보내고(6단계) Jenkins 보존은 짧게. 큰 산출물은 `archiveArtifacts` 하지 않는다 (지금은 `image.json` 만) |
| Shared Library | 미구현 | CPS 변환 비용이 큰 반복·파싱은 `sh`/`readJSON` 이나 `@NonCPS` 로. Controller CPU 를 빌드 수에 비례해 쓰지 않게 |
| 관측 | prometheus 플러그인 설치 | 대기열 길이·대기 시간, cloud 별 실행 수, Agent 기동 시간(이미지 pull 포함)을 §6.5 지표로. 대기 시간 p95 를 증설 판단 기준으로 쓴다 |
| 힙 | 1 GB, 실측 메모리 1.10 GiB | 동시 빌드 수십 개 규모에서는 2~4 GB(추정). Controller 하나가 감당하는 동시 빌드 상한은 대상 환경에서 측정 [미결정] |

### 6.3 빌드 하나의 자원 (실측 값과 추정)

| 항목 | 값 | 근거 |
|---|---|---|
| 요청량 | 1.7 CPU, 2.25 GiB | Jenkinsfile (실측 아님, 설정값) |
| 메모리 상한 | 4.5 GiB | 같음 |
| 실제 최고 사용량 | 미측정. 4단계 전 측정 | |
| 콜드 빌드 시간 | 8분 4초 | 3단계 실측 |
| 웜 빌드 시간 (캐시 적용 후) | 2~4분 (추정) | 의존성·배포판·기반 이미지 내려받기 제거 가정. 측정으로 갱신 |

### 6.4 로컬 프로필 용량

- Docker 할당 13.7 GiB 중 3단계 완료 시점 사용 약 6.0 GiB, 남는 것 약 7.7 GiB (실측 기반 계산).
- 빌드 Pod 상한 4.5 GiB 기준 동시 1개는 들어가고, 2개(9 GiB)는 넘친다. 현재 `containerCap` 합계는 2(테넌트 `platform`, `team-sample`) 라 **두 테넌트가 동시에 빌드하면 메모리가 넘칠 수 있다.** 검증 Job 과 샘플 앱 빌드를 동시에 돌리지 않는 운영 규칙으로 막고 있을 뿐이다.
- 권장 [제안]: 로컬 프로필 전역 동시 빌드 1 을 명시한다. 방법은 (a) `platform` 테넌트 검증 Job 을 스크립트에서 직렬 실행하는 현재 방식 유지 + 문서화, 또는 (b) 전역 범주 한도 플러그인. 로컬에서는 (a) 로 충분하다.
- 처리량: 콜드 8분이면 시간당 약 7회, 웜 3분(추정)이면 시간당 약 20회(추정). 로컬 용도에는 충분하다.
- 캐시 추가에 따른 메모리 변화: 클러스터 밖 pull-through 캐시 수십 MB(추정), Harbor 프록시 프로젝트는 Harbor 자체 메모리에 거의 영향 없음(추정). Nexus 를 켜면 2~3 GB(추정)로 예산을 넘기므로 로컬은 계속 끈다.

### 6.5 대상 환경 예시 (모두 추정)

가정: 테넌트 20개, 앱 100개, 앱당 하루 평균 5회 빌드(PR 포함), 최번시 1시간에 하루 빌드의 20%, 웜 빌드 4분, 빌드 노드 8 vCPU / 32 GiB(할당 가능 약 7.5 CPU / 29 GiB).

| 계산 | 값 |
|---|---|
| 하루 빌드 수 | 100 × 5 = 500 |
| 최번시 빌드 수 | 500 × 0.2 = 100 회/시 |
| 필요한 동시 실행 슬롯 (100% 활용) | 100 × 4분 / 60분 ≈ 7 |
| 목표 활용률 60% 기준 슬롯 | ≈ 12 |
| 노드당 슬롯 (CPU 요청 1.7 기준) | 7.5 / 1.7 ≈ 4 (메모리 상한 4 × 4.5 = 18 GiB, 여유 있음) |
| 필요한 빌드 노드 | 12 / 4 = 3대 |
| 폭주 (100개 앱이 한꺼번에, 예: 공통 의존성 갱신) | 100 / 12 슬롯 × 4분 ≈ 34분에 소진. 콜드면 약 2배 |
| 테넌트 한도 예 | 테넌트당 `containerCap` 2~3. 합계(40~60)는 노드 용량보다 크게 잡고 자동 확장 상한(예: 6대)으로 막는다 |

- 자동 확장: 관리형 K8s(NKS, EKS)에서 빌드 노드 그룹을 최소 1(업무 외 시간 0 가능), 최대 N 으로 둔다. 노드 추가에 걸리는 시간(수 분, 추정)과 첫 이미지 pull 이 `connectTimeout` 600초 안에 끝나야 한다. 사전 받기 DaemonSet 과 레지스트리 미러가 이 조건을 만든다. Karpenter 는 EKS 에서 노드 유형을 빌드 요청에 맞춰 고를 수 있다. NKS 는 제공되는 Cluster Autoscaler 를 쓴다.
- 로컬과 `reference-vm` 은 고정 노드다. 자동 확장은 대상 환경에서만 검증할 수 있다.
- 공유 클러스터(사내 NKS 등)에 빌드 노드를 둘 때는 빌드 노드 그룹 전용 테인트·라벨과 PriorityClass 가 다른 팀 워크로드와의 간섭을 막는 핵심이다.

## 7. 단계별 적용 계획

```mermaid
flowchart LR
    P0["0기: 4단계 전 측정<br/>단계별 시간, 빌드 중 메모리 최고치"]
    P1["1기: 4단계 선행 (로컬)<br/>pull-through 캐시, 사전 받기,<br/>테넌트 캐시 PVC, Gradle 배포판 캐시"]
    P2["2기: 4~5단계<br/>Harbor 프록시 프로젝트, BuildKit 미러,<br/>캐시 프로젝트와 cache-rw/ro robot,<br/>표준 템플릿·Shared Library 반영"]
    P3["3기: 6단계·대상 환경<br/>의존성 프록시, 캐시 아카이브,<br/>자동 확장, 전역 한도, 원격 빌드 캐시"]
    P0 --> P1 --> P2 --> P3
```

| 시기 | 작업 | 완료 확인 | 상태 |
|---|---|---|---|
| 0기 | 샘플 앱 빌드의 단계별 시간(Checkout, Test, Package, Image)과 Gradle 배포판·의존성 내려받기 시간, 빌드 중 `docker stats` 최고치를 기록 | local-k3d.md 실측 기록에 추가 | [제안] |
| 1기 | 클러스터 밖 pull-through 캐시(docker.io, quay.io, ghcr.io, 필요 시 registry.k8s.io)를 `telos-local` 네트워크에 두고, 로컬 CA 로 TLS. 노드 `registries.yaml` 미러를 이 캐시로. `make down` 이 캐시 볼륨을 지우지 않게 | `make down && make up` 뒤 Argo CD 설치 시간, 빌드 노드 첫 Agent 기동 시간 비교 | [제안] |
| 1기 | 빌드 노드 사전 받기 DaemonSet (Agent 이미지 목록은 표준 템플릿 카탈로그에서 생성) | 새 클러스터 첫 빌드에서 `Pulling image` 대기 없음 | [제안] |
| 1기 | `telos-build-namespace` 차트에 캐시 PVC, 쿼터에 PVC·저장량 항목 | `make verify-tenancy` 에 "다른 테넌트 캐시 PVC 마운트 불가" 시험 추가 | [제안] |
| 1기 | 샘플 앱 Jenkinsfile(임시 템플릿)에 Gradle 캐시 하위 경로 마운트, 콜드·웜 빌드 시간 비교 | 웜 빌드 시간이 콜드보다 짧고 결과 digest 규칙은 그대로 | [제안] |
| 2기 | Harbor 프록시 프로젝트 `dockerhub-proxy` 등을 Ansible 기반 설정(ADR 0007)에 추가, 원본 엔드포인트 자격 증명은 `$HOME/.telos/local/secrets/`(5단계 후 OpenBao) | BuildKit 이 `FROM` 을 Harbor 프록시로 받는 것을 Harbor 로그로 확인 | [제안] |
| 2기 | 테넌트 캐시 프로젝트 `<tenant>-cache`, robot `cache-rw`·`cache-ro`, 쿼터·보존·GC | 보호 브랜치 빌드만 export, PR 빌드 export 거부(권한 없음) | [제안] |
| 2기 | 표준 Agent 템플릿(§3.7.1)과 `telosPipeline` 에 캐시 마운트·RO/RW 선택·레지스트리 캐시 인자 반영. 교차 컴파일 Dockerfile 규칙 | Go·npm 샘플로 `mode=max` 효과 측정 | [제안] |
| 2기 | Jenkins 전역 기본값: 파이프라인 내구성, build-discarder | JCasC 반영, Controller 디스크 쓰기량 비교 | [제안] |
| 3기 | `package-repository` 를 켜는 프로필에서 의존성 프록시를 기본 층으로 | `telos-build-sources` 미러 설정 전환만으로 동작 | [제안] |
| 3기 | 빌드 노드가 여럿인 환경의 의존성 캐시: 캐시 아카이브(E) 또는 노드 고정 PVC | [미결정], §9 | [미결정] |
| 3기 | 빌드 노드 자동 확장, 전역 한도, PriorityClass, 축소 보호 어노테이션 | 폭주 시험(N개 동시 요청)에서 대기열 대기만 생기고 Pod 재생성 연쇄 없음 | [제안] |
| 3기 | Gradle 원격 빌드 캐시(테넌트별), 공유 buildkitd(K2) 재검토 | 대형 프로젝트가 생기고, 샌드박스 복구 실험이 성공했을 때 | [미결정] |

## 8. 설계서·ADR 반영 목록

| 위치 | 바꿀 내용 요지 | 표기 |
|---|---|---|
| design.md §3.7 | 동시 빌드 한도를 "테넌트 cloud `containerCap`" 과 "전역 합계" 로 나눠 적고, 불변식(§6.1)과 "대기는 Jenkins 대기열에서" 원칙을 추가. 빌드 Pod PriorityClass, 자동 확장 축소 보호 어노테이션 | [제안] |
| design.md §3.7 BuildKit | 빌드마다 사이드카 유지 이유에 "샌드박스가 꺼진 상태에서 데몬 공유는 빌드 사이 격리를 깬다" 를 명시. 공유 buildkitd 재검토 조건 | [제안] |
| design.md §3.7.1 | 표준 템플릿 필수 항목에 캐시 하위 경로 마운트, PR 읽기 전용 마운트와 생태계별 읽기 전용 지정(`GRADLE_RO_DEP_CACHE`, `maven.repo.local.tail`, Go file 프록시), 레지스트리 캐시 인자, 교차 컴파일 Dockerfile 규칙, Gradle 의존성 검증 권장 추가. "레지스트리 캐시(§3.12)" 참조를 새 §3.12.4 로 | [제안] |
| design.md §3.7.2 | 전역 한도 플러그인(Throttle 류)과 캐시 아카이브 플러그인(Job Cacher 류)은 채택 시 추가하는 후보로만 기록 | [미결정] |
| design.md §3.12.1 | 테넌트 캐시 프로젝트 `<tenant>-cache` 와 robot `cache-rw`(보호 브랜치 빌드), `cache-ro`(PR 빌드) | [제안] |
| design.md §3.12.2 | 정책 적용 범위를 "테넌트 산출물 프로젝트" 로 한정. 캐시 프로젝트는 태그 불변·서명 강제 제외, 쿼터·보존·GC 별도 | [제안] |
| design.md §3.12 (신설 §3.12.4 레지스트리 캐시) | 프록시 캐시 프로젝트(원본별, 공개, 원본 자격 증명), 노드 미러(빌드·대상 노드만), BuildKit 미러, 닭과 달걀 규칙(플랫폼 노드는 미러 없음, 기본 엔드포인트 되돌아감), 로컬 프로필은 클러스터 밖 pull-through 캐시 | [제안] |
| design.md §3.15.2 | 표의 "캐시" 행을 구체화: 의존성 캐시는 테넌트 네임스페이스 PVC(또는 아카이브 키 접두사), 레이어 캐시는 테넌트 캐시 프로젝트. 테넌트 사이 공유 금지 | [제안] |
| design.md §3.16.2 | `telos-build-sources` 계약에 `buildkitd.toml` 미러, 캐시 레지스트리 주소(`CACHE_PROJECT`) 추가. 네트워크 계약에 클러스터 밖 캐시 주소(`privateEgress`)는 빌드 Pod 가 아닌 노드 경로라 불필요함을 명시 | [제안] |
| design.md §3.16.5 | `package-repository` 는 "PR 빌드도 안전하게 이득을 보는 유일한 의존성 층" 이라는 채택 근거 추가 | [제안] |
| design.md §4.4 | CI 구간 Image 단계에 "레이어 캐시 import, 보호 브랜치만 export" | [제안] |
| design.md §6.3 | 후보 나열을 이 문서 §5 권장안으로 교체: 층별 구성, 쓰기 권한 집행 표, 크기 상한·정리, 비밀값 금지 규칙, 측정 기준(콜드·웜) | [제안] |
| design.md §6.2 | 백업 대상 아님 명시: 캐시 PVC, 캐시 프로젝트, 프록시 프로젝트 (모두 재생성 가능) | [제안] |
| design.md §6.5 | Jenkins 대기열 대기 시간, Agent 기동 시간(이미지 pull 포함), 캐시 적중·용량 지표 | [제안] |
| design.md §8.2 "동시 빌드·가용성" | 산정 방법(§6.5 식)과 측정 항목을 연결 | [미결정] |
| design.md §8.2 (행 추가) | 다중 빌드 노드의 의존성 캐시 방식, 프록시 프로젝트 공개 여부와 폐쇄망 되돌아감 정책 | [미결정] |
| profiles/local-k3d.md | 클러스터 밖 pull-through 캐시를 프로필 차이로 기록, 메모리 예산 행 추가, 0기 측정 결과 | [제안] |
| ADR 0011 | 노드 미러 예외: 노드는 여전히 자격 증명이 없고, 공개 프록시 프로젝트만 노드 경로로 받는다. 공개를 허용하지 않는 환경의 프록시 전용 robot 예외 조건 | [제안] (ADR 개정 또는 새 ADR) |
| 새 ADR (0015 후보) "빌드 캐시 계층과 신뢰 수준별 쓰기 권한" | 테넌트 단위 캐시, 보호 브랜치 쓰기·PR 읽기 전용, 레이어 캐시 전용 프로젝트, BuildKit 사이드카 유지. 되돌리기 어려운 이유: 캐시 프로젝트·robot 체계와 표준 템플릿 계약이 모든 테넌트에 퍼진다 | [제안] |
| ADR 0008 | 결과 절에 "캐시도 테넌트 경계를 따른다" 한 줄 (본문 변경 없이 참조 추가) | [제안] |

## 9. 미결정 사항

| 항목 | 선택지 | 선택 기준 | 시한 |
|---|---|---|---|
| 다중 빌드 노드의 의존성 캐시 | 캐시 아카이브(E) / 노드 고정 RWO PVC / 의존성 프록시만(F) | 빌드 노드 수, 오브젝트 저장소 유무, 캐시 복원 시간 대 내려받기 시간 실측 | 대상 환경 결정 시 |
| Gradle wrapper 배포판의 PR 빌드 처리 | 읽기 전용 경로 사용 가능 여부 시험 / 표준 이미지에 배포판 포함 / 의존성 프록시 raw 저장소 | 읽기 전용 시험 결과 | 1기 |
| BuildKit 미러에 경로 사용 가능 여부 | `buildkitd.toml` 미러 / Dockerfile `ARG BASE_REGISTRY` 규칙 | v0.35.0 실측 | 2기 |
| Harbor 2.16 의 레지스트리 캐시 저장·가져오기 동작 | `image-manifest=true` 기본 동작 확인 | 실측 | 2기 |
| 프록시 프로젝트 공개 여부 | 공개 + `ops` 접근 제한 / 비공개 + 노드 프록시 전용 robot (ADR 0011 예외) | 대상 환경 보안 정책 | 대상 환경 결정 시 |
| 미러 실패 시 기본 엔드포인트 되돌아감 | 유지 / 차단(폐쇄망) | 원본 접근 가능 여부, Harbor 가용성 목표 | 대상 환경 결정 시 |
| 전역 동시 빌드 한도 방식 | 정적 분할 / 전역 범주 플러그인 / 자동 확장 상한 | 테넌트 수, 활용률 목표, 플러그인 추가 부담 | 3기 |
| 보호 브랜치 우선 처리 | FIFO 유지 / 우선순위 플러그인 | 대기 시간 p95 실측 | 3기 |
| 공유 buildkitd | 사이드카 유지 / 테넌트·보호 브랜치 단위 데몬 | 샌드박스 복구 실험, BuildKit 이 빌드 시간의 주 원인인지 | §3.7 후속 실험 후 |
| 원격 Gradle 빌드 캐시 | 도입 안 함 / 테넌트별 캐시 노드 | 대형 다중 모듈 프로젝트 등장, 라이선스·운영 부담 확인 | 3기 |
| CI 엔진 계정의 PVC 삭제 권한 | 유지 / 제거 | 동적 작업 공간 PVC 필요 여부 | 1기 |
| Controller 하나의 동시 빌드 상한 | 측정 | 대상 환경 부하 시험 | 6단계 |

## 출처

- [Harbor 문서: Configure Proxy Cache](https://goharbor.io/docs/main/administration/configure-proxy-cache/) (프록시 프로젝트 기본 보존 7일, 매니페스트 확인 HEAD 요청과 Docker Hub 상한)
- [OVHcloud Managed Private Registry: configure proxy cache](https://docs.ovhcloud.com/en/guides/public-cloud/containers-orchestration/managed-private-registry/configure-proxy-cache.md) (Harbor 기반, 비인증 IPv4 주소당 시간당 10회 상한 언급)
- [Docker 문서: Cache storage backends](https://docs.docker.com/build/cache/backends) , [Registry cache](https://docs.docker.com/build/cache/backends/registry/) (`image-manifest`, `oci-mediatypes`, v0.21 기본값 변경)
- [K3s 문서: Private Registry Configuration](https://docs.k3s.io/installation/private-registry) (mirrors, rewrite, 기본 엔드포인트)
- [K3s 블로그: K3s system images ghcr (2026-10-01)](https://docs.k3s.io/ja/blog/2026/10/01/K3s-system-images-ghcr) (시스템 이미지 ghcr.io 이전, docker.io 재작성과 기본 엔드포인트)
- [SUSE K3s 문서: private registry](https://documentation.suse.com/cloudnative/k3s/latest/en/installation/private-registry.html) (기본 엔드포인트 되돌아감 범위)
