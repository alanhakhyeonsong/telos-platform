# 0022. 프로비저너는 전용 머신 신원으로 로컬에서 먼저 돌고, GitHub 는 저장소별로 설치한 App 으로 연결한다

- 상태: 채택 (2026-11-23, 5-4 로컬 실측 P0~P7)
- 날짜: 2026-11-23
- 관계: ADR 0007(도구 설정 소유)의 "팀 단위는 프로비저너" 를 구현한다. ADR 0020(Ansible AppRole)과 같은 신원 모양을 쓴다. ADR 0012 의 GitHub App 방향을 따른다. ADR 0016 의 CI 봇 App 토큰 게시는 이 결정 범위 밖이다

## 배경

- 2~4단계에는 프로비저너가 없어서 팀·앱 단위 설정을 Ansible 임시 역할(`tenant_*`)이 한다. 이 역할들은 시스템 관리자 자격 증명(`harbor-admin`, 로컬 kubeconfig)과 운영자 개인 `gh` 토큰으로 팀 오브젝트를 만든다. ADR 0017 의 "프로비저너는 도구별 머신 계정, `configure`(팀 단위 오브젝트만)" 과 맞지 않는다.
- 포털 저장소(`telos-portal`)가 아직 없다. 프로비저너는 포털 백엔드 모듈로 시작하지만(§3.14), Management 배포 경로(이미지 빌드, 차트, OIDC)를 먼저 열면 프로비저너 기능 검증이 늦어진다.
- GitHub 계정이 개인 계정이다. GitHub App 설치 토큰으로는 개인 계정 저장소를 만들 수 없다.
- 로컬 프로필 저장소는 개인 무료 계정의 private 저장소라 `main` 보호를 걸 수 없다(2026-11-23 실측: 보호 조회 404 `Branch not protected`, 원인은 요금제 제약으로 추정).

## 결정

| 항목 | 내용 |
|---|---|
| 실행 위치 | 5-4 는 운영자 Mac 에서 로컬 실행(bootRun). 관리 API 는 `127.0.0.1` 에만 열고 인증을 두지 않는다. Management 배포와 OIDC 는 5-5 |
| 도구 접근 | port-forward 로 클러스터 안 Service 에 붙는다. `ops` Gateway 는 브라우저 전용이라 거치지 않는다 |
| OpenBao 신원 | AppRole `telos-provisioner`. secret_id 는 운영자가 실행 직전에 래핑 발급한다(TTL 15분, 1회). 로그인 토큰은 TTL 1시간, 최대 8시간. 발급 권한은 `telos-operators` 에 준다 (ADR 0020 과 같은 모양) |
| 도구 자격 증명 | 도구마다 프로비저너 전용 계정을 Ansible 기반 설정이 만들고 OpenBao `kv/platform/provisioner/<역할>` 에 둔다. 프로비저너는 관리자(break-glass) 경로를 읽지 못한다 |
| Kubernetes 신원 | 클러스터마다 ServiceAccount `telos-portal/telos-provisioner`, 최소 ClusterRole, 그 SA 의 쓰기를 이름·네임스페이스·키로 좁히는 ValidatingAdmissionPolicy. 시스템 계정이므로 Ansible 기반 설정이 만든다. 로컬 실행은 운영자가 TokenRequest 로 짧은 토큰(8시간)을 발급해 넘긴다(`make provisioner-login`). 5-5 에서 클러스터 안 실행으로 바꾸면 SA 를 그대로 쓴다 |
| 도구 계정 범위 | design.md §3.14.1 "머신 신원" 표. 할 일은 허용하고 시스템 오브젝트는 도구 권한으로 거부한다. 거부할 이름 목록은 Ansible 이 자기가 만드는 이름에서 만든다. 2026-11-23 실측(`make verify-provisioner-identity` P2 PASS 47, P7 대상 클러스터·Jenkins 권한 확장 뒤 PASS 63) |
| GitHub 연결 | 계정 소유 GitHub App `telos-provisioner-<프로필>`. 설치 범위는 "Only select repositories", 저장소마다 설치. 권한 Administration 쓰기(deploy key 등록, 보호 조회), Contents 읽기, Metadata 읽기. 웹훅 없음 |
| GitHub 자격 증명 | App ID 와 개인키를 `kv/platform/provisioner/source-control` 에 둔다. 설치 ID 는 저장하지 않고 저장소마다 `GET /repos/{owner}/{repo}/installation` 으로 찾는다. 404 이면 `SCM_APP_NOT_INSTALLED` 다. 설치 토큰은 작업 단위로 받고 끝나면 폐기한다 |
| 저장소 생성 | 사람이 만들고 App 을 설치한다. 프로비저너는 연결 확인, 보호 확인, deploy key 등록만 한다 |
| Argo CD·Jenkins Git 접근 | deploy key 를 유지한다. 바뀌는 것은 등록 주체(사용자 토큰 → App)뿐이다. Jenkins 는 소스 저장소 키를 ExternalSecret 으로 받지 않고, 프로비저너가 쓰는 앱별 JCasC 조각의 Job DSL 이 Controller 신원(OpenBao 역할 `jenkins-scm`)으로 KV 에서 읽어 그 Job 범위 자격 증명으로 둔다 (P7). CI 봇의 App 설치 토큰 게시(§3.13.10)는 별도 App 으로 나중에 한다 |
| 보호 브랜치 | 연결 시 `main` 보호를 조회한다. 없으면 `BRANCH_NOT_PROTECTED` 로 게시 자격 증명 연결을 멈춘다. 로컬 프로필은 프로필 설정으로 예외를 명시한다 (§3.13.10 E2) |

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| 5-4 부터 Management 에 배포 | 이미지 빌드·차트·OIDC 길을 먼저 열어야 해 기능 검증이 늦다. 5-5 포털 MVP 와 같이 연다 |
| 프로비저너가 관리자 자격 증명을 그대로 사용 | ADR 0017 의 프로비저너 최대 수준(`configure`, 팀 단위만)을 지키지 못한다 |
| Fine-grained PAT 로 deploy key 등록 | 사람 계정에 묶인 장기 토큰이다. ADR 0012·design.md 의 App 방향과 어긋난다 |
| Telos 전용 GitHub 조직 | App 으로 저장소 생성까지 자동화할 수 있지만 원격·Argo CD·Jenkins 설정을 모두 바꿔야 한다 |
| Argo CD·Jenkins 도 App 자격 증명으로 전환 | 파이프라인 게시 단계와 JCasC 변경이 5-4 범위를 넘는다 |
| 설치 ID 를 설정에 저장 | 계정·조직이 늘면 설치가 여러 개가 된다(ADR 0019 의 `scm.org`). 저장소별 조회가 설치 여부 확인을 겸한다 |
| 프로비저너 App 하나로 CI 봇 게시까지 | 프로비저너 App 은 소스 저장소에도 설치되고 Administration 쓰기를 가진다. CI 봇은 테넌트 GitOps 저장소 Contents 쓰기만 필요하다. 권한 성격이 달라 나눈다 |

