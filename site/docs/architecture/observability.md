---
title: 관측과 취약점 스캔
sidebar_position: 4
description: 지표·로그·트레이스가 모이는 경로, 앱에서 신호를 보내는 방법, 알림, 보관 기간, 레지스트리 취약점 스캔
---

# 관측과 취약점 스캔

:::info 기준
2026-11-26 클라우드 검증 환경 기준입니다. 로컬 프로필에는 관측 스택과 취약점 스캔을 설치하지 않습니다.
:::

## 무엇을 모으나

| 신호 | 도구 | 위치 | 보관 |
|---|---|---|---|
| 지표 | Prometheus (kube-prometheus-stack) | Management | 30일 |
| 로그 | Loki (단일 바이너리, 블록 볼륨) | Management | 30일 |
| 트레이스 | Tempo (단일 바이너리, 블록 볼륨) | Management | 30일 |
| 알림 | Alertmanager (kube-prometheus-stack 내장) | Management | |
| 대시보드 | Grafana | Management | |
| 수집기 | Grafana Alloy | 두 클러스터, 노드마다 | |

- 모든 신호에 **`cluster` 라벨**(클러스터 ID)이 붙습니다. 한 화면에서 두 클러스터를 나눠 볼 수 있습니다.
- 도구 지표(Argo CD, Jenkins, Harbor, Keycloak, cert-manager)도 함께 모읍니다. 배포 대기열, 동기화 상태, 인증서 만료 같은 플랫폼 상태를 이 지표로 봅니다.
- 앱이 보내는 지표·트레이스는 **OpenTelemetry(OTLP)** 로 받습니다. 앱 로그는 표준 출력(JSON)을 모읍니다.

## 신호 경로

```mermaid
flowchart LR
    subgraph Alpha ["대상 클러스터 Alpha"]
        APP["팀 앱 (OTel SDK, JSON 로그)"]
        AA["Alloy (같은 노드)"]
        KS["kubelet, kube-state-metrics, node-exporter"]
        APP -->|"OTLP: 지표, 트레이스"| AA
        APP -->|"표준 출력 로그"| AA
        KS -->|"scrape"| AA
    end
    subgraph Mgmt ["Management 클러스터"]
        OPS["Gateway ops: 수집 호스트"]
        PR["Prometheus"]
        LK["Loki"]
        TP["Tempo"]
        AM["Alertmanager"]
        GF["Grafana"]
        AL["Alloy (같은 노드)"]
        T["도구, 노드, Pod, 포털·Jenkins"]
        T -->|"scrape"| PR
        T -->|"OTLP, 로그"| AL
        AL --> LK
        AL --> PR
        AL --> TP
        OPS --> PR
        OPS --> LK
        OPS --> TP
        PR -->|"규칙"| AM
        GF --> PR
        GF --> LK
        GF --> TP
        GF --> AM
    end
    AA -->|"https, 클러스터별 basic auth"| OPS
    OP["운영자"] -->|"SSO"| GF
```

- **앱 → 같은 노드의 수집기**: 앱은 자기 클러스터의 Alloy 로만 보냅니다. 주소는 플랫폼이 넣어 주므로 앱이 정할 것은 없습니다. 클러스터 밖으로 직접 보내지 않습니다.
- **Management**: 도구·노드 지표는 Prometheus 가 직접 수집합니다. Alloy 는 로그와 앱 OTLP 를 클러스터 안 Service 로 Loki·Prometheus·Tempo 에 보냅니다.
- **대상 클러스터**: Alloy 가 지표·로그·앱 OTLP 를 모아 Management `ops` Gateway 의 **수집 호스트**로 보냅니다.
- **수집 호스트**: 정해 둔 경로만 열고(지표 쓰기, 로그 push, OTLP 지표·로그·트레이스) 나머지는 404 입니다. 브라우저 SSO 예외이고, 클러스터마다 다른 basic auth 로 인증합니다(인증 없으면 401). 자격 증명 원본은 OpenBao 이고 External Secrets Operator 가 각 클러스터에 넣습니다.
- 같은 신호를 두 경로로 모으지 않습니다. 앱 지표는 OTLP 가 기본이고, 로그는 표준 출력 하나입니다.

