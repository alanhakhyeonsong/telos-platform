---
title: 관측 도구로 운영 상태 보기
sidebar_position: 2
description: Grafana 대시보드로 클러스터·네임스페이스 자원을 보고, Explore 로 지표·로그·트레이스를 오가며 문제를 좁히는 법
---

# 관측 도구로 운영 상태 보기

:::info 기준
2026-11-27 클라우드 검증 환경에서 운영자 계정으로 화면을 확인하고 캡처했습니다. 신호가 어디서 모이는지, 앱이 신호를 어떻게 보내는지는 [관측과 취약점 스캔](../architecture/observability.md)에 있습니다. 이 페이지는 운영자가 Grafana 화면에서 무엇을 보고 무엇을 판단하는지만 다룹니다.
:::

## 포털 관측 탭과 무엇이 다른가

[포털 관측 탭](../portal/observe.md)은 **앱 팀용**입니다. 자기 팀 앱 하나의 지표·알림·트레이스·로그를 정해진 패널로 보여 주고, 팀 범위 밖은 보이지 않습니다. Grafana 는 **운영자용**입니다. 두 클러스터와 모든 네임스페이스(플랫폼 도구 포함)를 가로질러 보고, 쿼리를 직접 써서 포털 패널에 없는 질문(어느 팀이 자원을 많이 쓰나, 수집이 끊긴 곳이 있나, 느린 요청이 어디서 시간을 쓰나)에 답합니다. 앱 팀의 문의는 포털 화면 기준으로 받고, 원인을 좁힐 때 Grafana 로 넘어오면 됩니다.

## 들어가기

- 주소는 `https://grafana.ops.<도메인>` 입니다. SSO 로 자동 로그인되고, 운영자 그룹은 Admin, 조회 그룹은 Viewer 역할을 받습니다.
- 데이터소스는 네 개입니다: **Prometheus**(지표, 기본), **Loki**(로그), **Tempo**(트레이스), **Alertmanager**(알림).
- 모든 신호에 `cluster`(클러스터 ID)와 `namespace` 라벨이 붙습니다. 앱 네임스페이스는 `app-<팀>-<앱>`, 플랫폼 도구는 `telos-<도구>` 입니다.
- 대시보드와 데이터소스는 배포 정의로 만들어집니다. 화면에서 고친 내용은 다음 재시작 때 사라지므로 화면에서 저장하지 마세요.

## 진단 흐름

```mermaid
flowchart LR
    A["알림 목록 또는 대시보드에서 이상 발견"] --> B["대시보드: 어느 클러스터, 어느 네임스페이스인가"]
    B --> C["Explore 지표: 언제부터, 어떤 경로·상태 코드인가"]
    C --> D["Explore 트레이스: 느리거나 실패한 요청 찾기"]
    D -->|"Logs for this trace"| E["Explore 로그: 같은 traceId 의 로그"]
    E -->|"트레이스 보기"| D
```

## 대시보드

**Dashboards** 에 클러스터 자원, 노드, 수집 도구 상태를 보는 대시보드가 모여 있습니다. 폴더 없이 한 목록이고, 이름 앞부분으로 묶입니다.

![대시보드 목록](/img/operator/grafana-dashboards.png)

| 묶음 | 언제 보나 |
|---|---|
| Kubernetes / Compute Resources | 클러스터·네임스페이스·워크로드·Pod 별 CPU·메모리 사용과 요청량 |
| Kubernetes / Networking | 네임스페이스·Pod 별 수신·송신, 패킷 드롭 |
| Kubernetes / Persistent Volumes | 로그·트레이스·지표·DB 볼륨이 차오르는지 |
| Kubernetes / API server, Kubelet | 컨트롤 플레인 오류율·지연, Pod 시작 시간 |
| Node Exporter | 노드 운영체제 수준 CPU·메모리·디스크·네트워크 포화 |
| Loki, Prometheus, Alertmanager, Grafana | 관측 도구 자체가 정상인지 (수집 실패, 쿼리 지연, 통지 전송) |

앱 요청량·오류·지연, 배포 도구 상태를 한 화면에 모은 대시보드는 아직 없습니다. 이 신호는 아래 Explore 로 봅니다.

