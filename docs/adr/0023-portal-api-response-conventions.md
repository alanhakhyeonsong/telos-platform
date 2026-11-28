# 0023. 포털 API 오류는 RFC 9457 problem+json 하나로 답하고, 성공 응답은 봉투 없이 리소스를 그대로 준다

- 상태: 채택
- 날짜: 2026-11-24
- 관계: design.md §3.11.5 의 API 호환 규칙(BE·FE 배포 단위 분리)을 따른다. ADR 0018(포털 스택)의 FE 타입 생성(OpenAPI)과 맞춘다

## 배경

- 5-5 P3 까지 포털 API 의 오류 본문이 세 가지로 섞여 있었다. 도메인 모듈 컨트롤러는 모듈마다 따로 정의한 `{code, message}`, 보안 필터의 401·403(CSRF 포함)은 빈 본문, 없는 경로는 Spring 기본 `/error` 형식이었다.
- 화면(`portal-web`, P6)은 아직 없다. 지금 형식을 바꾸면 계약 파괴 비용이 없고, FE 가 생긴 뒤에 바꾸면 §3.11.5 호환 규칙 때문에 두 형식을 한동안 함께 내보내야 한다.
- 화면은 다른 팀 404 와 권한 없음 403 을 다르게 다룬다(§3.13.5). 상태 코드만으로는 CSRF 실패와 권한 거부(둘 다 403)를 나누지 못한다.
- 오류가 나면 운영자가 사용자 화면의 값으로 서버 로그를 찾을 수 있어야 한다. 아직 OpenTelemetry 가 없다.

## 결정

| 항목 | 내용 |
|---|---|
| 오류 본문 | RFC 9457 `application/problem+json`. 표준 필드 `type`(`about:blank`), `title`, `status`, `detail`, `instance` 에 확장 필드 `code`, `traceId` 를 더한다. 보안 필터, MVC 표준 예외, 도메인 모듈 예외, 컨테이너 오류 디스패치(`/error`) 모두 같은 모양이다. 로그인하지 않은 브라우저의 `/api` 밖 요청만 로그인 리다이렉트(302)다 |
| `code` | UPPER_SNAKE_CASE. 도메인 모듈 오류는 모듈 오류 코드 enum 이름, 보안은 `UNAUTHENTICATED`·`CSRF_INVALID`·`ACCESS_DENIED`, MVC 표준 오류는 HTTP 상태 이름(`NOT_FOUND` 등), 처리하지 못한 예외는 `INTERNAL_ERROR`. 화면은 `code` 로 분기한다 |
| `detail` | 사람이 읽는 한국어 문장. 외부 도구 응답 원문, 비밀값, 내부 경로를 넣지 않는다. 5xx 는 고정 문구이고 원문은 서버 로그에만 남긴다 |
| `traceId` | 요청마다 서버가 만든 소문자 16진수 32자. 응답 헤더 `X-Trace-Id`, 로그 MDC 와 같은 값이다. 들어오는 헤더 값은 쓰지 않는다. OpenTelemetry·Micrometer Tracing 을 도입하면 그쪽이 같은 MDC 키를 쓰므로 자체 필터를 지우고 그 trace-id 를 싣는다(형식이 같다) |
| 처리 위치 | 도메인 모듈마다 예외 처리기 하나(`adapter/common/web/*ExceptionHandler`)가 sealed 도메인 예외를 오류 코드 → HTTP 상태 표로 바꾼다. 컨트롤러 패키지로 범위를 묶지 않는다(다른 모듈 컨트롤러가 부른 포트의 예외도 받는다). 실행 모듈의 공통 처리기는 그보다 뒤 순서로 MVC 표준 예외와 나머지를 맡는다. 컨트롤러에는 예외 처리를 두지 않는다. ArchUnit 이 강제한다 |
| 성공 응답 | 봉투 없이 리소스를 그대로 준다. 생성 201 + `Location`, 비동기 접수 202 + 상태 조회 주소, 본문 없음 204. 필드 camelCase, 시각 ISO-8601 UTC, 열거 값 UPPER_SNAKE_CASE, 목록 필드는 null 대신 빈 배열 |
| 목록 | 커서 방식 `{items, nextCursor}`. `limit` 기본 20, 최대 100, 범위 밖은 400. 커서는 서버만 해석하는 불투명 문자열이고 마지막 쪽이면 `nextCursor` 가 null 이다 |
| 예외 | 프로비저너 관리 API(`/internal/provisioner`, 로컬 실행 전용)의 대조 실패는 422 와 대조 보고서 본문이다. 작업 결과 보고서이기 때문이다. 요청 오류(식별자 형식)는 problem+json 이다 |

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| 자체 `{code, message}` 를 공통 모듈로 모으기 | 단순하지만 표준이 아니다. Spring 이 MVC 표준 예외를 이미 ProblemDetail 로 만들 수 있어 두 형식을 맞추는 코드가 따로 든다. OpenAPI·FE 도구가 RFC 9457 을 안다 |
| 성공 응답도 `{data, error}` 봉투 | 상태 코드와 본문 성공 여부가 두 번 표현된다. 모든 응답 타입이 감싸져 OpenAPI 에서 생성한 FE 타입이 한 단계 깊어진다. 오류 형식 통일로 충분하다 |
| `type` 에 오류 종류별 URI | 문서 주소를 운영해야 한다. 화면은 `code` 로 분기하므로 지금은 이득이 없다 |
| 들어오는 `traceparent`·`X-Request-Id` 를 그대로 사용 | 검증 없이 쓰면 로그 위조가 된다. 분산 추적을 도입할 때 형식 검증과 함께 연다 |
| 쪽 번호(page, size) 목록 | 배포 기록처럼 계속 쌓이는 목록에서 쪽이 밀린다. 전체 개수 계산이 비싸다 |

