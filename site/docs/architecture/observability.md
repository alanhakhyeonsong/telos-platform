---
title: 관측과 취약점 스캔
sidebar_position: 4
description: 두 클러스터의 지표·로그가 모이는 경로, 보관 기간, 레지스트리 취약점 스캔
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
| 대시보드 | Grafana | Management | |
| 수집기 | Grafana Alloy | 두 클러스터, 노드마다 | |
| 트레이스 | 없음 | | |

- 모든 신호에 **`cluster` 라벨**(클러스터 ID)이 붙습니다. 한 화면에서 두 클러스터를 나눠 볼 수 있습니다.
- 도구 지표(Argo CD, Jenkins, Harbor, Keycloak)도 함께 모읍니다. 배포 대기열, 동기화 지연, 메모리 같은 플랫폼 상태를 이 지표로 봅니다.
- 트레이스(Tempo)는 아직 없습니다. 트레이스를 내보내는 출처가 생기면 추가합니다.

## 신호 경로

```mermaid
flowchart LR
    subgraph Mgmt ["Management 클러스터"]
        PR["Prometheus"]
        LK["Loki"]
        GF["Grafana"]
        AM["Alloy (로그만)"]
        T["도구, 노드, Pod"]
        OPS["Gateway ops: 수집 호스트"]
        T -->|"scrape"| PR
        AM -->|"클러스터 안 Service"| LK
        OPS -->|"POST /api/v1/write"| PR
        OPS -->|"POST /loki/api/v1/push"| LK
        GF --> PR
        GF --> LK
    end
    subgraph Alpha ["대상 클러스터 Alpha"]
        AA["Alloy (지표 + 로그)"]
        KS["kube-state-metrics, node-exporter, kubelet"]
        KS --> AA
    end
    AA -->|"https, 클러스터별 basic auth"| OPS
    OP["운영자"] -->|"SSO"| GF
```

- **Management**: Prometheus 가 지표를 직접 수집하고, Alloy 는 로그만 Loki 로 보냅니다. 클러스터 안 Service 로 보내므로 Gateway 를 거치지 않습니다.
- **대상 클러스터**: Alloy 가 지표를 수집해 Prometheus 원격 쓰기로, 로그를 Loki push 로 보냅니다. 같은 지표를 두 경로로 모으지 않습니다.
- **수집 호스트**: Management `ops` Gateway 의 수집 전용 호스트입니다. **경로 두 개만** 열고(지표 쓰기, 로그 push) 나머지는 404 입니다. 브라우저 SSO 예외이고, 클러스터마다 다른 basic auth 로 인증합니다. 자격 증명 원본은 OpenBao 이고 External Secrets Operator 가 각 클러스터에 넣습니다.

## 누가 보나

| 대상 | 경로 | 권한 |
|---|---|---|
| 운영자 | Grafana (`grafana.ops.<도메인>`) | ops 앞단 SSO 를 통과한 뒤 Grafana 자체 SSO 로 역할 매핑: 운영자 그룹은 Admin, 조회 그룹은 Viewer |
| 개발자 | 포털 런타임 탭 (Pod 상태, 이벤트, 최근 로그) | 자기 팀 앱만 |

- 개발자가 지표·로그를 포털에서 보는 **관측 탭은 다음 단계**입니다. 지금은 Grafana 가 운영자용입니다.
- **앱 자체 지표(`/metrics`) 수집은 아직 연결하지 않았습니다.** 표준 앱 차트에 `observability.metrics` 값(PodMonitor)은 있지만, 대상 클러스터에는 Prometheus Operator CRD 가 없어 지금은 켜지 않습니다. 앱 로그(표준 출력)는 수집됩니다.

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
