---
title: 구성 요소와 설치
sidebar_position: 2
description: 클러스터마다 어떤 OSS 도구가 어디에, 누구 손으로 설치되나
---

# 구성 요소와 설치

Telos 는 역할(capability)마다 OSS 도구 하나를 구현체로 씁니다. 이 페이지는 **어느 클러스터에 어떤 도구가 어느 네임스페이스로 설치되고, 누가 설치·관리하는지**를 정리합니다.

:::info 기준
버전과 구성은 2026-11-26 클라우드 검증 환경의 배포 정의 기준입니다.
:::

## 설치 경로

설치 주체는 계층마다 하나입니다. 같은 리소스를 두 도구가 고치지 않습니다.

```mermaid
flowchart TB
    TF["Terraform: 클러스터, 노드그룹, 고정 IP"] --> AN
    subgraph AN ["Ansible 부트스트랩 (단계 P0~P7)"]
        direction TB
        P0["P0: 접근 가드, 초기 비밀값, Argo CD 설치"]
        PX["P1~P7: 단계마다 Argo CD Application 적용, Synced·Healthy 대기, 도구 기반 설정"]
        P0 --> PX
    end
    AN -->|"Application 적용"| ARGO["Argo CD (Management)"]
    ARGO -->|"Git 의 차트·values 로 설치, 드리프트 복구"| MG["Management 도구"]
    AN -->|"helm upgrade --install"| AL["대상 클러스터 애드온"]
    PROV["Telos 프로비저너"] -->|"팀·앱 단위 오브젝트"| MG
    PROV -->|"팀 리스너, 검증 정책, 비밀값 스토어"| AL
    ARGO -->|"범위 제한 계정, 앱 네임스페이스만"| APPS["대상 클러스터 사용자 앱"]
```

| 계층 | 담당 | 하는 일 |
|---|---|---|
| 클라우드 자원 | Terraform | 관리형 Kubernetes 클러스터, 노드그룹, Gateway 용 고정 IP |
| 부트스트랩 | Ansible | 접근 가드, 노드 역할 라벨·테인트, 초기 비밀값, 단계별 Application 적용과 대기, 도구 내부 설정(realm, 정책, robot 계정 등) |
| Management 도구 설치·유지 | Argo CD | Git 의 Helm 차트와 values 로 설치하고, 수동 변경을 Git 상태로 되돌립니다 |
| 대상 클러스터 애드온 | Ansible (`helm upgrade --install`) | 대상 클러스터에서 Argo CD 는 앱 네임스페이스 권한만 갖도록 했기 때문에, 클러스터 범위 애드온은 Argo CD 가 설치하지 않습니다 |
| 팀·앱 단위 설정 | Telos 프로비저너 | 팀 그룹, 빌드 공간, 팀 프로젝트, 팀 Gateway 리스너, 팀 이미지 검증 정책, 팀 비밀값 스토어 |
| 사용자 앱 | Argo CD | 팀 GitOps 저장소의 값과 표준 앱 차트로 대상 클러스터에 배포 |

도구 자체(차트)는 Argo CD 가 설치하지만, **도구 안의 설정**(인증 realm, 비밀값 정책, 레지스트리 프로젝트 등)은 Argo CD 에 맡기지 않습니다. 시스템 수준은 Ansible, 팀 단위는 프로비저너가 소유합니다.

## Management 클러스터

노드는 두 그룹입니다. 플랫폼 노드(`workload: platform`)에 도구가, 빌드 노드(`workload: ci-build`, 전용 테인트)에 빌드 작업 공간만 올라갑니다.

| 단계 | 역할 | 도구 (차트 버전) | 네임스페이스 |
|---|---|---|---|
| P0 | GitOps 배포 엔진 | Argo CD (argo-cd 10.18.0) | `telos-argocd` |
| P1 | 관측 CRD (같은 단계 도구가 지표 수집 대상을 만들기 전에) | Prometheus Operator CRD (33.0.1) | `telos-observability` |
| P1 | Gateway API CRD | Envoy Gateway CRD (gateway-crds-helm v1.10.0) | `telos-envoy-gateway` |
| P1 | 인증서 발급 | cert-manager (v1.21.3) | `telos-cert-manager` |
| P1 | 비밀값 배포 | External Secrets Operator (2.14.0) | `telos-external-secrets` |
| P1 | PostgreSQL 연산자 | CloudNativePG (0.29.2) | `telos-cloudnative-pg` |
| P1 | 어드미션 정책, 이미지 서명 검증 | Kyverno (3.9.2) | `telos-kyverno` |
| P1 | Gateway 컨트롤러 | Envoy Gateway (gateway-helm v1.10.0) | `telos-envoy-gateway` |
| P2 | DNS-01 솔버 (클라우드 DNS 용) | 자체 cert-manager webhook. Telos 파이프라인이 빌드·서명하고, 부트스트랩이 레지스트리보다 먼저 받을 수 있게 외부 레지스트리에 같은 digest 를 복사합니다 | `telos-cert-manager-dnsplus` |
| P2 | 진입점 | Telos Gateway 차트 (GatewayClass, Gateway `public`·`ops`, 도구 라우트, SSO 정책) | `telos-gateway` |
| P3 | 비밀값·기계 인증·서명 키 | OpenBao (0.30.6) | `telos-openbao` |
| P4 | 플랫폼 DB | PostgreSQL (CloudNativePG Cluster) | `telos-postgresql` |
| P5 | 사람 인증 (SSO) | Keycloak (keycloakx 7.4.0) | `telos-keycloak` |
| P6 | 이미지 레지스트리, 취약점 스캔 | Harbor (1.19.4), 내장 Trivy 스캐너 | `telos-harbor` |
| P6 | 빌드 공간 | 팀별 빌드 네임스페이스 (Telos 차트) | `telos-build-<팀>` |
| P6 | CI 엔진 | Jenkins (5.13.3), 빌드 트레이스(OpenTelemetry 플러그인) | `telos-jenkins` |
| P6 | 지표, 알림 | kube-prometheus-stack (93.1.1, Prometheus v3.16.0, 내장 Alertmanager) | `telos-observability` |
| P6 | 로그 | Loki 단일 바이너리 (7.6.0, Loki 3.6.11) | `telos-observability` |
| P6 | 대시보드 (운영자용) | Grafana (grafana-community 14.4.1, Grafana 13.3.1) | `telos-observability` |
| P6 | 수집기 (로그, 앱 OTLP) | Grafana Alloy (1.15.0, Alloy v1.21.3), 노드마다 DaemonSet | `telos-observability` |
| P6 | 트레이스 | Tempo 단일 바이너리 (grafana-community 3.2.1, Tempo 3.1.1) | `telos-observability` |
| P7 | 팀 프로젝트, 팀 GitOps 등록 | Argo CD AppProject·ApplicationSet | `telos-argocd` |
| P7 | 사용자 포털 | Telos 포털 (BFF `portal-api`, 웹 `portal-web`) | `app-platform-portal-*` |

