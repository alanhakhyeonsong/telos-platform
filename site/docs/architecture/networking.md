---
title: 네트워크와 외부 노출
sidebar_position: 3
description: Ingress 대신 Gateway API(Envoy Gateway)로 외부 경로를 나누는 방식
---

# 네트워크와 외부 노출

Telos 는 Ingress 대신 **Kubernetes Gateway API**(standard 채널, `HTTPRoute`)로 외부 경로를 정의하고, 구현체로 **Envoy Gateway** 를 씁니다.

## 왜 Ingress 가 아니라 Gateway API 인가

| Ingress 에서 겪는 문제 | Gateway API 에서는 |
|---|---|
| 진입점 설정과 라우트가 한 오브젝트에 섞여 있어 소유자를 나누기 어렵습니다 | GatewayClass(인프라), Gateway(플랫폼 운영자), HTTPRoute(앱 소유자)로 오브젝트와 소유자가 나뉩니다 |
| 어떤 네임스페이스의 라우트가 진입점에 붙을 수 있는지 표준으로 제한하기 어렵습니다 | Gateway 리스너의 `allowedRoutes` 가 네임스페이스 라벨로 받을 라우트를 정합니다. 팀 격리에 그대로 씁니다 |
| 인증·TLS·헤더 같은 기능이 구현체별 어노테이션입니다 | 경로 일치(경로·메서드)는 표준 필드이고, 인증 같은 확장은 정책 오브젝트(SecurityPolicy 등)로 라우트에 붙입니다 |

## 구성 요소

```mermaid
flowchart TB
    subgraph CTRL ["telos-envoy-gateway"]
        EG["Envoy Gateway 컨트롤러"]
    end
    subgraph GWNS ["telos-gateway"]
        GC["GatewayClass + EnvoyProxy (데이터 평면 설정)"]
        GWP["Gateway public"]
        GWO["Gateway ops"]
        SP["SecurityPolicy (ops 앞단 SSO)"]
    end
    EG -->|"감시, Envoy 프록시 생성"| ENV["Envoy 프록시 Deployment + LoadBalancer Service (Gateway 마다)"]
    GC --> GWP
    GC --> GWO
    GWP --> ENV
    GWO --> ENV
    SP -.->|"ops 라우트에 적용"| GWO
    R1["HTTPRoute (도구 네임스페이스)"] -->|"parentRef"| GWO
    R2["HTTPRoute (포털, SSO)"] -->|"parentRef"| GWP
```

- **Envoy Gateway 컨트롤러**가 Gateway 오브젝트를 보고 Gateway 마다 Envoy 프록시와 `LoadBalancer` Service 를 만듭니다. 클라우드에서는 이 Service 를 보고 클라우드 컨트롤러가 LB 를 만듭니다. Telos 가 LB 를 직접 만들지 않습니다.
- **TLS 는 Envoy 가 종단**합니다. 인증서는 cert-manager 가 발급해 Gateway 네임스페이스의 Secret 으로 둡니다. 클라우드 검증 환경은 Let's Encrypt DNS-01, 로컬 프로필은 로컬 CA 입니다.
- 클라우드 LB 는 TCP 로 넘기고 PROXY 프로토콜로 원래 출발지 IP 를 전합니다.

## Management 의 두 Gateway

| Gateway | 호스트 | 받는 라우트 (네임스페이스 라벨 `telos.io/purpose`) | 용도 |
|---|---|---|---|
| `public` | `*.<도메인>` | `portal`, `identity`, `app` | 사용자 경로: 포털, SSO(Keycloak) |
| `ops` | `*.ops.<도메인>`, 레지스트리 호스트 | `platform-tool` | 운영자 경로: 도구 관리 화면, 기계 호출 API |

두 Gateway 는 LB 와 고정 IP 도 따로입니다. 운영자 경로와 사용자 경로가 같은 진입점을 공유하지 않습니다.

### ops 경로: 앞단 SSO 와 예외

```mermaid
flowchart LR
    B["운영자 브라우저"] -->|"https"| O["Gateway ops"]
    O --> SSO{"SecurityPolicy: SSO 로그인, 운영자 그룹만"}
    SSO -->|"통과"| T["Argo CD, Jenkins, OpenBao UI, Harbor UI, Grafana"]
    M["기계 호출 (CLI, 레지스트리 클라이언트, 대상 클러스터)"] -->|"https"| O
    O --> EX["예외 라우트: 각자 인증"]
    EX --> A1["OpenBao API (/v1/): OpenBao 토큰"]
    EX --> A2["레지스트리 API (/v2/, /service/token): robot 토큰"]
    EX --> A3["수집 경로 (지표 write, 로그 push): 클러스터별 basic auth"]
```

