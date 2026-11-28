# 프로비저너 장애 시 로컬 실행 전환 런북

Management 안의 프로비저너(`portal-provisioner`, ADR 0033)가 대조를 실행하지 못할 때, 운영자 환경의 `make provision` 으로 같은 대조를 이어 가는 절차다. 두 실행 경로는 같은 코드, 같은 적용 잠금(Lease)을 쓴다. 전환은 "포털 버튼 대신 운영자 셸에서 실행"일 뿐이고 포털 설정을 바꾸지 않는다.

- 2026-11-28 nhncloud 에서 확인한 것: 포털 적용, 양방향 동시 적용 거부(409 와 보유자 표시), 로컬 Lease 적용, 기동 4시간 뒤 적용(토큰 재로그인). 프로비저너 Pod 를 실제로 멈춘 장애 전환은 하지 않았다 (라이브 미검증).
- 명령은 `source profiles/<프로필>/env.sh` 뒤, `--context telos-<프로필>-<CLUSTER_ID>` 로만 보낸다. 아래 예는 nhncloud(`mgmt-kr1`) 다.

## 1. 구조

```mermaid
flowchart LR
    U["운영자 (포털)"] --> A["portal-api (BFF)"]
    A -->|"TokenReview 로 호출자 확인"| P["portal-provisioner (Management)"]
    P --> L[("Lease telos-provisioner-apply")]
    O["운영자 셸: make provision"] --> L
    P --> T["도구: Keycloak, Harbor, OpenBao, 클러스터, GitHub"]
    O --> T
```

| 경로 | 신원 | 대상 클러스터 접근 | Lease 보유자 |
|---|---|---|---|
| 클러스터 안 | Pod SA projected 토큰 → OpenBao JWT `jwt-telos-<mgmt>` 역할 `telos-provisioner` | KV `platform/provisioner/clusters/<id>` 의 kubeconfig | `pod:<Pod 이름>` |
| 로컬 | `make provisioner-login` 의 래핑 secret_id(1회용) → AppRole `telos-provisioner` | 프로필 kubeconfig 의 `telos-portal/telos-provisioner` 토큰 | `local:<로그인 이름>` |

## 2. 증상

| 어디서 | 보이는 것 | 뜻 |
|---|---|---|
| 포털 운영 → 테넌트·대조 | "프로비저너에 연결하지 못했어요" (503 `PROVISIONER_UNAVAILABLE`) | BFF 가 프로비저너에 닿지 않거나, 프로비저너가 신원 확인(TokenReview)·Lease 에 닿지 않는다 |
| 팀 등록 상태 5단계 | 실패, "대조 점검에 실패했습니다 (상세는 포털 로그)" | 드라이런 호출 자체가 실패했다 |
| 저장소 연결 | "연결 마무리하기" 뒤 같은 503 토스트 | 앱 대조도 같은 프로비저너를 쓴다 |
| 포털 | "다른 대조 적용이 진행 중이에요" 가 몇 분 넘게 계속 | Lease 보유자가 갱신을 멈추지 않은 채 걸려 있다(3.3) |

## 3. 원인 확인

### 3.1 워크로드

```bash
source profiles/nhncloud/env.sh
kubectl --context telos-nhncloud-mgmt-kr1 -n app-platform-portal-provisioner get pod -o wide
kubectl --context telos-nhncloud-mgmt-kr1 -n telos-argocd get application platform-portal-provisioner-mgmt-kr1
kubectl --context telos-nhncloud-mgmt-kr1 -n app-platform-portal-provisioner logs deploy/portal-provisioner --since=15m | grep -v healthz | tail -50
```

| 로그·상태 | 원인 | 조치 |
|---|---|---|
| Pod 가 없음, `ImagePullBackOff`, 서명 검증 거부 | 배포 문제 | 이미지 digest·검증 정책(`telos-verify-portal`)을 본다. 고치는 동안 4장으로 전환 |
| 기동 중 OpenBao 로그인 실패(403) | JWT 역할·정책 조건이 어긋남(`make configure` 가 맞춘다) | `make configure PROFILE=nhncloud` 뒤 `make verify-provisioner-identity` |
| 대상 클러스터 401 | KV 의 대상 kubeconfig 토큰(30일) 만료 | `make configure` 가 다시 발급한다. `verify-provisioner-identity` 가 남은 기한 10일 미만을 FAIL 로 본다 |
| `OpenBao 토큰 갱신 실패 status=403` WARN 한 줄 뒤 정상 처리 | 유휴 동안 토큰 TTL(600초)이 지나 갱신이 거부되고 JWT 로 다시 로그인했다 | 정상. 조치 없음 |
| 요청마다 TokenReview 실패 | 프로비저너 SA 의 `tokenreviews create` 권한(Ansible 소유 ClusterRole)이 빠졌다 | `make configure`. 이 경우 BFF 호출은 503 으로 닫힌다(fail closed) |

