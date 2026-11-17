# 0016. 머신의 OpenBao 인증은 JWT auth, 게시 자격 증명은 Jenkins Controller 가 SCM head 로 판정해 넘긴다

- 상태: 채택
- 날짜: 2026-11-17

## 배경

ADR 0005 는 사람(Keycloak)과 머신(OpenBao)의 신원을 나눴지만, 머신이 OpenBao 에 **어떻게** 인증하는지와 빌드 게시 단계가 자격 증명을 **어떤 경로로** 받는지는 정하지 않았다. 5단계(OpenBao, ESO)를 시작하려면 둘 다 정해야 한다.

- OpenBao 는 Management 에 하나 있고, 각 대상 클러스터의 ESO 가 자기 클러스터 경로만 읽어야 한다. 대상 클러스터 → Management 방향만 열어 둔 네트워크 모델(design.md §6.1)을 유지하고 싶다.
- 게시 자격 증명(레지스트리 `ci-push`, 캐시 `cache-rw`, GitHub App 설치 토큰, cosign 서명)은 4단계까지 테넌트 빌드 네임스페이스 Secret 이라, 같은 테넌트의 PR 빌드도 Jenkinsfile 을 바꿔 마운트할 수 있다.
- PR 빌드와 보호 브랜치 빌드는 같은 빌드 네임스페이스와 ServiceAccount 를 쓴다. ServiceAccount 신원만으로는 둘을 구분할 수 없다.

판정이 우회되는지는 2026-11-17 로컬 프로필에서 실측했다(`docs/reviews/publish-credential-gate.md`).

## 결정

**머신 인증**

| 항목 | 결정 |
|---|---|
| 방식 | JWT auth. 클러스터마다 마운트 `auth/jwt-telos-<CLUSTER_ID>`, 공개키는 `jwt_validation_pubkeys` |
| 역할 단위 | `<namespace>/<serviceaccount>` |
| 토큰 | OpenBao 전용 `audience`, projected 토큰 수명 10분 수준 |
| 쓰지 않는 것 | Kubernetes auth(OpenBao → 대상 API 경로가 생김), 클러스터 워크로드의 AppRole(secret_id 라는 장기 비밀이 생김). 클러스터 밖 Ansible 기반 설정은 예외로 실행마다 발급하는 secret_id 를 쓴다(ADR 0020) |
| 부트스트랩 | init 직후 root 로 기한 있는 `telos-bootstrap` 토큰을 만들고 root 를 폐기한다. Keycloak 이후 운영자 OIDC 로 넘기고 `telos-bootstrap` 도 폐기한다 (design.md Runbook R5) |

**게시 자격 증명 경로**