## 결과

- 얻는 것: 팀 단위 오브젝트를 사람 토큰·관리자 계정 없이 만든다. App 은 설치한 저장소에만 닿는다(실측: 미설치 저장소 404). 실행마다 secret_id 발급자가 감사 기록에 남는다.
- 잃는 것: 실행마다 운영자 로그인과 secret_id·SA 토큰 발급이 붙는다. 새 저장소마다 사람이 App 을 설치해야 한다. Administration 쓰기는 저장소 설정 변경·삭제까지 가능한 강한 권한이라 개인키 관리가 중요하다. 프로비저너가 테넌트 OpenBao 정책을 쓰게 되면(§3.14.1 D3) 정책 내용 자체는 OpenBao 가 제한하지 못하므로, 정책은 고정 템플릿으로만 만들고 감사로 확인한다. Harbor 는 robot 이 만드는 robot 의 권한이 생성자 권한 안이어야 해서 프로비저너가 전체 프로젝트 push/pull 을 가진다(시스템 프로젝트 `telos-charts` 포함, 기존 버전은 불변 규칙이 보호). Keycloak 과 OpenBao 의 거부 목록은 새 시스템 이름을 만들 때 함께 늘어야 한다(fail-open).
- 다시 검토할 조건: 5-5 에서 Management 에 배포할 때(AppRole 을 Kubernetes JWT 인증으로), 테넌트가 여러 조직으로 늘 때(조직별 App 설치), 저장소 생성 자동화가 필요해질 때(조직 전환).
- 5-4 완료 기준 확인 (2026-11-23): 새 테넌트 `team-prove` 를 프로비저너만으로 등록했다(Git 변경은 사람 PR). `make verify-provisioner` PASS 29(등록, 두 번째 실행 변경 0, 빌드·배포, 테넌트 간 거부 대조군), `make verify-tenancy` PASS 28, `make verify-stage4` PASS 27, `make configure` 변경 0. 임시 역할 `tenant_*` 는 삭제했고 `make configure` 는 테넌트 작업 사본을 읽지 않는다. 대상 클러스터 테넌트 오브젝트(스토어, pull 자격 증명, 서명 검증 정책, Gateway 리스너)도 프로비저너가 만들어, 새 테넌트에 `make configure` 가 필요 없다.
- 남은 것: 관리 API 인증(OIDC)과 Management 배포, Git PR 자동 생성은 5-5. 삭제 대조는 하지 않는다(`orphan` 보고만). 로컬 저장소는 `main` 보호 예외다. 넘겨받기 뒤 더 쓰지 않는 오브젝트는 운영자가 지운다(2026-11-23 `telos-jenkins/scm-team-sample-sample-app` 삭제).