### 두 클러스터 한눈에: Compute Resources / Multi-Cluster

![Multi-Cluster 대시보드](/img/operator/grafana-multicluster.png)

| 패널 | 판단 |
|---|---|
| CPU·Memory Utilisation | 실제 사용량이 할당 가능량의 몇 % 인가 |
| Requests Commitment | 요청(requests) 합이 할당 가능량의 몇 % 인가. 100% 에 가까우면 새 Pod 가 스케줄되지 않습니다 |
| Limits Commitment | limit 합의 비율. 100% 를 넘으면 과약정이라 여러 Pod 가 동시에 limit 까지 쓰면 노드가 모자랍니다 |
| CPU Usage, Memory Usage | 클러스터별 추세. 튀는 시점을 찾습니다 |
| CPU Quota 표 | 클러스터별 사용·요청·limit 수치 |

클러스터 하나를 고르면 **Compute Resources / Cluster** 에서 같은 수치를 네임스페이스별로 봅니다. 어느 팀·도구가 자원을 많이 쓰는지 여기서 찾습니다.

### 앱 하나의 자원: Compute Resources / Namespace (Pods)

위에서 **cluster**, **namespace** 를 고릅니다. 예: `app-platform-portal-api`.

![Namespace (Pods) 대시보드](/img/operator/grafana-namespace-pods.png)

- 실선은 Pod 별 사용량, 점선은 네임스페이스의 requests·limits 합입니다. 실선이 점선 requests 에 계속 붙어 있으면 requests 를 늘릴 때입니다.
- "from limits" 가 No data 면 그 자원에 limit 을 건 컨테이너가 없다는 뜻입니다.
- 배포 직후에는 이전 Pod 와 새 Pod 가 함께 선으로 남아, 언제 교체됐는지 보입니다.
- 특정 Deployment 만 보려면 **Compute Resources / Workload**, Pod 하나의 CPU 스로틀링은 **Compute Resources / Pod** 를 엽니다.

## 알림 목록

**Alerting → Active notifications** 에서 오른쪽 위 **Choose Alertmanager** 를 **Alertmanager** 로 바꿉니다. 기본값(Grafana 내장)에는 Telos 알림 규칙이 없어 비어 보입니다.

![알림 목록](/img/operator/grafana-alert-groups.png)