### 팀 범위는 수집기가 정합니다

앱이 보낸 신호에 붙는 `cluster`·`namespace`·`pod` 는 **수집기가 연결을 보낸 Pod 를 보고 다시 붙입니다.** 앱이 이 값을 직접 넣어도 덮어씁니다. 그래서 한 팀의 앱이 다른 팀 네임스페이스 이름으로 신호를 보내 섞을 수 없습니다. 어느 Pod 에서 왔는지 알 수 없는 신호(클러스터 밖, 노드 자체)는 버립니다.

## 앱에서 신호 보내기

표준 앱 차트가 OpenTelemetry 환경 변수(`OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_SERVICE_NAME`, `OTEL_RESOURCE_ATTRIBUTES` 등)를 넣습니다. 앱 쪽에서 할 일은 아래뿐입니다.

| 할 일 | 방법 |
|---|---|
| 앱 values 에서 켜기 | `observability.otel.enabled: true` (주소는 플랫폼이 넣습니다) |
| 지표·트레이스 SDK 넣기 | Spring Boot 4 는 `spring-boot-starter-opentelemetry` 하나. Boot 가 위 환경 변수를 그대로 읽습니다 |
| 시간 단위를 초로 | Spring Boot: `management.otlp.metrics.export.base-time-unit=seconds` (Micrometer 기본은 밀리초라 지표 이름이 `_milliseconds` 로 바뀝니다) |
| 로그는 표준 출력 JSON | Spring Boot: `logging.structured.format.console=logstash`. 로그 줄에 `traceId` 가 들어가 트레이스와 이어집니다 |
| 샘플링 비율 | `management.tracing.sampling.probability` (샘플 앱은 1.0, 팀 앱은 낮춰 쓰세요) |

```properties
# application.properties 예 (샘플 앱과 같음)
logging.structured.format.console=logstash
management.logging.export.otlp.enabled=false
management.tracing.sampling.probability=1.0
management.otlp.metrics.export.step=30s
management.otlp.metrics.export.base-time-unit=seconds
```

- 지표의 `job` 라벨은 **`<팀>/<앱>`** 입니다(예: `team-sample/sample-app`). 요청 지표는 `http_server_requests_seconds_*` 로 들어옵니다.
- OTel SDK 를 넣을 수 없는 앱은 `observability.metrics.scrape: true` 로 `/metrics` 를 열면 수집기가 가져갑니다(앱마다 한 가지 방법만). 이때도 `job` 은 `<팀>/<앱>` 입니다.
- OTel 에이전트를 이미지·init 컨테이너로 붙이는 방식은 쓰지 않습니다. 보안 기본값(읽기 전용 루트, 서명된 이미지)과 부딪힙니다.

## 요청 하나 따라가기

샘플 앱 요청 하나는 지표·로그·트레이스에 같은 traceId 로 남습니다.

```mermaid
sequenceDiagram
    participant U as 사용자
    participant A as 샘플 앱
    participant AL as Alloy
    participant LK as Loki
    participant TP as Tempo
    participant GF as Grafana

    U->>A: GET /version
    A->>A: 로그 한 줄 (JSON, traceId)
    A->>AL: 트레이스, 지표 (OTLP)
    AL->>LK: 로그 (traceId 를 trace_id 로)
    AL->>TP: 트레이스 (범위 라벨 부여)
    GF->>LK: trace_id 로 로그 찾기
    GF->>TP: "트레이스 보기" 로 같은 traceId 열기
```

- Grafana 의 로그 줄에는 **"트레이스 보기"** 링크가 붙고, 트레이스 화면에서는 같은 traceId 의 로그로 돌아갈 수 있습니다.
- CI 도 트레이스를 남깁니다. Jenkins 빌드 하나가 `BUILD <팀>/<앱>/main` 트레이스가 되고, 단계(Stage)와 명령이 하위 스팬으로 보입니다.