### 3.2 BFF

portal-api 가 원격 주소를 모르면 503 `PROVISIONER_DISABLED` 다. `telos-gitops-platform` 의 `apps/portal-api/envs/<mgmt>/` 에 `TELOS_PORTAL_PROVISIONER_REMOTEURL` 이 있는지 본다.

### 3.3 Lease

```bash
kubectl --context telos-nhncloud-mgmt-kr1 -n app-platform-portal-provisioner get lease telos-provisioner-apply \
  -o jsonpath='{.spec.holderIdentity}{" "}{.spec.renewTime}{"\n"}'
```

- 보유자가 비어 있으면 잠금은 풀려 있다.
- `renewTime` 이 60초 넘게 지났으면 만료된 잠금이다. 다음 적용이 가져간다. 손으로 지우지 않는다.
- `renewTime` 이 계속 갱신되는데 적용이 끝나지 않으면(보유자가 걸림): `pod:` 면 그 Pod 를 다시 띄운다(`kubectl ... rollout restart deploy/portal-provisioner`, 놓기 전에 죽어도 1분 안에 풀린다). `local:` 이면 그 운영자의 셸을 끝낸다.

## 4. 전환: 로컬 실행

운영자 환경에 `telos-portal` 작업 사본과 JDK 25 가 있어야 한다.

```bash
cd telos-platform
source profiles/nhncloud/env.sh
make provisioner-login PROFILE=nhncloud                                   # 래핑 secret_id 는 1회용. 실행마다 다시
make provision PROFILE=nhncloud TARGET=tenants/<t>                        # 드라이런
make provisioner-login PROFILE=nhncloud
TELOS_PROVISIONER_LEASE=true make provision PROFILE=nhncloud TARGET=tenants/<t> DRY_RUN=false
```

- `TARGET` 은 `all`, `tenants/<t>`, `tenants/<t>/apps/<a>` 다. 앱 연결 마무리를 대신할 때는 `tenants/<t>/apps/<a>` 다.
- 적용에는 반드시 `TELOS_PROVISIONER_LEASE=true` 를 준다. 기본값은 `false` 다(A1 활성화 순서의 잔재, ADR 0033). 빠지면 포털이 되살아난 뒤 겹쳐 적용할 수 있다.
- 다른 실행이 Lease 를 잡고 있으면 로컬 적용도 409 로 멈추고 보유자를 보인다. 3.3 으로 간다.
- 적용 뒤 드라이런을 다시 돌려 변경 0 을 확인한다.
- 앱 대조를 대신했으면 팀에 "연결 완료" 로 바뀌었는지 포털 연결 화면에서 확인하라고 알린다.

## 5. 복귀

1. Pod Ready, Argo CD Application Synced/Healthy 를 확인한다.
2. `make provisioner-login` 뒤 `make verify-provisioner-identity PROFILE=nhncloud` 가 FAIL 0 인지 본다(클러스터 안 신원 절 포함).
3. 포털 운영 → 테넌트·대조 → **전체 점검** 이 실패 없이 끝나는지 본다. 로컬로 적용한 팀은 "바뀔 것이 없어요" 여야 한다.
4. 원인을 `docs/lessons-log.md` 에 남긴다.

## 6. 관련

- 설계: design.md §3.14.1, ADR 0033 (신원·Lease·호출자 확인), ADR 0022 (머신 신원)
- 포털 오류 코드: `telos-portal/CLAUDE.md` §5-1 (`PROVISIONER_UNAVAILABLE`, `PROVISIONER_DISABLED`, `RECONCILE_IN_PROGRESS`)
- 공개 가이드: `site/docs/operator/reconcile.md` (운영자 화면 기준, 값 없이 절차 모양만)