- ops Gateway 는 **기본 거부**입니다. 브라우저용 라우트는 SSO 로그인과 운영자 그룹(`telos-operators`, `telos-viewers`)을 통과해야 합니다.
- 기계 호출 경로는 브라우저 로그인을 할 수 없으므로 SSO 예외로 두고, 각 도구의 토큰 인증을 씁니다. 예외 라우트는 **경로와 메서드를 좁혀서** 엽니다. 예를 들어 수집 호스트는 지표 write(`POST /api/v1/write`)와 로그 push(`POST /loki/api/v1/push`) 두 경로만 열고, 그 밖은 라우트가 없어 404 입니다.
- 각 도구의 라우트는 도구 네임스페이스에 둡니다. 레지스트리(Harbor)는 차트가 스스로 라우트를 만들고, 나머지는 Telos Gateway 차트의 라우트 목록이 만듭니다.

## 대상 클러스터의 Gateway

```mermaid
flowchart LR
    U["앱 사용자"] -->|"https://앱.팀.apps.도메인"| GW["Gateway public (대상 클러스터)"]
    GW --> L1["리스너 tenant-team-a: *.team-a.apps.도메인"]
    GW --> L2["리스너 tenant-team-b: *.team-b.apps.도메인"]
    L1 -->|"라벨 telos.io/tenant=team-a 인 네임스페이스만"| R1["HTTPRoute (app-team-a-*)"]
    L2 -->|"라벨 telos.io/tenant=team-b 인 네임스페이스만"| R2["HTTPRoute (app-team-b-*)"]
```

- 대상 클러스터의 `public` Gateway 와 **팀마다 하나의 리스너**는 프로비저너가 만듭니다. 리스너는 자기 팀 앱 네임스페이스의 라우트만 받습니다. 다른 팀 호스트 이름으로 라우트를 만들어도 붙지 않습니다.
- 앱의 HTTPRoute 는 표준 앱 차트가 만듭니다. 팀은 values 로 호스트 이름과 경로를 정하고, 붙을 Gateway 는 차트 기본값(`telos-gateway/public`)입니다. 다른 Gateway 를 적어도 그 Gateway 리스너가 팀 네임스페이스 라벨을 허용하지 않으면 붙지 않습니다.
- 대상 클러스터에는 인증서 발급자를 두지 않습니다. 팀 리스너 인증서는 아래처럼 Management 에서 받아 옵니다.

### 팀 인증서가 대상 클러스터로 가는 길

```mermaid
sequenceDiagram
    participant CM as cert-manager (Management)
    participant PS as PushSecret (Management)
    participant OB as OpenBao
    participant ES as ExternalSecret (대상 클러스터)
    participant GW as Gateway 리스너 (대상 클러스터)

    CM->>CM: 팀 와일드카드 인증서 발급
    PS->>OB: 인증서를 클러스터·팀 경로에 저장
    ES->>OB: ops Gateway 의 OpenBao API 경로로 읽기 (클러스터 신원)
    ES->>GW: Secret 생성, 리스너가 사용
```

대상 클러스터의 비밀값도 같은 방식입니다. 대상 클러스터의 External Secrets Operator 가 자기 클러스터 신원(서비스 계정 JWT)으로 OpenBao 에 로그인해 팀 범위 값만 읽습니다.

## 클러스터 안 통신 원칙

- **도구끼리는 클러스터 안 Service 로** 부릅니다. 예를 들어 Management 의 수집기는 Gateway 를 거치지 않고 Prometheus·Loki Service 로 바로 보냅니다.
- **브라우저와 도구가 같은 이름을 써야 하는 곳은 공개 이름을 씁니다.** SSO 발급자 주소(issuer)는 브라우저와 클러스터 안 도구가 같은 값을 봐야 토큰 검증이 맞습니다.
- **빌드 작업 공간은 기본 차단**입니다. 팀 빌드 네임스페이스의 NetworkPolicy 가 사설 대역을 막고, 레지스트리처럼 필요한 목적지만 엽니다. 빌드 공간에서 대상 클러스터로 가는 길은 없습니다.
