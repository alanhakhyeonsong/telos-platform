---
title: 관측 도구로 운영 상태 보기
sidebar_position: 2
description: Telos 전용 Grafana 대시보드로 앱·배포·CI·관측 도구 상태를 보고, Explore 로 지표·로그·트레이스를 오가며 문제를 좁히는 법
---

# 관측 도구로 운영 상태 보기

:::info 기준
2026-11-28 클라우드 검증 환경에서 운영자 계정으로 화면을 확인하고 캡처했습니다 (Telos 전용 대시보드 추가 반영). 신호가 어디서 모이는지, 앱이 신호를 어떻게 보내는지는 [관측과 취약점 스캔](../architecture/observability.md)에 있습니다. 이 페이지는 운영자가 Grafana 화면에서 무엇을 보고 무엇을 판단하는지만 다룹니다.
:::

## 포털 관측 탭과 무엇이 다른가

[포털 관측 탭](../portal/observe.md)은 **앱 팀용**입니다. 자기 팀 앱 하나의 지표·알림·트레이스·로그를 정해진 패널로 보여 주고, 팀 범위 밖은 보이지 않습니다. Grafana 는 **운영자용**입니다. 두 클러스터와 모든 네임스페이스(플랫폼 도구 포함)를 가로질러 보고, 쿼리를 직접 써서 포털 패널에 없는 질문(어느 팀이 자원을 많이 쓰나, 수집이 끊긴 곳이 있나, 느린 요청이 어디서 시간을 쓰나)에 답합니다. 앱 팀의 문의는 포털 화면 기준으로 받고, 원인을 좁힐 때 Grafana 로 넘어오면 됩니다.

## 들어가기

- 주소는 `https://grafana.ops.<도메인>` 입니다. SSO 로 자동 로그인되고, 운영자 그룹은 Admin, 조회 그룹은 Viewer 역할을 받습니다.
- 데이터소스는 네 개입니다: **Prometheus**(지표, 기본), **Loki**(로그), **Tempo**(트레이스), **Alertmanager**(알림).
- 모든 신호에 `cluster`(클러스터 ID)와 `namespace` 라벨이 붙습니다. 앱 네임스페이스는 `app-<팀>-<앱>`, 플랫폼 도구는 `telos-<도구>` 입니다.
- 대시보드와 데이터소스는 배포 정의로 만들어집니다. 화면에서 고친 내용은 다음 재시작 때 사라지므로 화면에서 저장하지 마세요. 대시보드를 바꾸려면 화면에서 고친 뒤 JSON 으로 내보내 배포 정의의 대시보드 파일을 바꿉니다(uid 는 그대로 둡니다).

## 진단 흐름

```mermaid
flowchart LR
    A["알림 목록 또는 Telos 대시보드에서 이상 발견"] --> B["Telos 대시보드: 어느 앱·배포·빌드인가"]
    B --> C["Explore 지표: 언제부터, 어떤 경로·상태 코드인가"]
    C --> D["Explore 트레이스: 느리거나 실패한 요청 찾기"]
    D -->|"Logs for this trace"| E["Explore 로그: 같은 traceId 의 로그"]
    E -->|"트레이스 보기"| D
```

## 대시보드

**Dashboards → Telos** 폴더에 Telos 운영용 대시보드 네 개가 있습니다. 먼저 이 네 개로 어디가 이상한지 고르고, 자원을 더 깊이 볼 때 아래 기본 대시보드로 넘어갑니다. 대시보드 오른쪽 위 **Telos 대시보드** 메뉴로 네 개 사이를 오갑니다.

![Telos 대시보드 폴더](/img/operator/grafana-telos-folder.png)

| 대시보드 | 언제 여나 | 신호 |
|---|---|---|
| Telos / 관측 스택 상태 | 다른 대시보드가 비어 보일 때, 하루 첫 점검 | Prometheus·Loki·Tempo·Alloy·Alertmanager 자체 지표 |
| Telos / 배포 (Argo CD) | 배포가 반영되지 않았다는 문의, 동기화 실패 알림 | Argo CD 앱·동기화·클러스터 연결 지표 |
| Telos / CI (Jenkins) | 빌드가 늦거나 실패한다는 문의 | Jenkins 빌드·executor 지표, 빌드 Pod 수 |
| Telos / 앱 (RED) | 특정 앱이 느리거나 오류를 낸다는 문의 | 앱 요청 지표, Pod 자원, 로그 |

