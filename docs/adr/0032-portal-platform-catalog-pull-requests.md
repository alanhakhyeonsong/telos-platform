# 0032. 포털은 플랫폼 카탈로그(telos-gitops)에 PR 만 연다 (팀 등록)

- 상태: 채택
- 날짜: 2026-11-28

## 배경

- 새 팀(테넌트) 등록은 `telos-gitops/tenants/<id>.yaml` 과 `iam/bindings/<id>.yaml` 을 사람이 PR 로 넣는 데서 시작한다(design.md §3.14.1). 설계서는 "PR 자동 생성은 5-5 포털" 이라고 했지만 5-5 는 테넌트 GitOps 저장소의 앱 연결 PR 만 만들었다.
- 포털 GitHub App `telos-portal-<프로필>`(Contents·Pull requests 쓰기)은 테넌트 GitOps 저장소에만 설치되어 있다. 플랫폼 카탈로그 `telos-gitops` 는 설치 범위 밖이다(5-5 결정).
- `telos-gitops` 는 main push 가 곧 클러스터 반영이다(Argo CD 자동 동기화). 이 저장소에 머신이 쓰게 되면 플랫폼 전체 상태를 바꿀 수 있다.
- 2026-11-28 확인: `telos-gitops` main 보호는 PR 리뷰 1건 필수, CODEOWNERS 리뷰 필수, stale 리뷰 무효, force push 금지다. 관리자 우회는 막지 않는다(`enforce_admins: false`).
- 프로비저너 GitHub App 은 Administration 쓰기를 가져 저장소 설정을 바꿀 수 있다. 여기에 Contents 쓰기를 더하면 한 키로 할 수 있는 일이 너무 커진다(ADR 0022 권한 분리).

## 결정

1. **포털 App 을 `telos-gitops` 에도 설치한다.** 권한은 지금과 같다(Contents·Pull requests 쓰기, Metadata 읽기). 새 App 을 만들지 않는다.
2. **포털은 `telos-gitops` 에 PR 만 연다.** 브랜치는 `portal/` 접두사만 만들고 지운다. 기본 브랜치에 직접 커밋하는 코드 경로를 두지 않는다(어댑터가 브랜치 이름을 검사하고 시험으로 고정한다). main 보호(리뷰 필수, CODEOWNERS)가 이 경계의 두 번째 방어선이다.
3. **병합은 사람이 한다.** 보호 브랜치 승인자(CODEOWNERS)가 리뷰하고 병합한다. 포털은 병합 API 를 부르지 않는다.
4. **바꿀 수 있는 파일은 팀 등록에 필요한 두 경로뿐이다.** `tenants/<id>.yaml` 과 `iam/bindings/<id>.yaml`. 다른 경로를 담은 PR 은 포털이 만들지 않는다(어댑터 허용 목록). 공통 역할(`iam/roles/`), 차트, 클러스터 정의는 사람이 바꾼다.
5. **입력은 스키마로 검사한다.** 테넌트 파일 형식의 원본은 `telos-gitops/schemas/tenant.schema.json` 이다. 저장소 CI 와 `make lint`, 포털 등록이 같은 스키마를 쓴다. 테넌트 ID 는 42자 이하다(빌드 네임스페이스 차트 제한).
6. 첫 team-admin 의 Keycloak 그룹 소속은 이 결정 범위 밖이다. 바인딩 파일에만 넣고, 그룹 소속은 운영자가 Keycloak 에서 추가한다(포털은 안내만). 자동화는 계정 기능(백로그 §6.5)과 함께 따로 정한다.

## 검토한 대안

| 대안 | 내용 | 판정 |
|---|---|---|
| 프로비저너 App 에 Contents 쓰기 추가 | 이미 `telos-gitops` 에 설치되어 있다 | 기각. Administration 쓰기와 합쳐 한 키가 저장소 설정과 내용을 모두 바꾼다(ADR 0022 권한 분리) |
| 카탈로그 전용 새 App | 포털이 두 App 키를 갖는다 | 기각. 권한 내용이 포털 App 과 같고, 키 보관·회전만 늘어난다. 설치 저장소 범위로 이미 나뉜다 |
| 운영자 개인 토큰으로 PR | 포털이 운영자 GitHub 토큰을 받는다 | 기각. 머신 신원 원칙 위반, 토큰 보관 문제 |
| 포털이 main 에 직접 커밋 (롤백처럼) | 사람 병합 없이 즉시 반영 | 기각. 카탈로그 변경은 플랫폼 전체(빌드 네임스페이스, AppProject, 쿼터)에 닿는다. 사람 리뷰를 남긴다 |
| 포털 DB 에 등록 상태 저장 | 상태 머신으로 진행 관리 | 기각. PR·클러스터가 원본이고, 사람이 GitHub 에서 직접 닫거나 고치는 경우를 따라가야 한다. 저장소 연결(§3.11.3)과 같이 그때 판정한다 |

## 결과

- 얻는 것: 운영자가 포털에서 팀 등록을 시작하고 상태를 따라간다. 입력 오류(ID 길이, 예약어, 쿼터 누락)가 병합 전에 걸린다. 감사 이력은 PR 에 남는다.
- 잃는 것: 포털 App 키가 새면 `telos-gitops` 에 PR 을 열 수 있다(병합은 막힌다). `enforce_admins: false` 라 저장소 소유자는 보호를 우회할 수 있고, 이것은 사람 계정의 일이다. App 설치 저장소가 하나 늘어 설치 관리가 는다.
- 실측 (2026-11-28 nhncloud, 테넌트 `team-gopher`): 포털 App 을 `telos-gitops` 에 설치(권한 그대로, App JWT 설치 조회 200, 대조군 `telos-platform` 404) → 포털 화면 등록으로 PR 생성(작성자 포털 App, 브랜치 `portal/register-tenant-team-gopher`, 커밋 1·파일 2, 스키마 CI 통과, 병합 전 main 그대로) → 사람 병합. 거부(접두 충돌, 이미 있는 팀, 예약어, 형식) 동안 열린 PR 은 0 이었다. PR 닫힘과 브랜치 정리 경로는 아직 실측하지 않았다.
- 다시 검토할 조건: GitHub 조직으로 옮길 때(저장소 생성 자동화, 조직 App), main 보호를 끌 일이 생길 때(이 결정의 두 번째 방어선이 사라진다), 포털이 다른 카탈로그 파일(클러스터 등록 등)을 바꾸려 할 때(허용 목록 확장은 이 ADR 갱신).
