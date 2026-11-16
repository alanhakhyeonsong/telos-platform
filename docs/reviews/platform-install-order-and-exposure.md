# 검토: Management 플랫폼 도구 설치 순서와 외부 노출(LB, Ingress/Gateway)

- 날짜: 2026-11-16
- 상태: 검토 (결정 전). 결정은 design.md 와 ADR 로 옮긴다.
- 관련: design.md §3.2, §3.9, §6.1, §7.1, §8.2, ADR 0004·0005

## 1. 목적

1. Management 클러스터에 올릴 OSS 도구 사이의 의존 관계와 영향도를 정리해, 설계서 §7.1 단계 순서를 유지하면서 **도구 설치 순서**를 다시 정의할 근거를 만든다.
2. 설계에 빠져 있던 **외부 노출 정책**(LoadBalancer 공급자, Ingress/Gateway 구현체)을 서비스 메시(Istio) 이전 가능성까지 포함해 선택지로 정리한다.

## 2. 배경

- 배포 정의는 Helm 기본이고 Argo CD가 설치한다(ADR 0004). 그런데 §7.1은 Argo CD가 4단계, Jenkins가 2단계다.
- 인증은 Keycloak + OpenBao로 확정했다(ADR 0005). 두 도구는 다른 도구들의 SSO와 비밀값의 전제이면서, 자기도 DB·TLS·저장소를 필요로 한다.
- 로컬 프로필은 `--disable=traefik` 이라 Ingress 컨트롤러가 없다. TLS 발급자(cert-manager 등)도 설계에 없다.
- 외부 사실 두 가지가 선택지를 좁힌다.
  - 커뮤니티 ingress-nginx 는 2026년 3월에 은퇴해 보안 수정이 더 나오지 않는다. 쿠버네티스는 Gateway API나 다른 컨트롤러로의 이전을 권고한다.
  - Bitnami 무료 카탈로그가 2025년 8월부터 바뀌어, 과거 버전 이미지는 갱신 없는 `bitnamilegacy` 로 옮겨졌다. Keycloak·PostgreSQL을 Bitnami 차트로 올리는 흔한 방식은 쓰지 않는다.

## 3. 도구 의존 관계와 영향도

### 3.1 의존 그래프

실선은 없으면 동작하지 않는 **강한 의존**, 점선은 나중에 연결해도 되는 **약한 의존**(주로 SSO, 비밀값 이전)이다.

```mermaid
flowchart LR
    Boot["프로필 부트스트랩<br/>클러스터, CLUSTER_ID, 초기 비밀값"]
    LB["LB 공급자<br/>ServiceLB / MetalLB / 클라우드"]
    CM["cert-manager<br/>+ ClusterIssuer"]
    GW["Gateway 컨트롤러"]
    Argo["Argo CD"]
    Kyv["Kyverno"]
    PG["PostgreSQL<br/>(CloudNativePG)"]
    KC["Keycloak"]
    Bao["OpenBao"]
    ESO["ESO"]
    Jen["Jenkins"]
    Har["Harbor"]
    Obs["관측 스택"]
    Portal["Telos 포털"]

    Boot --> Argo
    LB --> GW
    CM --> GW
    GW --> KC
    PG --> KC
    CM --> Bao
    Bao --> ESO
    KC --> Portal
    Bao --> Portal
    Jen --> Portal
    Argo --> Portal
    Har --> Portal
    Argo -->|"설치"| GW
    Argo -->|"설치"| Jen
    KC -.->|"SSO"| Argo
    KC -.->|"SSO"| Jen
    KC -.->|"SSO"| Har
    KC -.->|"SSO"| Obs
    KC -.->|"OIDC auth"| Bao
    ESO -.->|"비밀값 이전"| Jen
    ESO -.->|"비밀값 이전"| Argo
    Bao -.->|"게시 단계 자격 증명 (3단계)"| Jen
```

### 3.2 영향도