수집이 끊기면 나머지 셋이 함께 비므로, 관측 스택 상태를 먼저 봅니다.

### 관측 스택 상태

![관측 스택 상태 대시보드](/img/operator/grafana-telos-observability.png)

| 패널 | 판단 |
|---|---|
| 수집 실패 대상 | 0 이 정상입니다. 0 보다 크면 아래 **수집 대상** 표에서 정상 수가 전체보다 작은 클러스터·job 을 찾습니다 |
| 발화 중 알림 | 늘 켜져 있는 `Watchdog` 은 뺀 수입니다. 표에서 알림 이름·심각도·클러스터를 보고 [알림 목록](#알림-목록)으로 갑니다 |
| 활성 시계열 | 갑자기 크게 늘면 어떤 앱이 라벨 값을 폭증시키고 있는지 의심합니다 |
| 규칙 평가 실패, 알림 전송 실패 | 0 이 정상입니다. 전송 실패는 알림이 포털에 닿지 않는다는 뜻입니다 |
| OTLP 거부, 거부·폐기 | 앱이 보낸 신호를 받지 않았다는 뜻입니다. 인입 제한이나 형식 오류를 봅니다 |
| 수신량 (OTLP, Prometheus, Loki, Tempo) | 평소 높이에서 0 으로 떨어지면 수집이 끊긴 것입니다 |
| 볼륨 사용률 | 지표·로그·트레이스 저장 볼륨입니다. 70% 에서 주황, 85% 에서 빨강입니다 |

### 배포 (Argo CD)

위 **프로젝트** 로 플랫폼(`platform-mgmt`)이나 팀(`tenant-<팀>`) 앱만 거를 수 있습니다.

![배포 대시보드](/img/operator/grafana-telos-delivery.png)

| 패널 | 판단 |
|---|---|
| 동기화 안 됨, 비정상 | 0 이 정상입니다. **앱 목록** 표에서 주황·빨강 칸을 찾습니다 |
| 앱 목록 | 앱마다 프로젝트, 배포 대상 클러스터와 네임스페이스, 동기화·상태입니다. 열 머리를 누르면 정렬됩니다 |
| 동기화 실패 (24시간), 동기화 실패한 앱 | 어느 앱이 언제 실패했는지 봅니다. 실패 이유는 Argo CD 화면의 그 앱에서 봅니다 |
| 조정 시간 p95 | Argo CD 가 앱을 비교하는 데 걸린 시간입니다. 길어지면 반영이 늦습니다 |
| Git 요청 | ls-remote 실패가 이어지면 배포 정의 저장소 접근(읽기 키, GitHub 연결)을 봅니다 |
| 대상 클러스터, 클러스터 연결 끊김 | 끊긴 클러스터에는 배포가 반영되지 않습니다 |

### CI (Jenkins)

위 **테넌트** 로 Jenkins 폴더(팀)를 고릅니다. 기본은 전체입니다.

![CI 대시보드](/img/operator/grafana-telos-ci.png)

| 패널 | 판단 |
|---|---|
| 대기열, 실행 중 | 빌드 에이전트는 빌드마다 Pod 로 뜹니다. 대기열이 쌓였는데 **빌드 Pod** 가 늘지 않으면 빌드 노드나 Pod 생성을 봅니다 |
| 빌드 (24시간), 실패 (24시간) | 실패가 늘면 아래 표에서 실패한 작업을 찾습니다 |
| 멈춘 것으로 보이는 빌드 | Jenkins 가 오래 끝나지 않는다고 본 빌드입니다. 0 이 정상입니다 |
| 빌드 결과, 빌드 Pod (테넌트별) | 언제 어느 팀 빌드가 몰렸는지 봅니다 |
| 마지막 빌드 시간 | 작업별로 평소보다 길어졌는지 봅니다 |
| 작업별 마지막 빌드 | 성공하지 못한 작업이 위로 옵니다. 시작 시각, 걸린 시간, 실패 테스트 수, 건강 점수(최근 빌드 성공률)가 함께 보입니다 |

### 앱 (RED)

위 **클러스터** 와 **앱 (네임스페이스)** 를 고릅니다. 예: `mgmt-kr1`, `app-platform-portal-api`. 앱 팀이 포털 관측 탭에서 보는 것과 같은 지표를 운영자 시야로 넓혀 봅니다.

![앱 대시보드](/img/operator/grafana-telos-app.png)

| 패널 | 판단 |
|---|---|
| 요청, 요청 (결과별) | 프로브 경로(`/healthz`, `/readyz`)를 뺀 요청입니다. 결과별로 `SUCCESS`, `CLIENT_ERROR`, `SERVER_ERROR` 가 나뉩니다 |
| 5xx 비율 | 1% 에서 주황, 5% 에서 빨강입니다. 선이 없으면 5xx 가 없었던 것입니다 |
| 평균 지연, p95 지연 | p95 는 앱이 히스토그램 버킷을 낼 때만 나오고, 아니면 "버킷 없음"입니다. 그때는 평균을 봅니다 |
| 경로별 요청 | 선택한 기간 동안 어느 경로가 많이 불렸고 느렸는지 봅니다 |
| CPU, 메모리, 재시작 | 실선은 Pod 별 사용량, 점선은 requests·limits 합입니다. 메모리가 limits 에 닿으면 재시작이 함께 늘어납니다 |
| 오류 로그 줄 수, 로그 | `error`·`exception` 이 들어간 줄 수와 로그 본문입니다. 위 **로그 검색** 에 정규식을 넣어 거릅니다. 로그의 traceId 를 누르면 트레이스로 갑니다 |

앱이 요청 지표(`http_server_requests_seconds_*`)를 내지 않으면 RED 패널은 "앱 지표 없음"으로 나오고, 자원·로그 패널만 값이 있습니다.

### 기본 대시보드

폴더 밖 목록에는 차트가 함께 설치한 기본 대시보드가 있습니다. 노드·클러스터 자원을 깊이 볼 때 씁니다.

| 묶음 | 언제 보나 |
|---|---|
| Kubernetes / Compute Resources | 클러스터·네임스페이스·워크로드·Pod 별 CPU·메모리 사용과 요청량 |
| Kubernetes / Networking | 네임스페이스·Pod 별 수신·송신, 패킷 드롭 |
| Kubernetes / Persistent Volumes | 로그·트레이스·지표·DB 볼륨이 차오르는지 |
| Kubernetes / API server, Kubelet | 컨트롤 플레인 오류율·지연, Pod 시작 시간 |
| Node Exporter | 노드 운영체제 수준 CPU·메모리·디스크·네트워크 포화 |
| Loki, Prometheus, Alertmanager, Grafana | 관측 도구 하나를 더 자세히 볼 때 |

**Compute Resources / Multi-Cluster** 는 두 클러스터의 자원 약정을 한 화면에 보여 줍니다.

![Multi-Cluster 대시보드](/img/operator/grafana-multicluster.png)

| 패널 | 판단 |
|---|---|
| CPU·Memory Utilisation | 실제 사용량이 할당 가능량의 몇 % 인가 |
| Requests Commitment | 요청(requests) 합이 할당 가능량의 몇 % 인가. 100% 에 가까우면 새 Pod 가 스케줄되지 않습니다 |
| Limits Commitment | limit 합의 비율. 100% 를 넘으면 과약정이라 여러 Pod 가 동시에 limit 까지 쓰면 노드가 모자랍니다 |

클러스터 하나를 고르면 **Compute Resources / Cluster** 에서 같은 수치를 네임스페이스별로 봅니다. 어느 팀·도구가 자원을 많이 쓰는지 여기서 찾습니다. 특정 Deployment 만 보려면 **Compute Resources / Workload**, Pod 하나의 CPU 스로틀링은 **Compute Resources / Pod** 를 엽니다.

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