- 포털도 **플랫폼 팀(`platform`)의 앱**으로 다른 팀 앱과 같은 파이프라인(빌드, 서명, GitOps 커밋)을 거쳐 Management 에 배포됩니다.
- 단계 순서는 의존 관계 순서입니다. 예를 들어 Keycloak(P5)은 DB(P4)와 비밀값(P3)이 있어야 뜨고, Jenkins·Argo CD 의 SSO 설정은 Keycloak 뒤에 합니다.
- 관측 도구는 도구 단계(P6)에 함께 올립니다. Grafana·수집 경로가 같은 단계에서 Gateway 라우트의 대상이라 먼저 떠 있어야 합니다.
- 도구 메트릭(Argo CD, Jenkins, Harbor, Keycloak, cert-manager)은 각 도구의 ServiceMonitor 로 Prometheus 가 직접 수집합니다.
- 관측과 취약점 스캔의 신호 경로는 [관측과 취약점 스캔](./observability.md)에 있습니다.

## 대상 클러스터 (Alpha)

대상 클러스터에는 **앱 실행에 필요한 최소 애드온**만 둡니다. CI·레지스트리·인증 서버는 없습니다.

| 역할 | 도구 (차트 버전) | 네임스페이스 | 설치 |
|---|---|---|---|
| 인증서 (설치만 유지) | cert-manager (v1.21.3) | `telos-cert-manager` | Ansible |
| Gateway API CRD·컨트롤러 | Envoy Gateway (v1.10.0) | `telos-envoy-gateway` | Ansible |
| 진입점 | Telos Gateway 차트 (GatewayClass, EnvoyProxy) | `telos-gateway` | Ansible |
| 비밀값 배포 | External Secrets Operator (2.14.0) | `telos-external-secrets` | Ansible |
| 서명 검증, 이미지 출처 제한 | Kyverno (3.9.2) | `telos-kyverno` | Ansible |
| 지표·로그·앱 OTLP 수집 | Grafana Alloy (1.15.0), kube-state-metrics (9.0.0), node-exporter (5.0.0) | `telos-observability` | Ansible |
| 애드온 수동 변경 점검 | Telos 드리프트 점검 (CronJob, 15분마다, 읽기 전용) | `telos-drift` | Ansible |
| 팀 Gateway 리스너, 팀 검증 정책, 팀 비밀값 스토어 | Telos 프로비저너 | `telos-gateway`, 클러스터 범위 | 프로비저너 |
| 사용자 앱 | 표준 앱 차트 `telos-app` | `app-<팀>-<앱>` | Argo CD (Management 에서) |

- 대상 클러스터 애드온은 Argo CD 가 관리하지 않으므로 Argo CD 화면에서 드리프트가 보이지 않습니다. 대신 드리프트 점검이 15분마다 누가 어떤 필드를 바꿨는지 보고, 허용되지 않은 변경이 남아 있으면 알림을 보냅니다. 대응은 [수동 변경(드리프트) 대응](../operator/drift.md). 버전을 바꾸면 Ansible 을 다시 실행합니다.
- 대상 클러스터의 수집기는 Management 의 `ops` Gateway 수집 경로로 지표·로그·트레이스를 보냅니다. 자세한 경로는 [네트워크와 외부 노출](./networking.md).

## 네임스페이스 규칙

| 형식 | 용도 | 예 |
|---|---|---|
| `telos-<도구>` | 플랫폼 도구 | `telos-jenkins`, `telos-openbao` |
| `telos-<역할>-<팀>` | 팀별 플랫폼 영역 | `telos-build-team-sample` |
| `app-<팀>-<앱>` | 사용자 앱 | `app-team-sample-hello` |

## 로컬 프로필과의 차이

같은 배포 정의를 로컬 프로필(k3d, 한 대의 Mac)에서도 씁니다. 다른 점은 환경 값뿐입니다.

| 항목 | 로컬 프로필 | 클라우드 검증 환경 |
|---|---|---|
| 클러스터 생성 | k3d 스크립트 | Terraform |
| 인증서 | 로컬 CA | Let's Encrypt (DNS-01) |
| 외부 진입 | 엣지 프록시 하나가 SNI 로 두 클러스터에 나눔 | Gateway 마다 클라우드 LB |
| 관측 스택, 취약점 스캔 | 설치하지 않음 | 설치 (Prometheus·Alertmanager, Loki, Tempo, Grafana, Alloy, Harbor Trivy) |