| 도구 | 강한 의존 | 이 도구가 멈추면 | 설치 시점 판단 |
|---|---|---|---|
| Argo CD | 없음 (부트스트랩이 설치) | 신규 배포·드리프트 복구가 멈춤. 실행 중 워크로드는 영향 없음(§6.6) | 다른 도구를 GitOps로 올리려면 가장 먼저 |
| LB 공급자, Gateway 컨트롤러 | LB, TLS 발급자 | 외부에서 UI·API·OIDC 접근 불가. 클러스터 내부 통신은 영향 없음 | Keycloak 앞에 반드시 필요. 그 전에는 port-forward로 대체 가능 |
| cert-manager | 없음 (발급 CA는 부트스트랩 비밀값) | 인증서 갱신 실패. 만료 전까지는 영향 없음 | Gateway·OpenBao·Keycloak 앞 |
| Kyverno | 없음 | `failurePolicy` 가 Fail이면 정책 대상 리소스 생성이 막힘 | 감사(Audit) 모드로 일찍 설치하고, 강제(Enforce)는 위반을 정리한 뒤. 늦게 넣으면 기존 리소스 위반이 한꺼번에 드러남 |
| PostgreSQL | 스토리지 | Keycloak, 포털 정지 | Keycloak 직전. Bitnami 대신 CloudNativePG 연산자 권장 |
| Keycloak | PostgreSQL, Gateway+TLS (issuer URL이 브라우저와 클러스터 안에서 같아야 함) | **신규 로그인 전부 불가.** 발급된 토큰은 만료까지 유효 | 5단계. 다만 issuer 호스트 이름은 그 전에 정한다 |
| OpenBao | 스토리지, TLS | 비밀값 조회·동적 자격 증명 발급 불가. ESO가 이미 만든 Secret은 남음. 재시작 시 수동 unseal 필요 | 5단계. 그 전 비밀값은 `$HOME/.telos/local/` 부트스트랩 |
| ESO | OpenBao | Secret 갱신 중단. 기존 Secret 유지 | OpenBao 직후 |
| Jenkins | 없음 (2단계 기준) | 빌드 중단. 배포 경로는 영향 없음 | 2단계. Ingress 없이 port-forward, 웹훅 대신 수동·폴링 |
| Harbor | TLS (로컬은 클러스터 밖) | push·pull 불가. **노드에 캐시되지 않은 이미지의 Pod 재시작 실패** | 3단계 |
| 관측 스택 | 스토리지 | 가시성 상실. 서비스 영향 없음 | 6단계 (로컬은 메모리 때문에 단계별로) |
| Telos 포털 | Keycloak, OpenBao, Jenkins, Argo CD, Harbor, DB | 사용자 기능 정지. 배포 경로는 계속 동작(§3.11.1) | 마지막 |

### 3.3 순환 의존과 해소

| 순환 | 해소 방법 |
|---|---|
| Argo CD가 Keycloak을 설치하는데, Argo CD 로그인은 Keycloak SSO | Argo CD는 로컬 관리자(break-glass)로 시작하고, Keycloak이 뜬 뒤 OIDC로 바꾼다. 관리자 비밀번호는 이후 OpenBao로 옮긴다 |
| OpenBao가 비밀값을 주는데, OpenBao 자신과 Argo CD 저장소 자격 증명은 그 전에 필요 | 프로필 부트스트랩이 `$HOME/.telos/local/` 의 초기 비밀값으로 Kubernetes Secret을 만든다. OpenBao 초기화·unseal은 런북으로 사람이 한다 |
| Keycloak DB 비밀번호가 OpenBao보다 먼저 필요 | 부트스트랩 Secret으로 시작하고, OpenBao Database 엔진 동적 계정으로 회전한다 |
| TLS 발급 CA가 cert-manager보다 먼저 필요 | 프로필별 CA 키를 부트스트랩 Secret으로 넣는다. 대상 환경은 사내 CA나 ACME |

### 3.4 설치 계층 (Argo CD sync wave 기준 제안)

| 계층 | 구성요소 | 설치 주체 |
|---|---|---|
| 0. 프로필 부트스트랩 | 클러스터, `CLUSTER_ID`, LB 공급자(프로필 기본), 초기 비밀값, Argo CD 최초 설치와 루트 Application | `profiles/<프로필>/` 스크립트 |
| 1. 클러스터 기반 | cert-manager + ClusterIssuer, Gateway 컨트롤러, Kyverno(감사 모드), CloudNativePG 연산자 | Argo CD |
| 2. ID·비밀 | PostgreSQL, Keycloak, OpenBao, ESO | Argo CD (+ OpenBao unseal 런북) |
| 3. CI/CD | Jenkins, Harbor 연동 | Argo CD |
| 4. 관측 | kube-prometheus-stack, Loki, Alloy (Tempo는 5단계) | Argo CD |
| 5. 포털 | Telos 포털 | Telos 파이프라인 |
| 전환 | Argo CD·Jenkins·Harbor·Grafana SSO를 Keycloak으로, 비밀값을 OpenBao로, Kyverno Enforce | GitOps 변경 |

### 3.5 §7.1 단계 순서와 맞추기

