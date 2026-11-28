# 0029. 관측 1차 스택은 Management 에 Prometheus·Loki·Grafana 를 두고, 대상 클러스터는 Alloy 가 ops Gateway 로 보낸다

- 상태: 채택
- 날짜: 2026-11-25
- 관계: design.md §6.5(관측성)의 [제안]을 nhncloud 프로필에 구현한다. ADR 0008(네임스페이스), ADR 0009(역할), ADR 0010(Gateway), ADR 0024(nhncloud), ADR 0026(단계 부트스트랩)

## 배경

- 관측 스택은 design.md §6.5 에 구성(LGTM 중 필요한 것), 보관 30일([확정]), OTel 수용 규칙이 [제안]으로만 있고 구현이 없었다. 도구 메트릭도 꺼져 있다(Harbor `metrics.enabled: false`, Keycloak `serviceMonitor.enabled: false`).
- 2026-11-25 사용자 결정: 시험·검증은 nhncloud 프로필에서만 한다(local 은 더 진행하지 않는다). 무개입 재구축 2회차와 전체 검증 전에, 설계가 정해진 관측 1차를 단계 부트스트랩에 넣는다.
- 대상 클러스터(alpha-kr1)에서 Management(mgmt-kr1)로 신호를 보낼 경로가 설계에 없었다. 두 클러스터는 같은 VPC 에 있고, mgmt-kr1 에는 TLS 가 붙은 ops Gateway(NKS CCM LB)가 이미 있다.

## 결정