## 알림

| 묶음 | 규칙 |
|---|---|
| 앱 (`app-*` 네임스페이스) | 5xx 비율 5% 초과(요청이 초당 0.1건 이상일 때만), p95 응답 1초 초과, 15분 동안 재시작 2회 초과 |
| 플랫폼 | 배포 앱 상태 Degraded·OutOfSync 지속, 동기화 실패, 대상 클러스터 연결 끊김, 대상 클러스터 지표 끊김, 빌드 대기열 지속·멈춤, 인증서 만료 14일 전·Ready 아님, 대상 클러스터 애드온 수동 변경(드리프트 점검이 20분 넘게 성공하지 못함), 드리프트 점검 자체가 없어짐 |

- 알림에는 `cluster`·`namespace` 라벨이 남아 어느 팀·앱의 일인지 알 수 있습니다.
- **알림은 포털로 갑니다.** Alertmanager 가 모든 알림을 포털로 보내고(메일·메신저 채널을 따로 두지 않습니다), 포털은 받은 알림을 30일 보관합니다. 개발자는 앱 관측 탭에서 자기 팀 앱의 알림을, 운영자는 Grafana 에서 전체 알림을 봅니다. 자세한 화면은 [관측 탭](../portal/observe.md)과 [관측 도구로 운영 상태 보기](../operator/observability.md)를 봅니다.

## 누가 보나

| 대상 | 경로 | 권한 |
|---|---|---|
| 운영자 | Grafana (`grafana.ops.<도메인>`) | ops 앞단 SSO 를 통과한 뒤 Grafana 자체 SSO 로 역할 매핑: 운영자 그룹은 Admin, 조회 그룹은 Viewer |
| 개발자 | 포털 런타임 탭 (Pod 상태, 이벤트, 최근 로그)과 관측 탭 (지표, 로그, 트레이스, 알림, 배포 전후 비교) | 자기 팀 앱만. 로그·트레이스는 developer 이상, 지표·알림은 viewer 도 |

- 포털 관측 탭은 신호에 붙은 `cluster`·`namespace` 라벨로 조회 범위를 자기 팀 앱으로 좁힙니다.
- Grafana 는 운영자용입니다. 개발자용 화면은 포털 하나입니다.

## 취약점 스캔 (Harbor Trivy)

```mermaid
sequenceDiagram
    participant J as CI (main 빌드)
    participant H as Harbor
    participant TV as Trivy 스캐너
    participant P as 포털 이미지 탭

    J->>H: 이미지 push (팀 프로젝트)
    H->>TV: push 때 자동 스캔
    TV-->>H: 심각도별 취약점 수
    P->>H: 이미지 조회
    H-->>P: digest, 서명·SBOM, 취약점 요약
```

- 레지스트리(Harbor)에 내장된 **Trivy** 가 스캔합니다. 팀 레지스트리 프로젝트는 **push 때 자동 스캔**이 켜져 있습니다(프로비저너가 설정).
- 결과는 포털 앱 상세의 **이미지 탭**에 요약(심각, 높음, 개수)으로 보입니다.
- **Alpha 는 표시만 합니다.** 취약점이 있어도 배포를 막지 않습니다. Beta·Prod 에서는 Critical 차단과 프로젝트별 예외 목록(만료일 필수)을 두도록 설계했고, 수치는 아직 정하지 않았습니다.
- 서명과 attestation(`.sig`, `.att`)도 같은 저장소의 artifact 라 스캔 대상이 되고 "스캔 실패"로 보일 수 있습니다. 이미지 자체의 스캔 결과와는 무관합니다.
- 취약점 DB 는 스캐너가 공개 미러에서 받습니다. 샘플 앱 이미지 한 개 스캔에 약 70초가 걸렸습니다.