§7.1의 단계 순서(무엇을 검증하는가)는 유지하고, 도구 설치 계층(어떻게 올리는가)은 위 표를 따른다. 남는 문제는 2단계 Jenkins를 누가 설치하느냐다.

| 안 | 내용 | 장점 | 비용 |
|---|---|---|---|
| A. 계층 0을 2단계 시작에 둔다 | 2단계 첫 작업으로 Argo CD 부트스트랩(자기 관리만, Alpha 배포는 4단계 그대로). Jenkins는 Argo CD Helm Application으로 | 처음부터 GitOps. 4단계에서 옮겨 심는 작업 없음 | 2단계 작업량 증가. GitOps 저장소 읽기 자격 증명을 2단계에 준비 |
| B. 2단계는 `helm install`, 4단계에 Argo CD로 편입 | 같은 values 파일로 직접 설치하고 4단계에서 Argo CD Application이 같은 리소스를 넘겨받음 | 2단계가 가볍다 | 편입 시 Helm 릴리스 Secret 정리, 라벨·소유권 diff 처리. 편입 자체가 검증 대상이 됨 |

메모리(로컬 13.7 GiB)는 두 안이 같다. Argo CD는 4단계에 어차피 올라간다.

**결정 (2026-11-16): A안.** 도구는 처음부터 Argo CD Application으로 설치하고, 설치 후 도구 내부 설정은 Ansible(기반)과 Telos 프로비저너(팀 단위)가 맡는다. design.md §3.14, ADR 0007.

## 4. 외부 노출: LoadBalancer 공급자

| 프로필 | 선택지 | 비고 |
|---|---|---|
| `local` (k3d, Docker Desktop Mac) | k3s ServiceLB(내장) + **k3d 포트 매핑**(`443:443@loadbalancer`) | Docker Desktop on Mac에서는 컨테이너 IP로 호스트가 직접 라우팅되지 않는다. MetalLB로 IP를 줘도 Mac 브라우저에서 닿지 않으므로 포트 매핑이 사실상 유일한 경로. 포트 매핑은 **클러스터 생성 시에만** 넣을 수 있다 (라이브 미검증) |
| `reference-vm` | MetalLB(L2) 또는 kube-vip, 단순하면 k3s ServiceLB | VM 대역에서 IP 풀을 예약 |
| `target` 클라우드 | 클라우드 LB (예: AWS Load Balancer Controller) | 프로필에서만 다르고 Gateway 정의는 같음 |

로컬은 3단계에서 Harbor CA(`registries.yaml`)를 넣으려고 클러스터를 어차피 다시 만든다. **포트 매핑도 그때 같이 넣으면 재생성이 한 번으로 끝난다.** 그래서 외부 노출 결정 시한은 3단계 재생성 전이다.

## 5. 외부 노출: Ingress/Gateway 구현체

### 5.1 원칙 제안

- **라우팅 정의는 Gateway API(`Gateway`, `HTTPRoute`)로 쓴다.** 구현체를 바꿔도 `HTTPRoute` 는 그대로 두고 `GatewayClass` 와 `Gateway` 만 바꾼다. 구현체 전용 기능(전용 CRD, 주석)은 쓰는 곳을 한 디렉토리에 모아 이전 비용을 눈에 보이게 한다.
- §6.1의 노출 경계를 Gateway 두 개로 나눈다.

| Gateway | 붙는 경로 | 접근 제한 |
|---|---|---|
| `public` | 포털, Keycloak(로그인), GitHub 웹훅 수신(중계 경로) | TLS 필수. 웹훅은 서명 검증 경로만 |
| `ops` | Argo CD, Jenkins, Harbor, Grafana, OpenBao UI | 운영자 사설 경로. 리스너를 분리하고 출발지 제한, Keycloak SSO |

- Keycloak issuer 호스트 이름(예: `sso.telos.internal`)은 브라우저와 클러스터 안(API 서버 OIDC, 포털, 도구)에서 **같은 이름으로 같은 Gateway에 닿아야** 한다. 로컬은 Mac의 `/etc/hosts` 와 CoreDNS 재작성(또는 k3d `NodeHosts`)을 함께 맞춘다. (라이브 미검증)

### 5.2 구현체 후보

메모리는 추정이다.

