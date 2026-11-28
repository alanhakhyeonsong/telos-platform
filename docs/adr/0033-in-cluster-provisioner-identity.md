# 0033. 프로비저너는 Management 에서 별도 워크로드로 돌고, 신원은 자기 SA 토큰에서 시작한다

- 상태: 채택 (2026-11-28 결정 PI-D1~D7. 구현은 활성화 단계 A1~A3 로 켰다. 2026-11-28 nhncloud 실측: `verify-provisioner-identity` PASS 109, `verify-provisioner` PASS 29, 포털 점검·적용, 양방향 동시 적용 409 와 보유자 표시, 기동 4시간 뒤 적용(토큰 재로그인). 장애 전환 절차는 `docs/guides/provisioner-fallback.md`)
- 날짜: 2026-11-28
- 관계: ADR 0022(프로비저너 머신 신원)의 "5-5 에서 클러스터 안 실행으로 바꾸면 SA 를 그대로 쓴다" 를 바꾼다(Management 는 새 SA, 대상 클러스터는 같은 SA). ADR 0028(secret_id 발급)은 로컬 실행에만 남는다. ADR 0016(클러스터 워크로드는 AppRole 금지, JWT auth)을 따른다. ADR 0027(포털 서명 검증 공개키)의 첫 대조 예외를 둔다. ADR 0008(네임스페이스 규칙), design.md §2.3·§3.11.3·§3.14.1

## 배경

- 프로비저너는 운영자 Mac 에서만 돈다(`make provision`, `make portal-dev PROVISIONER=true`). Management 에 배포한 포털의 대조 API 는 503 `PROVISIONER_DISABLED` 다.
- 로컬 신원은 운영자가 만드는 두 파일이다. OpenBao 는 AppRole `telos-provisioner` 의 래핑 secret_id(15분 1회, ADR 0022·0028), Kubernetes 는 클러스터마다 SA `telos-portal/telos-provisioner` 의 8시간 토큰 kubeconfig 다. 클러스터 안 워크로드에 이 경로를 그대로 쓰면 AppRole secret_id 라는 장기 비밀을 Pod 에 두게 된다(ADR 0016 위반).
- 쓰기 범위 정책 `telos-provisioner-scope`(ValidatingAdmissionPolicy)는 요청 username 으로 대상을 고른다. 프로비저너 ClusterRole 을 받는 주체가 조건에 없으면 정책이 아예 걸리지 않는다(fail-open).
- 적용 잠금은 JVM 안 `ReentrantLock` 이다. portal-api 롤아웃(maxSurge 25%) 중 Pod 둘이 겹치고, 로컬 실행과의 배제도 없다.

## 결정

