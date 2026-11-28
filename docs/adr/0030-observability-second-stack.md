# 0030. 관측 2차는 앱 신호를 OTLP 로 같은 클러스터 Alloy 에 받고, Tempo 와 Alertmanager 를 Management 에 더한다

- 상태: 채택
- 날짜: 2026-11-26
- 관계: ADR 0029(관측 1차)를 잇는다. design.md §6.5(관측성, OTel 수용 규칙), §3.5(표준 앱 차트 계약), ADR 0008(네임스페이스), ADR 0026(단계 부트스트랩)

## 배경

- 관측 1차(ADR 0029)는 운영자용 인프라 메트릭·로그다. 앱이 보내는 신호를 받을 곳이 없다.
  - Alloy(두 클러스터)에 OTLP 수신이 없다. 표준 앱 차트 `telos-app` 은 `OTEL_*` 환경 변수를 넣지만 `global.otlpEndpoint` 가 비어 있다.
  - alpha-kr1 에는 Prometheus Operator CRD 가 없어 앱이 PodMonitor 를 쓸 수 없다.
- ADR 0029 가 미룬 Tempo 의 재검토 조건("트레이스를 내보내기 시작하면")이 이번에 생긴다. 샘플 앱과 Jenkins 를 계측한다.
- 알림을 받을 메일·메신저 채널이 없다. 사용자 화면은 포털 하나다(design.md §3.11). 2026-11-26 사용자 결정: 알림 수신처는 포털 웹훅만(관측 2차 계획 D2), 앱 계측은 앱 안 OTel SDK(D4).
- 같은 날 사용자 결정으로 이번 범위는 OSS 도구 구축만이다. 포털 `observe` 모듈·웹훅 수신·FE 는 OSS 도구를 모두 구축한 뒤 한 번에 한다. 그래서 이번 백엔드는 포털이 그대로 조회할 수 있게 라벨과 보관 규칙을 맞춰 둔다.

## 결정

