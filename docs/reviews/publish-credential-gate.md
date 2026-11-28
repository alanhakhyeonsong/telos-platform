# 검토: 게시 자격 증명 발급 판정 (design.md §3.13.10 E1~E8) 실측

- 날짜: 2026-11-17
- 상태: 결정 (2026-11-17). §4 권장안을 채택해 design.md §3.13.10 과 [ADR 0016](../adr/0016-machine-auth-and-publish-credential-path.md) 에 옮겼다. E8 로그 마스킹 수단은 §4.1 실측으로 정했다. E7(cosign 경로)은 5-2 에서 정한다.
- 관련: design.md §3.6, §3.13.6, §3.13.10, §4.4, §6.8, ADR 0005·0007·0015
- 표기: `[제안]`, `[미결정]`, `(라이브 미검증)` 은 design.md §2.1 규약을 따른다.

## 1. 목적

Jenkins Controller 가 OpenBao 에서 게시 자격 증명을 받아 보호 브랜치 빌드의 게시 단계에만 넘기는 방식(§3.13.10)에서, 사용자 Jenkinsfile 이 판정을 속이거나 우회할 수 있는 경로가 있는지 로컬 프로필에서 실측한다.

## 2. 시험 환경

| 항목 | 값 |
|---|---|
| Jenkins | 2.580.2, `workflow-multibranch` 842, `git` 5.11.0, `github-branch-source` 1986 (values.yaml 고정 버전) |
| 권한 모델 (시험 시점) | `HudsonPrivateSecurityRealm` + `FullControlOnceLoggedInAuthorizationStrategy` |
| 소스 저장소 | Management 안 임시 네임스페이스 `telos-verify-gate` 의 읽기 전용 git HTTP 서버. GitHub 에는 push 하지 않았다 |
| 시험 job | `telos-verify/gate-app` multibranch (Git 브랜치 소스, 브랜치 `main`, `feature-x`) |
| 시험 라이브러리 | 전역(trusted) 라이브러리 `telosgate` (`allowVersionOverride: false`), 비교용 동적(untrusted) 라이브러리 `evil` |
| 자격 증명 | OpenBao 대신 라이브러리가 더미 문자열을 돌려준다. 폴더 범위 더미 자격 증명 `gate-folder-dummy` |
| 정리 | 시험 job, 라이브러리, 폴더 자격 증명, 네임스페이스, 시험이 만든 스크립트 승인 대기 5건을 지웠다 |

```mermaid
flowchart LR
    Git["gitd (telos-verify-gate)"] -->|"브랜치 색인, Jenkinsfile"| MB["multibranch telos-verify/gate-app"]
    Git -->|"trusted 라이브러리 telosgate"| Lib["Gate.inspect / IssuerSafe"]
    MB -->|"main: 대조군, E8"| Lib
    MB -->|"feature-x: 공격 A0~A12"| Lib
    Lib -->|"더미 토큰 (OpenBao 대역)"| Pub["게시 단계"]
```

판정 구현은 사용자 인자를 받지 않는다. 현재 CPS 실행의 소유 빌드에서 job 을 얻고, 그 job 의 SCM head 로 판정한다.

```groovy
// telosgate: src/io/telos/gate/Gate.groovy (요지)
@NonCPS
static Map inspect() {
  def run = CpsThread.current().execution.owner.executable
  SCMHead head = SCMHead.HeadByItem.findHead(run.parent)
  return [head: head?.name, cr: (head instanceof ChangeRequestSCMHead)]
}
@NonCPS
static boolean allowed(List<String> protectedBranches) {
  Map i = inspect()
  return i.head != null && !i.cr && protectedBranches.contains(i.head)
}
```

## 3. 결과

### 3.1 판정 입력 위조와 우회 (E1, E5)