| 후보 | Gateway API | 추정 메모리 | 장점 | 단점 |
|---|---|---|---|---|
| Traefik (별도 Helm 설치) | 지원 | 0.05~0.1 GB | 가볍고 k3s에 익숙한 선택. 로컬 예산에 유리 | 메시로 갈 때 구현체 교체 필요. k3s 내장판은 Argo CD 밖이므로 쓰지 않고 차트로 설치 |
| Envoy Gateway | 지원 (Gateway API 전용 구현) | 0.2~0.3 GB | 데이터 평면이 Istio와 같은 Envoy라 설정 개념이 이어진다 | Istio로 갈 때도 결국 구현체 교체 |
| Istio (Gateway만, 메시 없이) | 지원 | 0.3~0.6 GB (istiod + gateway) | 나중에 ambient 메시를 켜면 Ingress 이전이 없다 | 메시를 보류한 지금 시점에 제어 평면 운영 부담을 먼저 진다(§8.2) |
| ingress-nginx | Ingress만 | | | **2026-03 은퇴, 제외** |
| Cilium Gateway | 지원 | | eBPF 기반 | CNI(flannel) 교체가 전제. 범위 밖 |

### 5.3 이전 경로 시나리오

```mermaid
flowchart LR
    S["지금: Gateway API로 라우트 작성"]
    T["Traefik GatewayClass"]
    E["Envoy Gateway GatewayClass"]
    I["Istio GatewayClass"]
    M["Istio ambient 메시<br/>(대상 클러스터)"]
    S --> T
    S --> E
    S --> I
    T -->|"메시 도입 결정 시<br/>라우트 단위 병행 이전"| I
    E -->|"메시 도입 결정 시"| I
    I -->|"ambient 활성화"| M
```

- 두 GatewayClass는 한 클러스터에 같이 둘 수 있다. 이전은 `HTTPRoute` 의 `parentRefs` 를 하나씩 새 Gateway로 옮기는 방식으로, 라우트 단위로 되돌릴 수 있다.
- 메시 도입 조건(§8.2)이 충족될 가능성이 낮으면 Traefik, 높으면 Istio Gateway를 먼저 두는 편이 총비용이 작다. Envoy Gateway는 그 중간이다.

**결정 (2026-11-16): Gateway API(standard) + Envoy Gateway.** 계약과 로컬 포트 배치는 design.md §6.1.1, ADR 0010.

## 6. 함께 정해야 할 항목

| 항목 | 선택지 | 시한 |
|---|---|---|
| 2단계 Jenkins 설치 주체 | **A안으로 결정** (§3.5) | 결정됨 |
| Gateway API 채택 여부 | **채택으로 결정** | 결정됨 |
| 구현체 | **Envoy Gateway 로 결정** | 결정됨 |
| 로컬 포트 매핑과 호스트 이름 체계 | `*.telos.internal`, 443 매핑 | 3단계 재생성 전 |
| TLS 발급자 | cert-manager + 프로필 CA (대상 환경은 사내 CA·ACME) | 3단계 |
| PostgreSQL 공급 | CloudNativePG(권장) / 공식 이미지 StatefulSet / 관리형 DB | 5단계 전 |
| Keycloak 설치 | 공식 Keycloak Operator / 커뮤니티 차트 (Bitnami 제외) | 5단계 전 |

## 7. 운영·보안 고려

- `ops` Gateway는 사용자 경로와 리스너·인증서를 분리한다. 운영 UI가 `public` 에 실수로 붙지 않도록 Kyverno로 `HTTPRoute` 의 `parentRefs` 를 네임스페이스별로 제한한다.
- Keycloak과 OpenBao는 장애 영향이 가장 크다. 둘의 백업(§6.2), OpenBao unseal 런북, Keycloak 장애 시 break-glass 로그인 경로를 6단계 전에 시험한다.
- 차트 출처는 공식 저장소나 프로젝트 소유 저장소로 제한하고 버전을 고정한다(ADR 0004). Bitnami 계열 하위 차트가 끌려오지 않는지 `helm template` 결과의 이미지 목록으로 확인한다.

## 출처

- [Ingress NGINX Retirement: What You Need to Know (Kubernetes 블로그, 2025-11-11)](https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/)
- [Ingress NGINX: Statement from the Kubernetes Steering and Security Response Committees (2026-01-29)](https://www.kubernetes.io/blog/2026/01/29/ingress-nginx-statement/)
- [Bitnami deprecates free images: migration steps and alternatives (Northflank)](https://northflank.com/blog/bitnami-deprecates-free-images-migration-steps-and-alternatives)
- [Bitnami 전환과 Keycloak 사용자 대응 (bare.id)](https://www.bare.id/en/blog/bitnami-umstellung-was-keycloak-nutzer-jetzt-wissen-und-tun-mussen)