| 항목 | 내용 |
|---|---|
| 범위 | 앱 신호 수집(OTLP 메트릭·로그·트레이스), 트레이스 저장 Tempo, Alertmanager 와 알림 규칙, 샘플 앱·Jenkins 계측 |
| 제외 | 포털 `observe` 모듈·웹훅 수신·FE(다음 계획), Argo CD notifications(수신처가 포털 웹훅이라 그때), OTel Operator·Java 에이전트(D4), Grafana 개발자 팀 폴더(D6), Tempo metrics-generator, Mimir·객체 저장소 |
| 앱 신호 경로 | 앱 → 같은 클러스터 Alloy Service(`telos-observability`, OTLP gRPC 4317, HTTP 4318) → Management 백엔드. 클러스터 밖으로 직접 보내지 않는다 |
| Management 백엔드 수신 | 메트릭은 Prometheus 내장 OTLP 수신(`enableOTLPReceiver`), 로그는 Loki `/otlp/v1/logs`, 트레이스는 Tempo OTLP. Alloy 에서 다른 형식으로 바꾸지 않는다 |
| alpha 수집 경로 | 기존 수집 호스트 `ingest.ops.<도메인>` 에 OTLP 경로 셋을 더한다(Prometheus `/api/v1/otlp/v1/metrics`, Loki `/otlp/v1/logs`, Tempo `/v1/traces`). 같은 basicAuth, POST 만 |
| 범위 라벨 | `cluster`(인벤토리 CLUSTER_ID), `namespace`, `pod` 는 수집기가 정한다. 앱이 보낸 같은 이름의 리소스 속성은 덮어쓴다(연결 출발지 Pod 기준 k8s 속성). 다른 팀 네임스페이스를 사칭한 신호가 그 팀 범위에 섞이지 않게 한다 |
| 라벨 이름 | 앱 메트릭의 범위 라벨은 인프라 메트릭과 같은 `cluster`·`namespace`·`pod` 로 승격한다(kube-state-metrics 와 그대로 조인). `job` 은 OTLP 기본 변환대로 `<service.namespace>/<service.name>` 이고 표준 앱 차트가 `service.namespace` 에 테넌트를 넣어 `<테넌트>/<앱>` 이 된다(scrape 보조 경로도 같은 값). Loki 색인 라벨은 1차와 같은 `cluster`·`namespace`·`service_name` 계열로 좁히고 traceId·Pod 는 structured metadata |
| 이름 변환 | Prometheus `otlp.translationStrategy` 는 기본(`UnderscoreEscapingWithSuffixes`)으로 고정한다. 기존 PromQL·대시보드 이름 규칙과 같다 |
| 앱 메트릭 단일 경로 | 앱마다 OTLP push 하나가 기본이다. push 가 어려운 앱만 차트 `metrics.scrape` 를 켜고 Alloy 디스커버리로 scrape 한다(D3). 한 앱이 두 경로를 함께 쓰지 않는다 |
| 수집기 주소 주입 | 테넌트 ApplicationSet 이 `global.otlpEndpoint`(`http://alloy.telos-observability.svc:4318`, 두 클러스터 같은 이름)를 넣는다(nhncloud 만, local 은 비워 둔다). Alloy Service 는 `internalTrafficPolicy: Local` 이라 같은 노드 Alloy 가 받는다 |
| 클러스터 안 OTLP 인증 | 없다. 출발지 Pod 를 찾지 못한 신호(노드·hostNetwork·클러스터 밖)는 수집기가 버리고, 범위 라벨은 출발지 Pod 로 정하므로 Pod 는 자기 네임스페이스로만 보낼 수 있다. 앱 네임스페이스 NetworkPolicy 는 ingress 기본 차단만 있어 egress 를 더하지 않는다(2026-11-26 확인). 클러스터 밖 경로(alpha → Management)만 basicAuth |
| Tempo | `grafana-community/tempo` 차트(Tempo 3.x 단일 바이너리, Kafka 없음), mgmt-kr1 `telos-observability`, 블록 PVC, `tempo.retention: 720h`. `grafana/tempo` 차트는 deprecated |
| Alertmanager | kube-prometheus-stack 내장, 1 Pod, 설정은 GitOps values. 수신처는 포털 웹훅이 생길 때까지 null receiver 다. 운영자는 Grafana Alertmanager 데이터소스로 본다 |
| 알림 규칙 | PrometheusRule 로 GitOps 에 둔다. 앱 골든 시그널(오류율, p95 지연, 재시작), 플랫폼(Argo CD 동기화 실패·지연, 클러스터 연결, 빌드 대기열, 토큰 만료). 알림 라벨에 `cluster`·`namespace` 를 남겨 포털이 팀·앱을 찾게 한다 |
| 단계 | Tempo 는 P6(관측 앱과 같다). 수집 라우트의 백엔드라 P6 gateway 판정 전에 올라와야 한다 |
| 계측 | 샘플 앱은 Spring Boot 4 `spring-boot-starter-opentelemetry`(Micrometer OTLP + Micrometer Tracing OTel 브리지). Boot 가 차트의 `OTEL_*` 환경 변수를 설정으로 매핑한다. 메트릭 시간 단위는 초(`management.otlp.metrics.export.base-time-unit=seconds`, Micrometer 기본은 밀리초). 로그는 stdout JSON(logstash 형식, `traceId`) 한 경로이고 Alloy 가 `trace_id` structured metadata 로 올린다. Jenkins 는 OpenTelemetry 플러그인으로 빌드 트레이스를 mgmt Alloy 로 |

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| 앱이 Management 백엔드로 직접 보내기 | 앱마다 클러스터 밖 주소와 자격 증명이 필요하다. 범위 라벨을 수집기가 정할 수 없다 |
| Alloy 가 OTLP 메트릭을 remote write 로 바꿔 보내기 | 변환 단계가 하나 늘고, alpha 경로가 이미 remote write 를 쓰더라도 라벨 변환 규칙이 두 군데로 나뉜다. Prometheus 3 이 OTLP 를 직접 받는다 |
| alpha 에 Prometheus Operator CRD 를 설치해 PodMonitor 쓰기 | alpha 메모리(4 GiB 1대)에 Operator 를 더 올리지 않는다. OTLP 는 CRD 가 필요 없다 |
| OTel Operator 자동 주입·Java 에이전트 | restricted PSS, 읽기 전용 루트, 이미지 서명 경로와 부딪힌다(D4) |
| Tempo metrics-generator 로 span 메트릭 만들기 | 앱 SDK 가 같은 골든 시그널을 메트릭으로 보낸다. 두 경로가 생긴다 |
| Alertmanager 를 바로 외부 채널로 | 채널이 없다. 사용자 화면은 포털 하나다(D2) |
| Grafana 알림(Unified Alerting)만 쓰기 | 규칙이 Grafana DB 에 남아 GitOps 원본이 둘이 된다. 포털 웹훅 연결도 Alertmanager 쪽이 표준이다 |

## 결과

- 얻는 것: 앱 요청 하나를 지표·로그·트레이스로 이어 본다(같은 traceId). 알림 규칙이 GitOps 에 생긴다. 다음 포털 작업은 이 백엔드에 질의 템플릿과 웹훅 수신처만 더하면 된다.
- 잃는 것: Management 에 Tempo·Alertmanager 메모리·디스크가 든다. alpha-kr1 Alloy 에 OTLP 버퍼가 붙는다(80% 를 넘으면 증설 결정). 수집 호스트의 공인 경로가 셋 늘어난다(basicAuth 로만 보호, ops 출발지 IP 제한은 N7 미완). 포털 웹훅 전까지 알림은 누구에게도 가지 않는다.
- 다시 검토할 조건: 포털 웹훅이 생기면 Alertmanager receiver 와 Argo CD notifications. 대상 클러스터가 셋 이상이거나, 장기 보관이 필요하거나, 프로덕션 레디(design.md §3.17)로 가면 Tempo·Loki 객체 저장소(design.md §6.5 저장 매체). 앱 메트릭 라벨 카디널리티가 문제되면 Alloy 에서 허용 목록.