## 결과

- 얻는 것: 화면은 오류를 한 가지 방식으로 읽고 `code` 로 403 의 원인을 나눈다. 사용자 화면의 `traceId` 로 서버 로그를 바로 찾는다. 오류 코드가 늘면 컴파일러와 ArchUnit 이 처리기 누락을 막는다.
- 잃는 것: 도메인 모듈마다 처리기 하나와 상태 표를 유지해야 한다. `about:blank` 라 `title` 은 HTTP 상태 문구일 뿐 오류 종류를 설명하지 않는다.
- 다시 검토할 조건: 외부 자동화(팀 서비스 계정)가 API 를 직접 쓰기 시작해 오류 종류별 문서 주소가 필요해질 때, OpenTelemetry 를 도입할 때(`traceId` 출처만 바뀐다).

## 갱신 (2026-11-27): `traceId` 출처를 OpenTelemetry 트레이스 ID 로

재검토 조건 "OpenTelemetry 를 도입할 때"에 해당한다(계획 `docs/plans/portal-observe-mgmt-delivery/` B1). 응답 계약(필드 이름, 헤더 이름, 소문자 16진수 32자)은 바뀌지 않는다.

- portal-api 가 OTel 을 켠 실행(Management 배포)에서는 `traceId`·`X-Trace-Id`·로그 MDC `traceId` 가 그 요청의 서버 스팬 트레이스 ID 다. 같은 값으로 Loki 로그(`trace_id`)와 Tempo 트레이스를 찾는다.
- OTel 이 꺼진 실행(local 개발, 시험)은 지금처럼 서버가 만든 값을 쓴다. 필터는 지우지 않고 "현재 스팬의 트레이스 ID, 없으면 새 값" 으로 바꾼다. 서버 관측 필터 뒤, 보안 필터 앞에서 돈다(401·403 에도 같은 값).
- 들어오는 전파 헤더(`traceparent`)는 공개 경로에서 받지 않는다. 받으면 사용자가 트레이스 ID 를 정할 수 있어 "들어오는 값은 쓰지 않는다" 원칙(로그 위조 방지)이 깨진다. 막는 위치는 portal-api 의 첫 필터 `PropagationHeaderFilter`(HIGHEST_PRECEDENCE, 서버 관측 필터보다 앞)다. W3C `traceparent`·`tracestate`·`baggage` 와 B3 헤더를 요청에서 가린다. 클러스터 안 기계 호출(`/hooks`)도 같다. 나가는 호출(도구 API)에는 W3C 전파를 그대로 보낸다(2026-11-27 구현).
  - Boot 전파 설정(`management.tracing.propagation.consume`)은 고르지 않았다. 나가는 쪽 설정과 함께 묶여 있고, 빈 목록이 기본값으로 돌아가는지 버전마다 확인해야 한다. Gateway 헤더 제거는 포털 밖 설정이라 포털 시험으로 지킬 수 없다.
  - 실측: 내보내기가 켜진 조건에서 가림 필터를 빼면 `X-Trace-Id` 가 보낸 `traceparent` 의 트레이스 ID 와 같아졌다(`TraceIdTracingTest` 대조군, lessons-log 2026-11-27).
- 감사 기록 `audit_event.request_id` 는 같은 값을 쓴다.
