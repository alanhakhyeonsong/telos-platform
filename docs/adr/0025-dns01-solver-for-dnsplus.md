# 0025. 대상 프로필의 와일드카드 인증서는 직접 작성한 DNS Plus DNS-01 솔버로 발급하고, 솔버를 격리한다

- 상태: 채택
- 날짜: 2026-11-25
- 관계: ADR 0010(Gateway 리스너와 인증서), ADR 0008(테넌트별 와일드카드 리스너), ADR 0024(대상 프로필 `nhncloud`)

## 배경

- `telos-gateway` 차트는 리스너마다 와일드카드 인증서를 쓴다 (`*.ops.<도메인>`, 테넌트별 `*.<tenant>.apps.<도메인>`). ACME 에서 와일드카드는 DNS-01 로만 발급된다.
- cert-manager 에는 NHN Cloud DNS Plus 기본 솔버도 공개 webhook 도 없다 (2026-11-24 검색).
- DNS Plus API 는 appkey 하나로 인증하고, 그 appkey 는 같은 프로젝트의 **모든 zone** 을 바꿀 수 있다. 대상 프로젝트에는 팀이 운영하는 다른 zone 이 있다. zone 단위 권한은 문서에 없다.
- 2026-11-25 실측: DNS Plus 는 TXT 레코드 세트 생성 직후 권한 NS 와 공용 리졸버에서 응답하고, 레코드 세트 삭제 API(`recordsetIdList`)가 동작한다.

## 결정

| 항목 | 내용 |
|---|---|
| 발급 경로 | cert-manager ACME(Let's Encrypt) + webhook 솔버 `nhncloud-dnsplus` (group `acme.telos.io`). staging 으로 검증한 뒤 production 으로 바꾼다 |
| 솔버 동작 | `Present` 는 TXT 레코드 세트 생성, `CleanUp` 은 그 레코드 세트만 삭제 |
| 코드 제한 | 허용 zone 은 상수 `telos-srep.cloud.` 하나. 이름이 `_acme-challenge.` 로 시작하는 TXT 만 다룬다. 다른 zone·타입·이름 요청은 거부한다. appkey 는 로그·오류에 남기지 않는다 |
| 배치 | `mgmt-kr1` 의 전용 네임스페이스 하나. appkey 사본을 늘리지 않도록 대상 클러스터에는 두지 않는다. 대상 클러스터 인증서도 Management cert-manager 가 발급하고, OpenBao 를 거쳐 ESO 가 대상 클러스터에 TLS Secret 으로 동기화한다 (2026-11-25 결정) |
| 비밀값 | appkey 원본은 OpenBao KV, ESO 가 솔버 네임스페이스에만 Secret 을 만든다. 5단계 이전에는 부트스트랩이 같은 이름·키로 만든다 |
| 네트워크·권한 | 솔버 Pod egress 는 DNS 와 DNS Plus API 만 (NetworkPolicy). Secret 읽기는 솔버 ServiceAccount 만 |
| 사고 대응 | appkey 노출이 의심되면 팀에 먼저 알리고 재발급을 신청한다 (재발급은 고객 지원 문의이며 같은 appkey 를 쓰는 다른 작업도 바뀐다) |
| 빌드 | 솔버 이미지는 Telos 파이프라인으로 빌드·서명하고 digest 로 배포한다 |

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| acme-dns 위임 (`_acme-challenge` CNAME + acme-dns 서버) | 클러스터가 DNS Plus appkey 를 갖지 않는 장점이 있으나, 공개 DNS 서버(UDP/TCP 53) VM 을 하나 더 운영해야 한다. NHN LB 문서에 UDP 리스너가 없어 클러스터 Service 로 노출할 수 없다 |
| HTTP-01 + 호스트별 인증서 | 와일드카드 리스너(ADR 0008)를 버리고 리스너 모델을 바꿔야 한다. 앱마다 인증서가 늘어 발급 한도에 가까워진다 |
| DNS 를 DNS-01 지원 사업자로 이전 | DNS 를 NHN Cloud DNS Plus 에 두기로 했다 (ADR 0024) |
| LB·Certificate Manager 인증서 | 인증서 소유가 LB 와 클러스터로 갈린다 (ADR 0024) |

## 결과

- 얻는 것: Gateway 차트와 테넌트 리스너 모델을 바꾸지 않고 공인 와일드카드 인증서를 자동 갱신한다. 추가 서버가 없다.
- 잃는 것: 클러스터 안에 프로젝트 전체 zone 에 닿는 자격 증명이 생긴다. 솔버 코드와 이미지를 직접 유지보수한다. 대상 클러스터 인증서는 발급과 동기화 두 단계를 거치므로 만료 전 동기화 지연을 감시해야 한다.
- 다시 검토할 조건: DNS Plus 가 zone 단위 권한이나 범위 제한 토큰을 제공하면 그 자격 증명으로 바꾼다. 솔버 격리 통제 중 하나라도 지킬 수 없으면 acme-dns 위임으로 바꾼다.