| 규칙 | 내용 | 실측 근거 |
|---|---|---|
| 발급 주체 | Jenkins Controller 가 자기 ServiceAccount 로 OpenBao 에 로그인해 받는다. Agent Pod 용 OpenBao 역할은 만들지 않는다 | |
| 판정 입력 | 전역 trusted 라이브러리가 현재 CPS 실행의 소유 빌드 → job → SCM head 로 판정한다. `env.BRANCH_NAME`, 빌드 파라미터, 사용자 인자를 쓰지 않는다 | `withEnv`·대입·파라미터로 env 는 `main` 으로 위조됐고 head 는 위조되지 않았다 (A1, A2, A9) |
| 발급 조건 | head 가 브랜치(변경 요청 아님)이고 플랫폼이 정한 보호 브랜치 목록에 있을 때. 1차 목록은 `main` 하나, 원본은 프로비저너 설정 | |
| 발급 함수 | 자격 증명을 만드는 **모든 함수가 안에서 직접 판정**한다. 판정 없이 발급하는 공개 클래스·메서드를 라이브러리에 두지 않는다 | 판정 없는 라이브러리 클래스·`vars` 메서드는 사용자 코드에서 직접 호출되어 발급됐다 (A3, A4). 판정을 안에 둔 함수는 거부됐다 (A5) |
| 저장 위치 | 게시 자격 증명을 Jenkins Credentials 스토어(시스템·폴더)에 두지 않는다 | 폴더·시스템 범위 자격 증명은 `feature-x` 빌드에서 읽혔다 (A7a, A7b) |
| 전달 | 0600 임시 파일로 게시 컨테이너에 넘기고 단계 끝에 지운다. 게시 컨테이너는 플랫폼 스크립트만 실행한다 | `withEnv` 값은 로그에 평문으로 찍혔고 그 컨테이너 모든 프로세스 환경에 보였다 (E8B) |
| 로그 마스킹 | OpenBao 클라이언트는 trusted 라이브러리 NonCPS 코드, 값은 `Secret` 객체로만 보관, `getContext(hudson.FilePath)` 원격 쓰기로 0600 파일 전달, `mask-passwords` 에 `Secret` 으로 넘겨 가림. `hashicorp-vault-plugin` 은 쓰지 않는다 (2026-11-17 보완) | Vault 플러그인은 GLOBAL 자격 증명을 샌드박스 Jenkinsfile 이 직접 썼다. `withEnv`·문자열 인자는 빌드 기록에 값이 남았다. F1 형태는 기록에 0 (reviews §4.1) |
| job 형태 | 앱 job 은 multibranch 로 둔다. SCM head 가 없는 job 은 항상 거부된다 | 지금 `team-sample/sample-app` 은 pipelineJob 이라 head 가 없다 |
| Replay·스크립트 콘솔 | `matrix-auth` 로 `Run/Replay`, `Overall/RunScripts` 를 break-glass 계정만 갖게 한다. 운영자 그룹에도 주지 않는다 | Replay 로 바꾼 코드가 `main` 판정을 통과해 발급받았다 (R0, R1) |
| 저장소 보호 | 프로비저너가 저장소 연결 시 `main` 보호(branch protection·룰셋)를 확인하고, 없으면 그 앱에는 발급하지 않는다. 로컬 프로필 예외는 프로필 설정으로 명시한다 | 시험 시점 4개 저장소 모두 `main` 보호 없음 |
| 파라미터 | 판정과 체크아웃 대상에 파라미터를 쓰지 않는다. 라이브러리는 `checkout scm` 만 쓴다. 포털은 job 지정만 한다 | |

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| Kubernetes auth | 토큰 폐기가 즉시 반영되지만 OpenBao → 대상 클러스터 API 경로와 TokenReview 계정이 필요하다. 네트워크 방향 원칙이 깨진다 |
| AppRole | Kubernetes 워크로드에는 ServiceAccount 라는 신원이 이미 있다. secret_id 전달이라는 장기 비밀 문제가 새로 생긴다. 클러스터 밖 자동화가 생기면 다시 본다 |
| Agent Pod 가 직접 OpenBao 에 로그인 | PR 빌드와 보호 브랜치 빌드가 같은 ServiceAccount 라 OpenBao 역할로는 구분이 안 된다 |
| 보호 브랜치 전용 ServiceAccount·네임스페이스 | 사용자 Jenkinsfile 이 Pod 템플릿을 고를 수 있으면 우회되어, 결국 Controller 쪽 판정이 다시 필요하다 |
| Jenkins 가 빌드별 OIDC 토큰을 내고 OpenBao 가 `bound_claims` 로 브랜치 확인 | 판정이 OpenBao 정책에 남는 장점이 있지만 플러그인 claim 구성과 성숙도를 실측하지 않았다. Controller 권한을 줄여야 할 때 다시 본다 |
| `env.BRANCH_NAME` 으로 판정 | 실측에서 세 가지 방법으로 위조됐다 |

## 결과

- 얻는 것: 대상 클러스터 → Management 단방향 네트워크가 유지된다. PR 빌드가 게시 자격 증명에 닿는 경로가 판정 위조·라이브러리 우회·스토어 조회 모두에서 닫힌다. 판정 규칙을 시험(verify-stage5)으로 고정할 수 있다.
- 잃는 것: Controller 신원 하나가 모든 테넌트 게시 경로를 읽는다. trusted 라이브러리 결함, Replay, 스크립트 콘솔 같은 신뢰 영역 안 코드 실행이 전 테넌트에 영향을 준다. 그래서 라이브러리 변경은 PR 리뷰를 거치고, Replay·스크립트 콘솔은 break-glass 로만 쓴다. JWT 토큰은 폐기해도 만료까지 유효하다. 클러스터를 다시 만들면 공개키를 다시 등록해야 한다. 앱 job 을 multibranch 로 바꾸는 작업이 생긴다.
- 다시 검토할 조건: 테넌트 범위가 여러 조직으로 정해질 때(테넌트별 Controller), 토큰 폐기의 즉시 반영이 요구될 때(Kubernetes auth), 클러스터 밖 자동화가 OpenBao 를 써야 할 때(AppRole), Jenkins 빌드 신원 발급을 실측해 Controller 권한을 줄일 수 있을 때, GitHub PR head(5-4)나 cosign 경로(5-2) 실측 결과가 이 규칙과 어긋날 때.
