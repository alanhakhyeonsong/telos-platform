# 0018. 포털은 React·TypeScript, Kotlin·Spring Boot 4.1, 헥사고날 Port & Adapter 로 만들고 Git 벤더 중립을 지킨다

- 상태: 채택
- 날짜: 2026-11-17 (배포 형태 추가 2026-11-23)

## 배경

포털(design.md §3.11)은 Jenkins, Argo CD, Harbor, OpenBao, Keycloak, Git 저장소를 대신 호출하는 BFF 다. 플랫폼은 도구가 아니라 역할에 의존하고(ADR 0009), `source-control`·`gitops-repository` 역할의 구현체 후보로 GitHub 외에 GitLab, Gitea 를 두었다. 포털 구현 기술은 5단계 전에 정하기로 했다. 판단 기준은 도구 API 클라이언트, OIDC 연동, 혼자 유지보수할 수 있는지였다.

Spring Boot 3.5 는 2026-06-30 에 OSS 지원이 끝났다(상용 지원만 2032년까지). 2026-11 기준 OSS 지원 라인은 4.0(2026-12-31 까지), 4.1(2027-07-31 까지)이다.

## 결정

| 영역 | 선택 |
|---|---|
| FE | React + TypeScript |
| BE | Kotlin + Spring Boot 4.1 |
| 구조 | 헥사고날(Port & Adapter). 도메인은 도구·벤더 이름을 모른다 |
| 빌드 | Gradle 멀티 모듈, 버전 카탈로그, 컨벤션 플러그인. 배포(실행) 모듈 구성과 이름은 별도로 정한다 |
| 저장소 | `telos-portal` 하나에 BE 와 FE 를 둔다(모노레포). BE Gradle 은 루트, FE 는 `frontend/`(Vite). API 계약(OpenAPI)에서 FE 타입을 만든다. CI 는 경로별로 나눈다 (2026-11-23 결정) |
| 배포 형태 | BE 와 FE 를 별도 이미지로 배포한다. `portal-api`(Spring Boot jar), `portal-web`(정적 파일, nginx 계열 비루트). 배포 단위도 이미지마다 따로 둔다(values·digest·Application·롤백이 각각). 브라우저는 `portal-api` 의 BFF 세션(HttpOnly 쿠키)으로 API 에 닿고 토큰을 갖지 않는다 (2026-11-23 결정, 이전에는 5-5 로 미뤄 둔 항목, design.md §3.11.5) |
| 레이어·이름 규칙 | `adapter → application → domain`, domain 은 프레임워크 import 금지, `*InPort`·`*OutPort`·`*UseCase`, 어댑터 패키지 `<기술>In`·`<기술>Out`. ArchUnit 으로 빌드 단계 강제 |
| 도구 클라이언트 | 공통 모듈로 두고 레이어 규칙에서 뺀다. 도메인 모듈 OutPort 어댑터가 쓴다 |
| Git 작업 | `GitRepositoryOutPort` = JGit (clone, commit, push, revert) |
| SCM 벤더 API | `ScmVendorOutPort` = GitHub, GitLab, Gitea 어댑터 (PR·MR, 웹훅 서명 검증, 읽기 자격 증명 발급, 저장소 생성·연결 확인) |
| 도구 API | 역할마다 OutPort: `CiEngineOutPort`, `GitOpsCdOutPort`, `ContainerRegistryOutPort`, `SecretsOutPort`, `IdentityOutPort`. 도구 계정 선택도 Port 뒤에 둔다 |

- JGit 은 Git 프로토콜 작업만 벤더 중립으로 해 준다. PR·MR, 웹훅, 자격 증명 발급, 저장소 관리는 벤더 REST API 라 `ScmVendorOutPort` 어댑터가 따로 필요하다.
- 레이어·이름 규칙을 문서가 아니라 ArchUnit 시험으로 강제한다. 규칙 위반은 리뷰가 아니라 빌드가 잡는다.
- Port 이름은 §3.16 역할 이름을 따른다. 도구 추가·교체 절차(§3.16.3)의 "포털 어댑터" 항목이 이 Port 의 새 구현이다.
- 1차 어댑터는 GitHub 다. GitLab·Gitea 어댑터는 필요할 때 추가하되, Port 계약과 계약 시험(어댑터 공통 시험)은 처음부터 둔다.

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| Spring Boot 3.5 | OSS 보안 패치가 끝났다 |
| 벤더 SDK 를 도메인에서 직접 사용 | GitHub 전용 개념(App 설치, check run)이 도메인에 섞여 GitLab·Gitea 전환 비용이 커진다 |
| 벤더 CLI(`gh`, `glab`) 호출 | 프로세스 실행·출력 파싱에 기대고, 시험과 오류 처리가 어렵다 |
| Git 작업도 벤더 REST API(contents API)로 | 벤더마다 구현이 달라지고, revert·여러 파일 커밋을 API 로 흉내 내야 한다 |
| BE·FE 를 이미지 하나로 (Spring Boot 가 정적 파일까지 서빙) | 배포 단위가 하나라 단순하지만, FE 만 바뀌어도 JVM 이미지를 다시 만들고 재기동한다. 경로별로 나눈 CI 와 맞지 않고, 정적 파일 서빙에 JRE 취약점 표면을 함께 진다 |
| 레이어 규칙을 문서·리뷰로만 유지 | 어댑터 DTO 가 application 으로 새거나 domain 에 프레임워크가 섞여도 빌드가 통과한다 |
| 다른 BE 스택(Go, Node) | 도구 API 클라이언트·OIDC 지원은 비슷하나, Kotlin·Spring 을 혼자 유지보수할 수 있는 정도가 가장 높다 |

## 결과

- 얻는 것: Git 벤더나 도구를 바꿔도 도메인과 FE 는 그대로다. 어댑터 계약 시험으로 새 벤더를 같은 기준에서 검증한다. 포털 도구 계정을 공유 계정에서 테넌트별 계정으로 바꿀 여지가 Port 뒤에 남는다(ADR 0019).
- 잃는 것: Port 와 어댑터 층만큼 코드가 늘어난다. JGit 으로 push 할 때 벤더별 인증(GitHub App 설치 토큰 `x-access-token`, GitLab token, Gitea token)을 어댑터가 공급해야 한다. Spring Boot 4.1 은 Spring Framework 7·Jakarta EE 11 기준이라 일부 라이브러리 호환을 확인해야 한다. 4.1 OSS 지원도 2027-07-31 에 끝나므로 다음 라인 업그레이드를 계획한다.
- 다시 검토할 조건: 4.1 OSS 지원 종료 전(다음 라인으로 업그레이드), 벤더 API 차이가 Port 계약에 담기지 않을 만큼 커질 때.
