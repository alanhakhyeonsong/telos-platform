# 0031. TRN 의 환경 부분은 논리 환경 (CLUSTER_ID 와 분리)

- 상태: 채택
- 날짜: 2026-11-27

## 배경

- 리소스 이름(TRN)은 `trn:telos:<CLUSTER_ID>:<team>:<type>/<name>` 이고, 클러스터 부분은 인벤토리의 `CLUSTER_ID` 를 그대로 쓴다(design.md §3.13.4, [제안]).
- `CLUSTER_ID` 는 물리 식별자다. 클러스터를 다시 만들면 새 ID 를 받고, 프로필마다 다르다(§3.3.1). 로컬 프로필은 `mgmt`, `alpha` 이고, nhncloud 는 GitOps `clusters/<CLUSTER_ID>/` 충돌을 피하려고 `mgmt-kr1`, `alpha-kr1` 이다(ADR 0024).
- IAM 정책(`telos-gitops/iam/roles/`)과 설계서 화면 표(§3.13.5)는 처음부터 `mgmt`, `alpha`, `beta`, `prod` 로 썼다. 로컬에서는 `CLUSTER_ID` 와 이름이 같아 차이가 드러나지 않았다.
- nhncloud 로 옮긴 뒤 포털이 TRN 을 `mgmt-kr1`, `alpha-kr1` 로 만들면서 정책과 어긋났다(2026-11-27 확인).
  - developer 의 alpha 롤백(`trn:telos:alpha:*:app/*`)이 alpha-kr1 사용자 앱에 맞지 않는다.
  - team-admin 의 `repo:Connect`(`trn:telos:mgmt:*:app/*`)가 `trn:telos:mgmt-kr1:...` 에 맞지 않는다.
  - mgmt 롤백 정책을 더하려면 `mgmt-kr1` 리터럴을 써야 하고, 리전을 늘리거나 클러스터를 다시 만들 때마다 정책을 고쳐야 한다.
- 정책이 말하려는 것은 "어느 단계(관리, 개발, 검증, 운영)에서 무엇을 할 수 있는가"다. 어느 물리 클러스터인가는 아니다.

## 결정

1. **TRN 의 환경 부분은 논리 환경이다.** `trn:telos:<논리 환경>:<team>:<type>/<name>`. 논리 환경은 고정 어휘 `mgmt`, `alpha`, `beta`, `prod` 다.
2. **원본은 프로필 인벤토리의 새 필드 `stage` 다.** 클러스터마다 필수로 적는다. management 클러스터는 `mgmt`, 대상 클러스터는 `alpha`·`beta`·`prod` 중 하나다. `CLUSTER_ID` 나 컨텍스트 이름에서 유추하지 않는다(§3.3.1 원칙과 같다).
   - 기존 `environment`(development, none)는 그대로 둔다. Argo CD 클러스터 Secret 라벨 `telos.io/environment` 와 클러스터 식별 ConfigMap 이 쓰고, 뜻(환경 등급)이 다르다.
   - 한 논리 환경에 클러스터가 여럿일 수 있다(예: `alpha-kr1`, `alpha-kr2` 가 모두 `alpha`).
3. **`CLUSTER_ID` 는 물리 식별에만 쓴다.** 배포 기록 `environment` 칼럼, 포털 API 경로 `environments/{environment}`, 관측 `cluster` 라벨, kubeconfig 컨텍스트, 배포 태그, GitOps `clusters/<CLUSTER_ID>/` 는 바뀌지 않는다.
4. **포털이 TRN 을 만들 때만 바꾼다.** 포털 설정 `telos.portal.environments`(`CLUSTER_ID` → 논리 환경)로 받는다. nhncloud `{mgmt-kr1: mgmt, alpha-kr1: alpha}`, local `{mgmt: mgmt, alpha: alpha}`. 대응표에 없는 클러스터는 TRN 을 만들지 않고 `ENVIRONMENT_NOT_FOUND` 다.
   - TRN 조합은 포털 안 한 곳에서 한다. FE 는 TRN 을 직접 조합하지 않고 API 가 준 값(리소스 TRN 또는 논리 환경)을 쓴다.
   - 포털 설정 대응표와 인벤토리 `stage` 가 같은지 `make lint` 가 대조한다(두 원본이 어긋나는 것을 막는다).
5. **정책은 논리 환경 어휘와 `*` 만 쓴다.** 포털 정책 적재는 환경 부분이 어휘 밖(`alpha-kr1` 등)이면 그 정책 문서를 거부한다(적재 실패 규칙: 이전 정책 유지, 처음이면 fail closed). 클러스터 ID 를 정책에 다시 쓰는 회귀를 막는다.

## 검토한 대안

| 대안 | 내용 | 판정 |
|---|---|---|
| 정책에 `CLUSTER_ID` 리터럴 추가 | `trn:telos:mgmt-kr1:*:app/*` 등을 역할 정책에 더한다 | 기각. 프로필·리전·재생성마다 정책을 고쳐야 하고, local 과 nhncloud 정책이 갈라진다 |
| 환경 등급(`environment`) 사용 | TRN 을 `trn:telos:development:...` 로 | 기각. 기존 정책·설계서 어휘(`alpha`, `prod`)를 모두 바꿔야 하고, management 가 `none` 이라 TRN 으로 쓰기 어렵다 |
| `environment` 값 체계를 alpha·mgmt 로 바꾸기 | 새 필드 없이 기존 필드 의미를 바꾼다 | 기각. Argo CD 라벨 `telos.io/environment` 와 식별 ConfigMap 의 뜻이 바뀌고, 식별 ConfigMap 은 이미 있는 클러스터에서 다시 쓰지 않는다 |
| `CLUSTER_ID` 에서 유추 | `-kr1` 같은 접미사를 떼어 낸다 | 기각. §3.3.1 "유추하지 않는다" 원칙, 이름 규칙이 바뀌면 조용히 깨진다 |

## 결과

- 얻는 것:
  - 정책이 프로필·리전·클러스터 재생성에 묶이지 않는다. local 과 nhncloud 가 같은 정책을 쓴다.
  - nhncloud 의 alpha 롤백, `repo:Connect`, mgmt 롤백 판정이 정책 수정 없이(또는 논리 환경 리터럴 추가만으로) 맞는다(백로그 6.1 해소).
- 잃는 것, 비용:
  - 클러스터 하나만 골라 권한을 주는 표현이 없다(같은 논리 환경의 클러스터는 같은 권한).
  - 감사 기록에 이전 TRN(`mgmt-kr1`)과 새 TRN(`mgmt`)이 섞인다. 감사 조회(백로그 6.6)는 둘을 함께 찾는다.
  - 인벤토리 필드 하나, 포털 설정 대응표 하나, lint 대조 하나가 는다.
- 다시 검토할 조건:
  - 같은 논리 환경의 클러스터마다 다른 권한이 필요해질 때(예: 리전별 운영 담당 분리). 그때 TRN 에 클러스터 한정자를 더하는 형식을 검토한다.
  - 논리 환경 어휘가 넷을 넘을 때(예: 고객별 격리 환경).
