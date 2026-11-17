# 0020. Ansible 기반 설정은 OpenBao AppRole 로 하고, secret_id 는 운영자가 실행마다 발급한다

- 상태: 채택
- 날짜: 2026-11-17
- 관계: ADR 0016 의 "AppRole 은 기본값으로 쓰지 않는다" 에 대한 예외를 정한다. ADR 0017 의 "사람의 최대 수준은 `operate`" 를 지키기 위한 결정이다

## 배경

Ansible 기반 설정(ADR 0007)은 OpenBao 인증 마운트·엔진·정책을 바꾸고, 다른 도구의 관리자 자격 증명을 OpenBao 에서 읽는다. 권한 수준으로는 `configure` 이상이다.

- OpenBao 초기화 직후부터 Keycloak(5-3) 전까지는 기한 있는 `telos-bootstrap` 토큰으로 돌린다(Runbook R5).
- 5-3 이후 운영자는 Keycloak OIDC 로 OpenBao 에 들어오지만, ADR 0017 에서 사람의 최대 수준을 `operate` 로 정했다. 운영자 세션으로 Ansible 을 돌리려면 운영자에게 `configure` 를 줘야 해서 규칙이 깨진다.
- 로컬 프로필의 `make configure` 는 Mac 에서 실행한다. 클러스터 워크로드가 아니라 ServiceAccount·JWT 신원이 없다.
- ADR 0016 은 AppRole 을 기본값에서 빼면서 "클러스터 밖 자동화가 OpenBao 를 써야 할 때" 다시 보기로 했다. 지금이 그 경우다.

## 결정

| 항목 | 내용 |
|---|---|
| 신원 | AppRole 역할 `telos-ansible`. 토큰 정책은 기반 설정 범위(인증 마운트, 엔진, 플랫폼 정책, `kv/platform/*` 도구 관리자 자격 증명 읽기) |
| role_id | 비밀이 아니므로 프로필 설정에 둔다 |
| secret_id | 운영자가 Ansible 실행 직전에 발급한다. TTL 15분, 사용 1회. 응답 래핑(wrapping)으로 전달하고 화면·로그·셸 기록에 남기지 않는다 |
| 발급 권한 | `auth/approle/role/telos-ansible/secret-id` 쓰기만 `telos-operators` 정책에 준다. "기반 설정 실행" 이라는 `operate` 동작이다 |
| 토큰 | 로그인 토큰 TTL 은 실행 시간에 맞춘 짧은 값, 실행 종료 시 폐기 |
| 감사 | secret_id 발급(누가), AppRole 로그인, 이후 변경이 OpenBao audit device 에 남는다 |
| 전환 | 5-3 에서 AppRole 로 Ansible 재실행(`changed=0`)을 확인한 뒤 `telos-bootstrap` 토큰을 폐기한다 (Runbook R5) |

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| 운영자 OIDC 정책에 `configure` 부여 | ADR 0017 결정 2(사람 최대 `operate`)에 예외가 생긴다. 운영자 세션 탈취가 곧 OpenBao 설정 변경 권한이 된다 |
| 장기 관리자 토큰 보관 | Runbook R5 의 폐기 원칙에 어긋나고 장기 비밀이 생긴다 |
| Ansible 을 클러스터 안 Job 으로 실행하고 JWT 역할 부여 | 로컬 프로필의 `make configure` 흐름을 바꿔야 한다. 무인 재실행이 필요해지는 대상 환경에서 다시 본다 |
| secret_id 를 오래 유지 (TTL 길게, 재사용) | secret zero 문제가 그대로 남는다 |

## 결과

- 얻는 것: 사람은 `operate`(실행 시작)만 하고 `configure` 는 기계 신원이 한다. 실행마다 발급자가 감사 기록에 남는다. 장기 관리자 토큰이 없다.
- 잃는 것: Ansible 실행마다 운영자 OIDC 로그인과 secret_id 발급 단계가 붙는다. 무인 재실행(스케줄)은 이 방식으로 할 수 없다.
- 다시 검토할 조건: 대상 환경에서 기반 설정을 스케줄로 다시 돌려 드리프트를 맞춰야 할 때(클러스터 안 Job + JWT 역할), OpenBao 앞에 다른 자동화 실행기(CI 등)를 둘 때.