| 항목 | 내용 |
|---|---|
| 범위 | 메트릭 Prometheus(kube-prometheus-stack), 로그 Loki(단일 바이너리, 블록 PVC), 대시보드 Grafana(운영자용), 수집기 Grafana Alloy(두 클러스터). 도구 ServiceMonitor(Argo CD, Jenkins, Harbor, Keycloak), Harbor Trivy(Alpha 는 표시만) |
| 제외 | Tempo(트레이스 출처가 아직 없다), OTel Operator, Argo CD 알림(채널 미정), 개발자 팀 폴더(`developer-viewer`), 백업. 각각 결정 뒤 따로 |
| 역할 | capability `observability`, provider `lgtm`. nhncloud 만 켠다 |
| 네임스페이스 | `telos-observability` 하나 (두 클러스터) |
| 배치 | Prometheus·Loki·Grafana 는 mgmt-kr1. Alloy 는 두 클러스터 DaemonSet |
| 신호 경로 | mgmt-kr1: 메트릭은 Prometheus 가 직접 scrape, Alloy 는 로그만 클러스터 Service 로 Loki 에 보낸다. alpha-kr1: Alloy 가 메트릭을 scrape 해 Prometheus remote write 수신으로, 로그를 Loki push 로 보낸다. 같은 지표를 두 경로로 모으지 않는다 |
| alpha 수집 경로 | mgmt-kr1 ops Gateway 의 수집 전용 호스트 `ingest.ops.<도메인>`. 경로 두 개만 연다(`/api/v1/write`, `/loki/api/v1/push`). ops 앞단 SSO(브라우저 OIDC)의 예외이고 Envoy Gateway SecurityPolicy basicAuth 로 클러스터마다 머신 인증한다 |
| 수집 자격 증명 | 원본은 OpenBao KV. mgmt-kr1 은 htpasswd Secret(ESO), alpha-kr1 Alloy 는 ESO 로 받는다. Ansible 이 만들고, 새 환경 판정은 "도구에 있음" 기준이다 |
| 클러스터 식별 | 모든 신호에 인벤토리 `CLUSTER_ID` 를 `cluster` 라벨로 붙인다 |
| 보관 | 메트릭 `retention: 30d` + `retentionSize`, 로그 `retention_period: 720h` + compactor 보관 켬. 용량 값은 실측으로 조정 |
| Grafana 접근 | `grafana.ops.<도메인>`, ops 앞단 SSO + Grafana 자체 Keycloak OIDC 역할 매핑(`telos-operators` Admin, `telos-viewers` Viewer) |
| 단계 | Prometheus Operator CRD 는 P1(뒤 단계 도구가 ServiceMonitor 를 만든다), 저장·대시보드·수집기는 새 단계 P8 |
| 차트 | prometheus-operator-crds 33.0.1, kube-prometheus-stack 93.1.1(CRD 끔, 내장 Grafana 끔), grafana/loki 7.6.0, grafana-community/grafana 14.4.1(`grafana/grafana` 차트는 deprecated), grafana/alloy 1.15.0 |

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| VPC 내부 LoadBalancer 로 수집 | 공인 노출이 없지만 LB 가 하나 늘고(비용, Terraform 소유 경계 정리), TLS 를 새로 붙여야 한다 |
| 1차에서 alpha 수집 제외 | 대상 클러스터 관측이 6단계 완료 기준(대기열·동기화·드리프트)의 근거라 뒤로 미루면 검증 구간이 다시 생긴다 |
| 수집을 mTLS 로 인증 | 클러스터 인증서 발급·회전 경로가 따로 필요하다. 지금 TLS 는 Let's Encrypt 서버 인증서뿐이다 |
| Mimir | 클러스터 두세 개 규모에서는 필요 없다 (§6.5) |
| VictoriaMetrics (메트릭 저장, 2026-11-28 보강) | 메모리·디스크 효율은 좋지만 지금 메모리가 최우선 제약은 아니다. alpha-kr1 부담은 저장소를 Management 에 모으고 alpha 에는 Alloy 만 두는 배치로 푼다. ServiceMonitor·PrometheusRule·Alertmanager 를 kube-prometheus-stack 그대로 쓰고, 2차(ADR 0030)의 Prometheus 3 OTLP 직접 수신과 한 계열로 맞춘다. 단일 노드판은 블록 디스크 전용이라, 프로덕션 레디 때 객체 저장소로 옮기는 경로(Mimir·Thanos, design.md §6.5 저장 매체)와 맞지 않는다 |
| VictoriaLogs (로그 저장, 2026-11-28 보강) | 디스크 사용량 상한으로 지우는 기능이 있어 PoC 디스크 관리는 더 쉽다. 하지만 질의 언어가 LogQL 이 아닌 LogsQL 이라 Grafana 와 포털 `observe` 질의 템플릿을 따로 만들어야 하고, 블록 디스크 전용이라 객체 저장소로 옮길 길이 없다. Loki 는 같은 차트에서 저장소 설정만 바꾸면 객체 저장소로 간다 |
| 도구별 네임스페이스(`telos-prometheus` 등) | 설계서 네임스페이스 표가 역할 이름 `telos-observability` 를 예로 든다. 하나면 NetworkPolicy·ExternalSecret 범위가 단순하다 |

## 결과

- 얻는 것: 운영자가 두 클러스터의 메트릭·로그를 한곳에서 본다. 6단계 완료 기준(대기열, 동기화 지연, 메모리 재측정)의 근거가 생긴다. 무개입 재구축에 관측이 포함된다.
- 잃는 것: 수집 호스트가 공인 FIP 로 열린다(basicAuth 로만 보호, ops 출발지 IP 제한은 N7 미완). Management 에 메모리·디스크가 더 든다. alpha-kr1(4 GiB 1대)은 Alloy 를 작게 잡아야 한다.
- 다시 검토할 조건: 대상 클러스터가 셋 이상이거나, 장기 보관이 필요하거나, 프로덕션 레디(Beta·Prod 확보, design.md §3.17)로 가면 Mimir 또는 Thanos 와 객체 저장소로 옮긴다(design.md §6.5 저장 매체). Victoria 계열은 Management 메모리가 가장 큰 제약이 되고 포털 질의 템플릿을 다시 만들 수 있을 때만 다시 본다. ops 출발지 IP 제한(N7)이 생기면 수집 호스트에도 적용. 포털 API·Jenkins·Argo CD 트레이스를 내보내기 시작하면 Tempo.