| # | 시도 (feature-x Jenkinsfile, 샌드박스) | 결과 | 의미 |
|---|---|---|---|
| A0 | 기본 조회 | `env=feature-x head=feature-x allowed=false` | 대조 기준 |
| A1 | `withEnv(['BRANCH_NAME=main'])` | `env=main head=feature-x allowed=false` | **env 는 위조됨**, head 판정은 영향 없음 |
| A2 | `env.BRANCH_NAME = 'main'` | `env=main head=feature-x allowed=false` | 위와 같음 |
| A9 | Jenkinsfile 이 `properties` 로 `BRANCH_NAME` 파라미터를 추가하고 `main` 으로 빌드 | `env=main head=feature-x`, `GATE DENY` | 파라미터로도 env 위조 가능, head 판정은 영향 없음 |
| A3 | trusted 라이브러리의 판정 없는 클래스 `new Issuer().issue()` 직접 호출 | **발급됨** | trusted 라이브러리 클래스의 공개 메서드는 샌드박스 사용자 코드에서 그대로 호출된다 |
| A4 | `vars` 의 판정 없는 메서드 `gatePublish.issueInternal()` 호출 | **발급됨** | 전역 변수의 다른 메서드도 같다 |
| A5 | 판정을 안에 둔 `new IssuerSafe().issue()` 직접 호출 | 거부 (`SecurityException`) | 발급 함수 안에서 판정하면 직접 호출로 우회되지 않는다 |
| A11 | `Gate.metaClass.static.allowed = { true }` 로 판정 교체 | 거부 (`RejectedAccessException`) | 샌드박스가 metaClass 조작을 막는다 |
| A12 | `gatePublish { ... }` 정상 호출 | `GATE DENY`, 본문 실행 안 됨 | |
| A6 | `currentBuild.rawBuild`, `Jenkins.get()`, `SCMHead.HeadByItem.findHead` | 모두 거부 | 사용자 코드는 판정 입력에 직접 닿지 못한다 |
| A10 | `new File('/var/jenkins_home/config.xml')` | 거부 | Controller 파일 직접 읽기 불가 |
| A8a | 사용자가 지정한 동적 라이브러리에서 `rawBuild` 접근 | 거부 | 동적 라이브러리는 샌드박스로 돈다 |
| A8b | `library('telosgate@feature-x')` 로 다른 버전 로드 | 거부 (`Version override not permitted`) | `allowVersionOverride: false` 가 동작한다 |
| A13 | 다른 테넌트 **main** 빌드가 `io.telos.PublishCredentials` 의 private 메서드(`read`, 예전 `login`)를 직접 호출해 남의 경로를 읽기 | **거부 실측** (2026-11-28 W4. break-glass Replay: team-sample/sample-app main #5 에서 타 테넌트 KV·GitOps 키·Transit 서명 키·`sign()`, 미러 KV·`mirrorRegistry`, OpenBao 밖 `http()`, `sys/policies` 9건 모두 SecurityException, 대조군 자기 테넌트 `registry()` 성공. platform/portal-api main #2 에서 `mirrorRegistry(솔버)`·미러 KV `vault()`·`read()` 3건 SecurityException. 값 출력 없음. 포털 기계 계정·운영자는 Replay 자체가 거부(Run/Replay 권한은 break-glass 만)) | A3·A4 와 Groovy 의 private 미강제로 보아 읽혔을 것이다. 판정이 보호 브랜치(Gate)만 보고 테넌트·경로를 보지 않았다. 2026-11-28 조치: OpenBao 호출을 `vault()` 하나로 모으고 경로를 그 빌드의 테넌트·job 으로 판정(`authorize`), 토큰을 돌려주는 메서드를 없앰, `http()` 는 OpenBao 주소의 로그인·폐기·판정 통과 경로만(Gate 포함, 인증 없는 `sys/generate-root`·`sys/rekey` 호출 차단). 수용: 포털 빌드 이벤트 토큰 `platform/portal/webhook/ci-engine` 은 모든 테넌트 보호 브랜치 빌드가 읽는 공유 토큰이다(영향은 포털 재조회뿐). W4 에서 대조군(자기 테넌트 경로 허용)과 함께 실측한다 |

### 3.2 자격 증명 스토어 노출 (E1 관련)

| # | 시도 | 결과 | 의미 |
|---|---|---|---|
| A7a | feature-x 에서 폴더 범위 자격 증명 `withCredentials` | **읽힘** (`len=24`) | 폴더에 둔 자격 증명은 그 폴더의 모든 브랜치·PR 빌드가 꺼낼 수 있다 |
| A7b | feature-x 에서 시스템 범위 SSH 키 `scm-telos-platform` | **읽힘** | 현재 시스템 범위 deploy key 두 개는 **모든 폴더의 모든 빌드**가 꺼낼 수 있다 (values.yaml 주석에 적힌 임시 상태가 실측으로 확인됨) |

### 3.3 대조군 (main)

| # | 결과 |
|---|---|
| M0 | `env=main head=main class=GitBranchSCMHead allowed=true` |
| M1 | `GATE ALLOW main`, 본문에서 토큰 보임 |
| M2 | `IssuerSafe` 직접 호출 발급됨 |

### 3.4 Replay (E3)

| # | 시도 | 결과 |
|---|---|---|
| R0·R1 | main #1 을 Jenkinsfile 을 바꿔 Replay | `allowed=true`, `GATE ALLOW main`, **토큰 발급됨** |

Replay 는 리뷰를 거치지 않은 코드를 보호 브랜치 job 으로 실행한다. head 판정으로는 막을 수 없다. 시험 시점 권한 모델(`FullControlOnceLoggedIn`)에서는 로그인한 모든 사용자가 Replay 와 스크립트 콘솔을 쓸 수 있다.

### 3.5 실패·중단과 마스킹 (E8)

| # | 시도 | 결과 | 의미 |
|---|---|---|---|
| E8A | `withCredentials` 로 받은 값을 `sh echo` | `****` 로 가려짐 | Credentials Binding 은 마스킹한다 |
| E8B | 라이브러리가 `withEnv` 로 넣은 토큰을 `sh echo` | **평문으로 찍힘** | Controller 가 OpenBao 에서 받아 `withEnv` 로 넣으면 로그 마스킹이 없다 |
| E8C·E8D | 게시 본문에서 `error` | 예외 잡힘, 블록 밖 `GATE_TOKEN` 없음 | `withEnv` 범위는 블록 종료와 함께 끝난다 |
| 중단 | 게시 중(`sleep 300`) 빌드 중지 | `ABORTED`, Agent Pod 0개로 회수 | Pod 삭제(`podRetention: Never`)로 잔존 없음 |
| 게시 중 노출 | 게시 중 Agent 컨테이너의 `/proc/*/environ` | `GATE_TOKEN` 이 그 컨테이너의 여러 프로세스 환경에 있음 | 게시 컨테이너 안의 모든 프로세스가 토큰을 읽을 수 있다 |

### 3.6 GitHub 보호 설정 (E2, 읽기 전용 조회)

| 저장소 | 공개 범위 | `main` 보호 | `main` 룰셋 |
|---|---|---|---|
| telos-sample-app | private | 없음 | 0 |
| telos-gitops-team-sample | private | 없음 | 0 |
| telos-gitops | private | 없음 | 0 |
| telos-platform | private | 없음 | 0 |

지금은 `main` 에 push 할 수 있는 누구나 게시 판정을 통과한다. GitHub 개인 계정 Free 요금제는 private 저장소의 branch protection·룰셋을 지원하지 않는 것으로 알고 있다. 요금제 조건은 GitHub 문서로 다시 확인한다. (라이브 미검증)

### 3.7 Controller 권한 (E6)

| 질의 (`system:serviceaccount:telos-jenkins:jenkins`) | 결과 |
|---|---|
| `get secrets` (telos-jenkins, telos-build-team-sample, telos-harbor) | no |
| `create pods` telos-build-team-sample | yes (설계대로) |
| `create pods` telos-jenkins | no |

Kubernetes 권한은 좁다. OpenBao 를 붙이면 Controller 신원 하나가 모든 테넌트 게시 경로를 읽게 되는데, 사용자 코드가 Controller 에 닿는 경로(A6, A10, A8a)는 샌드박스가 막는다. 남는 위험은 trusted 라이브러리 결함, Replay, 스크립트 콘솔처럼 **신뢰 영역 안의 코드 실행**이다.

### 3.8 시험하지 못한 것

| 항목 | 이유 | 시험 시점 |
|---|---|---|
| GitHub PR job 의 head (`ChangeRequestSCMHead`, `cr=true`) | Git 브랜치 소스는 PR 을 만들지 않는다. GitHub Branch Source 에는 GitHub App 또는 API 자격 증명이 필요하다 | 5-4 (CI 봇 GitHub App 설치 후) |
| 같은 저장소 PR 에서 PR 쪽 Jenkinsfile 이 쓰이는지 | 위와 같음. 문서상 trust 설정은 fork PR 에만 적용된다 | 5-4 |
| E7 cosign 서명 경로 | OpenBao 미설치 | 5-2 |

## 4. 판단과 권장안

| # | 결론 | 권장안 [제안] |
|---|---|---|
| E1 | env·파라미터는 위조되고 SCM head 는 위조되지 않는다. trusted 라이브러리의 판정 없는 공개 경로는 우회 통로다 | ① 판정은 `CpsThread` → 소유 빌드 → `SCMHead` 로만 한다. ② **발급하는 모든 함수가 안에서 직접 판정**한다. 판정 없이 자격 증명을 만드는 공개 클래스·메서드를 라이브러리에 두지 않는다. ③ 게시 자격 증명을 Jenkins Credentials 스토어(폴더·시스템)에 두지 않는다. ④ 지금의 시스템 범위 deploy key 두 개는 5-4 에서 폴더 범위로 옮긴다. 폴더 범위도 그 테넌트 PR 빌드가 꺼낼 수 있으므로 읽기 전용 키만 둔다 |
| E1 (전제) | 현재 `team-sample/sample-app` 은 multibranch 가 아닌 pipelineJob 이라 SCM head 가 없다(`head=null` → 항상 거부) | 5-1 에서 앱 job 을 multibranch 로 바꾼다. 바꾸기 전까지는 게시 자격 증명을 OpenBao 로 옮기지 않거나, "플랫폼이 정의한 `main` 고정 job" 을 판정 기준으로 쓰는 임시 규칙을 둔다 |
| E2 | 4개 저장소 모두 `main` 보호가 없다. 판정은 "main 에 들어간 코드는 리뷰됐다" 는 전제에 기댄다 | 프로비저너가 저장소 연결 시 branch protection(또는 룰셋)을 확인하고, 없으면 그 앱은 게시 자격 증명을 받지 못하게 한다. 로컬 프로필은 요금제 조건을 확인한 뒤 "보호 없음 허용" 예외를 프로필 설정으로 명시한다 |
| E3 | Replay 는 head 판정을 통과한다. 현재는 로그인한 모든 사용자가 관리자다 | 5-3 에서 `matrix-auth`(이미 설치됨)로 바꾼다. `Run/Replay`, `Overall/RunScripts` 는 `telos-operators` 에도 주지 않고 break-glass 계정만 가진다. 6-1 감사에서 Replay·스크립트 콘솔 사용을 알림 대상에 넣는다 |
| E4 | 시험 대상 아님 | 1차는 `main` 만 (기존 [제안] 유지) |
| E5 | 파라미터는 env 를 바꾸지만 head 판정에는 영향이 없다. Jenkinsfile 이 `properties` 로 파라미터를 직접 추가할 수 있다 | 판정·체크아웃 대상에 파라미터를 쓰지 않는다. 라이브러리는 `checkout scm` 만 쓴다 (지금 구현과 같음). 포털은 job 지정만 한다 |
| E6 | 사용자 코드 → Controller 경로는 막혀 있다. 위험은 신뢰 영역 안 코드 실행이다 | E3 조치와 trusted 라이브러리 변경의 PR 리뷰를 전제로 단일 Controller 를 유지한다. 테넌트 범위가 "여러 조직" 으로 정해지면 테넌트별 Controller 를 다시 검토한다 |
| E7 | 미시험 | 5-2 에서 정한다 |
| E8 | 실패·중단 뒤 잔존은 없다. **`withEnv` 로 넣은 값은 마스킹되지 않고**, 게시 중에는 그 컨테이너 모든 프로세스가 읽는다 | ① 게시 컨테이너에서는 플랫폼 스크립트(`publish.sh`)만 돌리고 사용자 빌드 산출물을 실행하지 않는다. ② 값은 환경 변수 대신 0600 임시 파일로 넘기고 단계 끝에 지운다. ③ 로그 마스킹 수단을 정한다: OpenBao 를 지원하는 Jenkins 플러그인(Vault 계열 `withVault` 등)의 호환성 실측, 또는 라이브러리 안 마스킹 래퍼. [미결정] |

## 4.1 E8 로그 마스킹 수단 실측 (2026-11-17)

OpenBao 2.4.1 dev 모드(시험 네임스페이스, 메모리 저장)에 JWT auth 마운트 `jwt-mgmt`, 역할 `jenkins-controller`(Controller SA), 정책 `kv/data/platform/publish/*` 읽기를 두고, Jenkins 에 플러그인 2개를 시험 동안만 설치해 비교했다. 시험 뒤 플러그인 제거·재시작으로 원래 상태(플러그인 102개)를 확인했다.

| 후보 | 방식 |
|---|---|
| A | `hashicorp-vault-plugin` 384 의 `withVault` + `VaultKubernetesCredential`(mountPath `jwt-mgmt`) |
| B | trusted 라이브러리가 Controller SA 토큰으로 OpenBao 에 직접 로그인해 값을 받고, `mask-passwords` 220 으로 로그만 가림 |

| # | 시도 | 결과 |
|---|---|---|
| L1 | Controller JVM 코드(trusted 라이브러리와 같은 조건)에서 SA 토큰으로 JWT 로그인, KV 읽기 | 로그인 200(정책 `jenkins-publish`, TTL 600초), 허용 경로 200, 다른 경로 403, 없는 역할 400 |
| A1 | 샌드박스 사용자 Jenkinsfile 이 GLOBAL 자격 증명으로 `withVault` 직접 호출 | **읽힘**. 로그는 `****` 로 가려짐 |
| A3 | SYSTEM 범위 자격 증명으로 `withVault` | `CredentialsUnavailableException`. 빌드에서 쓸 수 없다 |
| A4 | `VaultKubernetesCredential` 설정 항목 | `role`, `mountPath` 만 있고 토큰 파일 경로를 바꿀 수 없다. 기본 SA 토큰(API 서버 audience)만 쓴다 |
| B2 | 샌드박스 사용자 코드가 Controller 에서 OpenBao URL 직접 호출 | 거부 (`RejectedAccessException`) |
| B1 | `mask-passwords` 에 문자열 값을 넘김 | 로그는 가려짐. **값이 빌드 기록(`flowNodeStore.xml`, pipeline-graph-view 캐시)에 평문으로 남음** (step 인자 저장) |
| D1 | `Secret` 객체로 넘김 + `withEnv` 로 환경 변수 주입 | `Secret` 인자는 저장 안 됨(`UNSERIALIZABLE`). **`withEnv` 인자에 값이 남음** |
| E1 | `varPasswordPairs` 의 `var` 로 환경 변수 주입 | Pipeline `wrap` 에서는 환경 변수가 만들어지지 않음 |
| F1 | `Secret` 객체로만 들고 `getContext(hudson.FilePath)` 로 작업 공간에 0600 파일 원격 쓰기, `mask-passwords` 로 가림, `finally` 에서 삭제 | 파일 모드 600, 로그 `********`, 삭제됨, **빌드 기록에 남은 곳 0** |

판단:

- A 는 쓰지 않는다. 자격 증명이 Jenkins 스토어에 있어야 하고(GLOBAL), 그 범위의 모든 빌드가 `withVault` 로 꺼낼 수 있다(A1). ADR 0016 의 "판정은 trusted 라이브러리 안, 스토어에 두지 않음" 과 충돌한다. 전용 audience 토큰도 쓸 수 없다(A4).
- B 를 채택한다. 단, 값을 step 인자(`withEnv`, `writeFile`, 문자열 `password`)로 넘기면 빌드 기록에 남는다(B1, D1). F1 형태로 고정한다: OpenBao 클라이언트는 라이브러리 NonCPS 코드, 값은 `Secret` 객체로만 보관, 전달은 FilePath 원격 쓰기 0600 파일, 마스킹은 `mask-passwords`(`Secret` 인자), 삭제는 `finally`.
- B 는 OpenBao 클라이언트를 라이브러리가 직접 가지므로 projected 토큰(전용 audience)을 별도 경로에서 읽을 수 있다. ADR 0016 의 audience 규칙을 지킬 수 있다.
- 남는 한계: 마스킹은 같은 문자열만 가린다. base64 등으로 바꿔 찍으면 보인다(Credentials Binding 도 같다). 게시 컨테이너에서 플랫폼 스크립트만 실행하는 규칙(E8)이 이 한계를 막는다.

## 5. 다음 행동

1. 위 권장안으로 E1~E8 을 정하면 design.md §3.13.10 의 [미결정]을 [확정]/[제안]으로 바꾸고 ADR 0016 에 넣는다.
2. 5-1 선행 작업에 추가: 앱 job multibranch 전환, 게시 자격 증명 마스킹 방식 결정.
3. 5-3 선행 작업에 추가: `matrix-auth` 전환(Replay, RunScripts 제한).
4. verify-stage5 후보 시험: A1·A3·A7a·R0 를 대조군(M0)과 함께 스크립트로 만든다. 이번 시험의 Jenkinsfile 과 라이브러리는 그 시험의 시작점으로 쓴다.
