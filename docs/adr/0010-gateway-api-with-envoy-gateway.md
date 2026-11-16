# 0010. 외부 노출은 Gateway API, 구현체는 Envoy Gateway

- 상태: 채택
- 날짜: 2026-11-16

## 배경

설계에 외부 노출(LoadBalancer, Ingress) 정책이 빠져 있었다. 3단계에서 클러스터를 다시 만들 때 로컬 포트 매핑을 함께 넣어야 하므로 그 전에 정해야 한다. 커뮤니티 ingress-nginx 는 2026년 3월 은퇴해 보안 수정이 없다. 서비스 메시(Istio) 도입은 보류 상태이고(§8.2), 구현체가 바뀌어도 라우팅 정의를 유지해야 한다(ADR 0009). 비교는 `docs/reviews/platform-install-order-and-exposure.md` §5.

## 결정

- 라우팅 정의는 Gateway API standard 채널(`Gateway`, `HTTPRoute`)로 쓰고 CRD 버전을 고정한다. CRD 는 Argo CD Application 하나가 소유한다.
- 구현체는 Envoy Gateway 다. 역할 `ingress-gateway` 의 구현체로 등록한다.
- 클러스터마다 `public`·`ops` Gateway 두 개를 두고, `allowedRoutes` 와 Kyverno 호스트 이름 제한으로 테넌트·플랫폼 경계를 지킨다(design.md §6.1.1).
- 구현체 고유 정책은 플랫폼 디렉토리 한 곳에만 둔다.
- 로컬은 고정 IP 엣지 프록시(SNI 라우팅)를 대상 환경 LB VIP 처럼 두고, 그 뒤에 k3s ServiceLB 와 Gateway 를 둔다(design.md §6.1.1). 처음 정한 포트 구분(443·8443·9443)은 같은 날 엣지 프록시로 바꿨다: 노드·Pod 가 고정 주소로 이름을 찾아야 했고, 브라우저 URL 에서 포트를 없앨 수 있었다.

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| Ingress API + 컨트롤러 | 테넌트·플랫폼 역할 분리(Gateway 소유자와 라우트 소유자)가 API 에 없다. 대표 구현체 ingress-nginx 가 은퇴했다 |
| Traefik (Gateway API) | 가장 가볍지만 고유 기능이 Traefik CRD 중심이고, 메시 도입 시 교체가 필요하다. 메모리가 가장 큰 제약이 되면 다시 고른다 |
| Istio (Gateway 만) | 메시 이전이 없다는 장점이 있지만, 메시를 보류한 지금 제어 평면 부담을 먼저 진다 |
| Cilium Gateway | CNI(flannel) 교체가 전제다 |

## 결과

- 얻는 것: 구현체를 바꿔도 `HTTPRoute` 는 그대로다. Gateway 마다 프록시가 분리돼 운영자 경로와 사용자 경로가 섞이지 않는다. 데이터 평면이 Envoy 라 메시 도입 시 개념이 이어진다.
- 잃는 것: Traefik 보다 메모리를 더 쓰고(Gateway 수만큼 프록시), 구현체 고유 정책을 쓰려면 Envoy Gateway CRD 를 익혀야 한다. 로컬은 엣지 프록시 컨테이너가 하나 더 필요하다.
- 다시 검토할 조건: 서비스 메시 도입이 확정될 때(Istio 로 GatewayClass 교체), 메모리 실측이 예산을 넘을 때(Traefik).