- 알림은 `alertname`, `cluster` 로 묶여 보입니다. 펼치면 `namespace` 등 라벨과 시작 시각이 나옵니다.
- `Watchdog` 은 알림 경로가 살아 있다는 신호로 늘 켜져 있습니다. 이것이 사라지면 알림 경로가 끊긴 것입니다.
- 알림 규칙 목록은 [관측과 취약점 스캔](../architecture/observability.md#알림)에 있습니다.
- 알림 끄기(Silences)와 규칙 변경은 이 화면에서 하지 않습니다.

## Explore 로 지표 보기 (Prometheus)

**Explore** 를 열고 위에서 데이터소스 **Prometheus** 를 고릅니다. 쿼리 편집기를 **Code** 로 두고 씁니다.

```promql
sum by (uri, status) (rate(http_server_requests_seconds_count{namespace="app-platform-portal-api"}[5m]))
```

![Explore 지표](/img/operator/grafana-explore-metrics.png)

- **Options → Legend** 를 `{{uri}} {{status}}` 처럼 두면 범례가 경로·상태 코드로 읽힙니다.
- 앱 요청 지표는 `http_server_requests_seconds_*` 이고 `job` 은 `<팀>/<앱>` 입니다.
- 범례를 `{{namespace}}`, `{{cluster}}` 로 집계하면 여러 앱을 한 그래프에서 비교할 수 있습니다.

자주 쓰는 쿼리:

| 보고 싶은 것 | 쿼리 |
|---|---|
| 앱별 5xx 비율 | `sum by (namespace) (rate(http_server_requests_seconds_count{status=~"5.."}[5m])) / sum by (namespace) (rate(http_server_requests_seconds_count[5m]))` |
| 앱별 p95 지연 | `histogram_quantile(0.95, sum by (namespace, le) (rate(http_server_requests_seconds_bucket[5m])))` |
| 수집이 끊긴 대상 | `count by (job, cluster) (up == 0)` (결과가 없어야 정상) |

## Explore 로 로그 보기 (Loki)

데이터소스 **Loki** 를 고릅니다.

```logql
{namespace="app-platform-portal-api"} | json | trace_id != ""
```

- `{...}` 안은 라벨 선택입니다. 쓸 수 있는 라벨은 `cluster`, `namespace`, `app`, `container`, `service_name`, `stream` 입니다.
- `| json` 을 붙이면 JSON 로그의 `message`, `level`, `logger_name`, `traceId` 가 필드로 풀립니다. `| level="ERROR"` 처럼 이어서 거를 수 있습니다.
- 위 **Logs volume** 막대로 로그가 몰린 시간대를 먼저 보고 범위를 좁힙니다. 로그가 드문 앱은 기간을 늘려야 보입니다.

로그 줄을 누르면 아래에 상세가 열립니다. **Links** 의 **트레이스 보기**가 같은 요청의 트레이스로 가는 버튼입니다.

![로그 상세의 트레이스 보기](/img/operator/grafana-explore-log-detail.png)

## Explore 로 트레이스 보기 (Tempo)

데이터소스 **Tempo**, Query type **TraceQL** 을 고릅니다.

```traceql
{resource.service.name="portal-api" && kind=server}
```

![트레이스 검색](/img/operator/grafana-explore-traces.png)

- `service.name` 은 앱 이름입니다(예: `portal-api`, `sample-app`). CI 빌드 트레이스는 `jenkins` 입니다.
- `kind=server` 를 빼면 스케줄 작업 같은 내부 트레이스도 섞입니다. HTTP 요청만 보려면 넣으세요.
- 느린 요청은 `{resource.service.name="portal-api" && duration > 1s}`, 실패한 요청은 `{resource.service.name="portal-api" && status = error}` 로 찾습니다.
- 표의 Trace ID 를 누르면 오른쪽에 트레이스가 열립니다. 스팬 막대 길이로 어느 구간이 시간을 썼는지 보고, 스팬을 누르면 속성(HTTP 경로, 상태 코드)이 보입니다.

## 신호 사이 이동

| 이동 | 방법 | 확인 결과 |
|---|---|---|
| 로그 → 트레이스 | 로그 상세 **Links → 트레이스 보기** | 됩니다. 오른쪽 분할 창에 같은 traceId 트레이스가 열립니다 |
| 트레이스 → 로그 | 스팬 상세 오른쪽 위 **Logs for this trace** | 됩니다. 같은 클러스터·네임스페이스에서 그 traceId 로그를 찾는 쿼리가 열립니다 |
| 트레이스 → 지표 | | 연결이 설정돼 있지 않습니다. 트레이스 시각을 보고 지표 쿼리를 따로 엽니다 |
| 지표 → 트레이스 | | 연결이 설정돼 있지 않습니다. 지표에서 이상 시각을 찾은 뒤 TraceQL 로 그 시간대를 찾습니다 |

로그에서 트레이스로 간 화면:

![로그에서 연 트레이스](/img/operator/grafana-log-to-trace.png)

트레이스에서 로그로 간 화면:

![트레이스에서 연 로그](/img/operator/grafana-trace-to-logs.png)

- 트레이스 → 로그는 그 요청이 로그를 남긴 경우에만 결과가 나옵니다. 로그를 쓰지 않는 요청은 "No logs found" 가 정상입니다.
- 이동한 쪽은 오른쪽 분할 창으로 열리고, 창마다 시간 범위가 따로 있습니다.

## 할 수 있는 것과 하지 않는 것

| 하세요 | 하지 마세요 |
|---|---|
| Explore 쿼리 실행, 대시보드 변수·기간 바꾸기 | 대시보드 저장·편집 (재시작 때 사라지고 배포 정의와 어긋납니다) |
| 알림 목록 보기 | 알림 규칙·통지 설정 변경, Silence 만들기 |
| 쿼리 결과 링크 공유 | 로그·트레이스 화면을 그대로 외부에 공유 (요청 내용이 들어 있을 수 있습니다) |
