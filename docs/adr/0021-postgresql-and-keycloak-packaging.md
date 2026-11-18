# 0021. PostgreSQL 은 CloudNativePG, Keycloak 은 keycloakx 차트로 올린다

- 상태: 채택
- 날짜: 2026-11-18
- 관계: ADR 0004(Helm 기본), ADR 0007(도구 수명·설정 소유)을 따른다. `reviews/platform-install-order-and-exposure.md` 의 미결 항목 "PostgreSQL 공급", "Keycloak 설치" 를 닫는다

## 배경

5-3 에서 Keycloak 을 올린다. Keycloak 은 PostgreSQL 이 필요하고, 5-5 포털도 PostgreSQL 을 쓴다(design.md §3.1, §3.13.7). 흔히 쓰는 Bitnami 차트·이미지는 2025년 8월 카탈로그 변경 뒤 쓰지 않기로 했다(telos-gitops 규칙). 결정할 것은 두 가지다.

- PostgreSQL 을 무엇으로 공급하나: CloudNativePG 연산자, 공식 이미지 StatefulSet, 관리형 DB
- Keycloak 을 무엇으로 설치하나: 공식 Keycloak Operator, 커뮤니티 차트

Keycloak 의 realm·client·기본 그룹은 이미 Ansible `community.general.keycloak_*` 모듈이 맡기로 했다(design.md §2.3). 설치 방식은 Keycloak 프로세스와 DB 연결만 책임진다.

## 결정

| 항목 | 내용 |
|---|---|
| PostgreSQL | CloudNativePG 연산자(차트 `cloudnative-pg`)를 Management 에 Argo CD 로 설치하고, 공유 Cluster `telos-postgresql` 하나에 서비스별 Database·Role 을 둔다. 로컬 프로필은 인스턴스 1개 |
| 서비스별 계정 | Role 은 CNPG `managed.roles`, Database 는 `Database` 리소스로 선언한다. 비밀번호 원본은 OpenBao KV `kv/platform/<역할>/database` 이고 ESO 가 Cluster 네임스페이스와 소비자 네임스페이스에 같은 값으로 넣는다. OpenBao Database secrets engine(동적 계정)은 이후 단계에서 바꾼다 |
| Keycloak | codecentric `keycloakx` 차트(공식 `quay.io/keycloak/keycloak` 이미지)를 Argo CD 로 설치한다. 이미지 태그는 values 에서 고정한다 |
| Keycloak 관리자 | 차트가 아니라 부트스트랩 관리자 환경 변수(`KC_BOOTSTRAP_ADMIN_*`)로 master realm 관리자를 만든다. 원본은 OpenBao KV `kv/platform/identity/break-glass`. Ansible 기반 설정이 이 계정으로 realm 을 설정한다 |
| 노출 | `public` Gateway 의 `sso.<도메인>`. issuer 는 `https://sso.<도메인>/realms/telos` 하나이고, 클러스터 안 도구도 같은 이름으로 엣지를 거쳐 들어온다 |

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| 공식 postgres 이미지 StatefulSet (자체 작은 차트) | 가장 가볍지만 백업(WAL), 장애 조치, 버전 올림, 계정 선언을 직접 만들어야 한다. 6단계 백업 요구(design.md §6.2)를 다시 구현하게 된다 |
| 관리형 DB | 로컬 프로필에 없다. 대상 환경에서 쓸 수 있으면 Keycloak values 의 DB 주소만 바꾼다 (이 결정과 충돌하지 않는다) |
| 서비스마다 CNPG Cluster | 격리는 강하지만 인스턴스마다 PostgreSQL 프로세스 메모리가 든다. 로컬 메모리 예산(18 GB) 안에서는 공유 Cluster + 서비스별 계정으로 시작한다 |
| 공식 Keycloak Operator | Helm 차트가 없어 매니페스트 묶음으로 배포해야 하고(ADR 0004 와 다르다), 연산자 Pod 가 하나 더 돈다. 연산자의 장점인 realm import 는 생성 시 1회라 설계상 쓰지 않는다 |
| Bitnami Keycloak·PostgreSQL 차트 | 카탈로그 변경으로 갱신 없는 이미지가 된다 |

## 결과

- 얻는 것: PostgreSQL 백업·장애 조치·계정 선언을 연산자가 맡는다. Keycloak 은 다른 플랫폼 도구와 같은 Helm + Argo CD 경로로 관리한다. 포털 DB 도 같은 Cluster 에 계정만 더하면 된다.
- 잃는 것: CNPG 연산자 Pod 메모리(약 100~150Mi)가 든다. keycloakx 는 커뮤니티 차트라 Keycloak 버전을 따라오는 속도가 공식보다 늦을 수 있어, 이미지 태그를 values 에서 직접 고정한다.
- 다시 검토할 조건: 공유 Cluster 의 부하·장애가 서비스 간에 번지면 서비스별 Cluster 로 나눈다. keycloakx 차트가 유지되지 않으면 공식 Operator 로 옮긴다.