| ID | 항목 | 내용 |
|---|---|---|
| PI-D1 | 실행 형태 | 같은 소스·같은 이미지의 별도 워크로드 `portal-provisioner`(프로비저너 전용 프로필, 사용자 인입 없음, replicas 1, `Recreate`). portal-api(BFF)는 인가 `platform:Reconcile` 뒤 내부 API 로 부른다. 공개 BFF 는 프로비저너 자격 증명을 갖지 않는다 |
| PI-D2 | OpenBao 신원 | Management JWT auth `auth/jwt-telos-<mgmt>` 의 역할 `telos-provisioner`. `bound_subject` 는 PI-D5 의 SA, audience `openbao`, 정책은 로컬 AppRole 과 같은 `telos-provisioner`(권한을 넓히지 않는다). 토큰 10분, 갱신으로 최대 1시간, 그 뒤는 projected 토큰으로 다시 로그인. 정책에 `auth/token/renew-self` 를 명시한다. AppRole 은 로컬 실행 전용으로 남는다 |
| PI-D3 | 대상 클러스터 신원 | 대상 클러스터에는 로컬과 같은 SA `telos-portal/telos-provisioner` 를 쓴다. Ansible 이 30일(720h) 토큰을 kubeconfig 로 묶어 KV `platform/provisioner/clusters/<CLUSTER_ID>`(필드 `kubeconfig`)에 두고 `make configure` 가 20일마다 회전한다(포털 런타임 조회 kubeconfig 와 같은 작업 파일). 프로비저너는 자기 OpenBao 토큰으로 직접 읽는다. ESO 로 꺼내지 않는다(`eso-platform` 은 `platform/provisioner/*` 를 거부한다) |
| PI-D4 | BFF 호출 인증 | portal-api Pod projected 토큰(audience `telos-provisioner`)을 프로비저너가 TokenReview 로 확인하고 주체 `system:serviceaccount:app-platform-portal-api:portal-api` 만 받는다. 프로비저너 SA 에는 `tokenreviews create` 하나만 준다(`system:auth-delegator` 는 SubjectAccessReview 까지 열어 주지 않는다). NetworkPolicy 로 portal-api 네임스페이스만 인입 |
| PI-D5 | 네임스페이스·SA | `app-platform-portal-provisioner` / SA `portal-provisioner`(ADR 0008 앱 규칙, GitOps 소유). Ansible 은 ClusterRoleBinding `telos-provisioner-in-cluster` 로 같은 ClusterRole `telos-provisioner` 에 묶고, 쓰기 범위 정책의 username 조건을 "로컬 SA 또는 이 SA" 로 넓힌다. 정책 조건을 먼저 바꾸고 바인딩은 그 뒤에 만든다 |
| PI-D5 | 적용 잠금 | Lease `telos-provisioner-apply`(Management, 위 네임스페이스). 로컬 실행과 클러스터 안 실행이 같은 Lease 를 잡는다. holderIdentity 는 `local:<로그인 이름>` 또는 `pod:<Pod 이름>`. 잡기·갱신·놓기는 프로비저너 앱(Kotlin)이 하고, `make provision` 은 켜기(`TELOS_PROVISIONER_LEASE`, 활성화 전 기본 false)와 보유자 이름(`TELOS_PROVISIONER_LEASE_HOLDER`)만 넘긴다. 권한은 GitOps 가 Lease 네임스페이스에 두는 Role·RoleBinding `telos-provisioner-lease`(주체: 새 SA 와 로컬 SA `telos-portal/telos-provisioner`)다. 쓰기 범위 정책은 leases 를 대상으로 하지 않아 Lease 쓰기를 막지 않는다. 놓기는 보유자를 비우는 update 다. 만료는 60초, 적용 중 20초마다 갱신을 권장값으로 둔다(Pod 가 죽으면 1분 안에 풀린다) |
| PI-D3 | CA 번들 | 로컬 실행의 `ca-cert-file`(빌드 네임스페이스 ConfigMap `ca.crt` 로 넣는 PEM. profile-ca 는 프로필 CA, 그 밖은 `build-ca-bundle.pem`)과 같은 PEM 을 Ansible 이 KV `platform/provisioner/ca-bundle`(필드 `pem`)에 둔다. configure 가 멱등 갱신하고, 클러스터 안 프로비저너는 자기 OpenBao 토큰으로 읽는다 |
| PI-D4 | 내부 호출 주소 | `http://portal-provisioner.app-platform-portal-provisioner.svc.cluster.local:80`(표준 앱 차트 Service 기본 포트 80) |
| PI-D6 | 새 환경 첫 대조 | 로컬 `make provision` 이다. `telos-verify-portal` 공개키(ADR 0027)를 프로비저너가 맞추기 전에는 포털 이미지가 거부되므로 클러스터 안 프로비저너가 첫 대조를 할 수 없다. ADR 0027 의 경로는 그대로 두고 첫 대조만 예외로 한다 |
| PI-D7 | 이미지·배포 정의 | telos-gitops-platform `apps/portal-provisioner`. 이미지는 portal-api 와 같은 digest(CI 게시가 두 앱 `values-image.yaml` 을 함께 갱신), 빌드는 한 번 |

```mermaid
flowchart LR
    BFF["portal-api (BFF)"] -->|"내부 API, projected 토큰 (aud telos-provisioner)"| PV["portal-provisioner (SA portal-provisioner)"]
    PV -->|"JWT 로그인 jwt-telos-mgmt, 역할 telos-provisioner"| OB[("OpenBao")]
    OB -->|"kv/platform/provisioner/* (도구 계정, 대상 kubeconfig)"| PV
    PV -->|"Pod SA 토큰, ClusterRole telos-provisioner + 쓰기 범위 정책"| MK["Management API"]
    PV -->|"KV kubeconfig (SA telos-portal/telos-provisioner)"| AK["대상 클러스터 API"]
    PV -->|"Lease telos-provisioner-apply"| L[("Lease")]
    LOC["로컬 make provision (AppRole, 로컬 kubeconfig)"] -->|"같은 Lease"| L
```

