---
title: 아키텍처 한눈에 보기
sidebar_position: 2
description: Telos 의 구성 요소와 OSS 구현, 세부 페이지 안내
---

# 아키텍처 한눈에 보기

Telos 는 **관리 클러스터(Management) 하나**가 빌드·배포·인증·비밀값을 맡고, 앱은 **대상 클러스터**에서 실행되는 구조입니다. 사람은 포털로, 도구는 각자 좁은 권한의 기계 신원으로 일합니다.

```mermaid
flowchart LR
    Dev["개발자"] -->|"브라우저"| Portal["Telos 포털"]
    Op["운영자"] -->|"브라우저, Ansible"| Mgmt
    subgraph Mgmt ["Management 클러스터"]
        Portal
        CI["CI 엔진"]
        CD["배포 엔진 (GitOps)"]
        Reg[("이미지 레지스트리")]
        IdP["사람 인증 (SSO)"]
        Vault["비밀값·기계 인증"]
    end
    Git[("Git 저장소: 소스, 배포 정의")]
    subgraph Target ["대상 클러스터 (Alpha)"]
        App["사용자 앱"]
    end
    Portal --> CI
    Portal --> Git
    CI -->|"이미지 push"| Reg
    CI -->|"digest 커밋"| Git
    CD -->|"읽기"| Git
    CD -->|"범위 제한 계정으로 동기화"| App
    App -->|"pull, 서명 검증"| Reg
```

| 구성 요소 | 구현 (OSS) | 하는 일 |
|---|---|---|
| Telos 포털 | 자체 개발 (React, Spring Boot) | 사용자의 유일한 화면. 저장소 연결, 빌드, 배포 추적, 롤백, 런타임 조회를 한곳에서 합니다 |
| CI 엔진 | Jenkins (Kubernetes Plugin, BuildKit) | 빌드마다 전용 빌드 노드에 임시 작업 공간을 만들어 빌드·테스트·이미지·서명을 합니다. 대상 클러스터 권한이 없습니다 |
| 배포 엔진 | Argo CD | GitOps 저장소를 읽어 대상 클러스터에 반영합니다. 파이프라인이 배포 엔진을 직접 호출하지 않습니다 |
| 이미지 레지스트리 | Harbor, Trivy | 서명된 이미지를 보관하고, push 때 취약점을 스캔합니다. 대상 클러스터는 팀별 읽기 계정으로 가져갑니다 |
| 사람 인증 | Keycloak | 사람은 하나의 SSO 계정만 씁니다. 도구별 계정·토큰을 받지 않습니다 |
| 비밀값·기계 인증 | OpenBao, External Secrets Operator | 도구와 빌드의 자격 증명을 발급하고, 서명 키를 보관합니다. 클러스터의 Secret 은 ESO 가 OpenBao 에서 만듭니다 |
| 서명·정책 | cosign, Kyverno | 게시 단계가 서명하고, 클러스터의 어드미션 정책이 서명과 이미지 출처를 검증합니다 |
| 진입점 | Gateway API, Envoy Gateway, cert-manager | 외부 경로와 TLS. 운영자 경로와 사용자 경로를 Gateway 로 나눕니다 |
| 관측 | Prometheus, Alertmanager, Loki, Tempo, Grafana, Alloy | 두 클러스터의 지표·로그·트레이스를 Management 에 모으고 알림 규칙을 돌립니다. 앱은 OpenTelemetry 로 보냅니다 |

## 자세히 보기

| 페이지 | 질문 |
|---|---|
| [클러스터 구성](./clusters.md) | 무엇이 어디에서 돌고, 무엇을 서로 분리했나 |
| [구성 요소와 설치](./components.md) | 어떤 OSS 도구가 어느 클러스터·네임스페이스에, 누구 손으로 설치되나 |
| [네트워크와 외부 노출](./networking.md) | Gateway API 로 경로를 어떻게 나누고, 팀 앱은 어떻게 노출되나 |
| [관측과 취약점 스캔](./observability.md) | 지표·로그·트레이스는 어디로 모이고, 앱은 어떻게 보내며, 이미지 취약점은 어떻게 보이나 |
| [배포 흐름](./delivery-flow.md) | 커밋 하나가 어떻게 실행 중인 앱이 되고, 어떻게 되돌리나 |
| [권한 모델](./access-model.md) | 누가 무엇을 할 수 있고, 무엇은 막혀 있나 |
