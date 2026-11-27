# 0008. 테넌트 단위 격리와 네임스페이스 규칙

- 상태: 채택
- 날짜: 2026-11-16

## 배경

빌드 Agent 네임스페이스를 `ci` 로 두었더니 무엇을 위한 공간인지, 누구의 빌드인지 이름으로 알 수 없었다. 플랫폼 도구 네임스페이스(`argocd`, `jenkins`)도 대상 환경이 다른 팀과 함께 쓰는 클러스터(사내 NKS 등)라면 충돌하거나 구분이 어렵다. 또 플랫폼은 여러 팀이 쓰므로 빌드, 레지스트리, GitOps, 비밀값 등 모든 영역에서 팀 단위 격리가 필요하다.

## 결정

- 네임스페이스 규칙
  - 플랫폼 공용 도구: `telos-<도구 또는 역할>` (`telos-argocd`, `telos-jenkins`, ...)
  - 테넌트별 플랫폼 영역: `telos-<역할>-<tenant>` (`telos-build-<tenant>`)
  - 사용자 앱: `app-<tenant>-<app>`
- 모든 플랫폼·테넌트 네임스페이스에 `telos.io/tenant`, `telos.io/purpose` 라벨을 단다. 정책은 라벨로 고른다.
- 테넌트 = Keycloak 그룹 하나. 테넌트 ID 는 바꾸지 않는 RFC 1123 라벨이고, IAM 리소스 이름·레지스트리 프로젝트·OpenBao 경로·GitOps 경로에 같은 ID 를 쓴다.
- 테넌트 원본은 `telos-gitops/tenants/<tenant>.yaml` 이다. 테넌트 빌드 네임스페이스는 Argo CD ApplicationSet 이 이 파일마다 하나씩 만든다.
- 플랫폼 자신의 검증·운영은 테넌트 `platform` 으로 다룬다.

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| 도구 기본 이름 유지 (`argocd`, `jenkins`, `ci`) | 공유 클러스터에서 충돌·혼동. 빌드 공간이 누구 것인지 알 수 없다 |
| 빌드 네임스페이스 하나를 모든 테넌트가 공유하고 Pod 라벨로 구분 | NetworkPolicy·ResourceQuota·RBAC 를 테넌트 단위로 걸기 어렵다 |
| 테넌트마다 Jenkins Controller | 격리는 강하지만 메모리·운영 부담이 테넌트 수에 비례한다. 신뢰하지 않는 조직이 들어올 때 다시 본다(§8.2) |

## 결과

- 얻는 것: 이름과 라벨만으로 소유 테넌트와 용도를 안다. 테넌트 추가가 `tenants/` 파일 하나로 시작된다.
- 잃는 것: 기존 `argocd`·`jenkins`·`ci` 네임스페이스를 옮기느라 로컬 클러스터를 다시 만들었다. Argo CD 를 기본이 아닌 네임스페이스에 두므로 CLI 사용 시 네임스페이스를 지정해야 한다.
- 다시 검토할 조건: 신뢰 수준이 다른 조직이 같은 플랫폼을 쓰게 될 때(테넌트별 Controller·빌드 노드).

## 갱신 (2026-11-27): 테넌트 ID 접두 규칙

앱 네임스페이스 `app-<tenant>-<app>` 은 한 가지로만 읽혀야 한다. 테넌트 ID 하나가 다른 테넌트 ID 에 `-` 를 붙여 시작하면(예: `team` 과 `team-sample`) 팀 `team` 의 앱 `sample-foo` 와 팀 `team-sample` 의 앱 `foo` 가 같은 네임스페이스 `app-team-sample-foo` 가 된다. 포털의 관측·런타임 조회는 인가를 TRN(팀·앱)으로 하고 데이터 범위를 이 네임스페이스로 거르므로, 그 경우 팀 `team` 사용자가 팀 `team-sample` 의 지표·로그를 볼 수 있다(계획 `portal-observe-mgmt-delivery` P4 리뷰).

- 규칙: 어떤 테넌트 ID 도 다른 테넌트 ID + `-` 로 시작하지 않는다. `telos-gitops/schemas/check-tenants.py`(2026-11-28 `scripts/tests/test-tenant-ids.py` 에서 옮김, ADR 0032)가 `tenants/` 에서 검사하고, `make lint` 와 telos-gitops PR CI 가 같은 스크립트를 부른다. 포털 팀 등록도 이 규칙으로 거부한다.
- 지금 테넌트(`platform`, `team-sample`, `team-prove`)는 규칙을 만족한다.
- 포털은 이 규칙에 기대되, 트레이스 조회는 resource `service.namespace`(= 테넌트)도 함께 걸러 한 겹 더 막는다.
- 다시 검토할 조건: 앱 네임스페이스 이름 규칙을 바꿀 때(예: 구분자를 `--` 로).