**활성화 순서**

| 단계 | 무엇 | Lease |
|---|---|---|
| A1 신원 | `make configure`: JWT 역할, 정책 조건, 바인딩, TokenReview, 대상 kubeconfig KV, CA 번들 KV | Lease 네임스페이스가 아직 없다. 로컬 Lease 는 끈 채로 둔다 |
| A2 워크로드 | GitOps 가 네임스페이스·Lease Role·RoleBinding·SA·워크로드를 만든다 | 이때부터 로컬 `TELOS_PROVISIONER_LEASE=true` |
| A3 BFF 연결 | portal-api 설정 `telos.portal.provisioner.remote-url` | 포털과 로컬이 같은 Lease 로 배제된다 |

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| portal-api 안에서 프로비저너 켜기 | 일은 적지만 공개 BFF Pod 가 Harbor 전체 push·GitHub Administration 쓰기 자격 증명을 갖는다. 롤아웃 겹침도 그대로다 |
| OpenBao Kubernetes auth | 설계서 §2.3 이 쓰지 않기로 했다(클러스터마다 TokenReview 계정이 하나 더 생긴다) |
| AppRole secret_id 를 Pod 에 둔다 | ADR 0016 위반(장기 비밀). 회전·전달 경로가 또 생긴다 |
| 대상 클러스터 토큰을 OpenBao Kubernetes secrets engine 으로 짧게 발급 | 대상 클러스터에 OpenBao 용 강한 SA(토큰 발급 권한)가 생겨 지금보다 넓다. 후속 검토 |
| 기존 SA `telos-portal/telos-provisioner` 를 Management Pod 에 붙인다 | 정책 조건을 안 바꿔도 되지만 `telos-portal` 은 Ansible 소유 네임스페이스라 GitOps 워크로드를 두면 소유가 섞인다 |
| BFF 호출에 공유 비밀 헤더, mTLS | 공유 비밀은 회전·보관할 비밀이 하나 더 생긴다. mTLS 는 인증서 수명 관리가 이 규모에 과하다 |
| Lease 를 셸(`make provision`)이 잡는다 | 셸이 죽으면 놓지 못하고, 갱신 주기를 셸에서 유지해야 한다. 두 실행 경로의 잠금 규칙이 둘로 갈린다. 앱 하나가 같은 코드로 잡는다 |
| Lease 네임스페이스나 Lease 권한을 Ansible 이 만든다 | A1 에서 바로 로컬 Lease 를 켤 수 있지만 네임스페이스 소유가 섞인다(GitOps 가 같은 이름을 선언하면 두 쪽이 라벨을 서로 덮는다). 네임스페이스가 있을 때만 묶으면 새 환경에서 configure 를 두 번 돌려야 한다 |
| 공개키(ADR 0027)를 Ansible 이 맞춰 첫 대조도 클러스터 안에서 | ADR 0027 을 되돌리는 일이라 이 결정 범위 밖 |

## 결과

- 얻는 것: Management 포털에서 운영자가 대조를 실행한다. 클러스터 안 신원에는 운영자가 발급한 임시 자격 증명이 없다(SA projected 토큰 → JWT). 권한은 로컬 신원과 같다(같은 ClusterRole, 같은 정책, 같은 OpenBao 정책). 로컬과 클러스터 안 적용이 Lease 하나로 배제된다.
- 잃는 것: 대상 클러스터 kubeconfig 가 30일 토큰으로 KV 에 산다(포털 런타임 조회와 같은 수준). `make configure` 가 20일 넘게 돌지 않으면 만료된다(`make verify-provisioner-identity` 가 남은 기한 10일 미만을 FAIL 로 본다). Lease holderIdentity 에 운영자 로그인 이름이 남는다(`TELOS_PROVISIONER_LEASE_HOLDER` 로 바꿀 수 있다).
- 다시 검토할 조건: 대상 클러스터가 늘어 토큰 회전이 부담이 되면 OpenBao Kubernetes secrets engine 을 다시 본다. portal-provisioner 를 여러 개 띄우거나 리더 선출이 필요해지면 Lease 기간·갱신을 다시 정한다. ADR 0027 경로가 바뀌면(`key.expression` 등) 첫 대조 예외(PI-D6)를 다시 본다.
