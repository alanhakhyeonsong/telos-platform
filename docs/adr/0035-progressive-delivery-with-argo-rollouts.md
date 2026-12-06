# 0035. 점진 배포(카나리·블루그린)는 Argo Rollouts 와 Gateway API 플러그인으로 하고, 표준 앱 차트의 전략 값 하나로 고른다

- 상태: 채택 (2026-11-30 사용자 결정: Alpha 에 구축하고 포털 기능으로 제공. 계획 `docs/plans/portal-progressive-delivery/`. 구축 전이라 플랫폼·차트·포털 구현과 Alpha 실측은 계획 P1~P5)
- 갱신: 2026-12-06 포털 화면 검증에서 나온 이슈 I1~I6 수정으로 아래 결정 두 행(배포 확인, 안정 이미지 출처), 실측 17~20, 알려진 한계를 바꿨다. 계획 `docs/plans/portal-progressive-delivery-fixes/`. 이번 변경은 모두 라이브 미검증이다(단위·통합·e2e 시험만 통과, nhncloud 시나리오 재실행은 계획 P5)
- 날짜: 2026-11-30
- 관계: ADR 0009(역할과 구현체), ADR 0010(Gateway API, Envoy Gateway), ADR 0014(표준 앱 차트 계약), ADR 0029·0030(관측 경로), ADR 0034(대상 클러스터 애드온 드리프트). design.md §4.5, §8.2 "서비스 메시" 행

## 배경

- 지금 사용자 앱은 Deployment 롤링 업데이트로 배포된다(`workload.strategy`: `RollingUpdate`·`Recreate`). 새 버전의 결함은 전체 트래픽이 넘어간 뒤에 드러나고, 되돌리기는 Git revert 다(§4.4).
- 플랫폼 전제는 SaaS IDP 이고, 점진 배포는 IDP 가 흔히 제공하는 기능이다. 사용자가 포털 기능으로 제공하기로 정했다(2026-11-30).
- §8.2 는 "카나리만 필요하면 Argo Rollouts 를 먼저 검토한다"고 적어 두었고, 외부 노출을 Gateway API(HTTPRoute)로 고른 것도 메시 없이 트래픽 비율을 나누기 위한 대비였다(ADR 0010).
- Alpha 는 노드 1대지만 표준 앱 차트의 레플리카 기본값이 2라 비율 분배가 성립한다. 레플리카 1인 앱도 Gateway API 라우터가 비율을 나누므로 카나리는 동작한다(Pod 수 근사가 아니다).

## 결정

| 항목 | 내용 |
|---|---|
| 역할·구현체 | 역할 `progressive-delivery`, 구현체 `argo-rollouts`(ADR 0009). 트래픽 분배는 Argo Rollouts Gateway API 플러그인이 HTTPRoute `backendRefs` weight 를 바꿔서 한다 |
| 설치 | 대상 클러스터 애드온이다. `make configure`(Ansible)가 helm 으로 네임스페이스 `telos-argo-rollouts` 에 클러스터 범위로 넣고(기본 admin·edit·view 역할 합치기 끔, uninstall 때 CRD 유지) ADR 0034 드리프트 점검 목록에 더한다. 플러그인은 GitHub 릴리스 주소와 `sha256` 을 고정한다(바뀐 바이너리는 거부). 내부 미러는 Beta·Prod 등록 때 정한다 |
| 사용자 계약 | 기존 `workload.strategy` 문자열에 `BlueGreen`·`Canary` 를 더한다. 세부는 `workload.progressive.{preset, manualGate}` 이고 단계는 프리셋 이름으로만 받는다. 자유 입력은 받지 않는다(ADR 0014). 기존 값과 호환되므로 차트 minor 상승이다. `service` 유형만 고를 수 있다 |
| 렌더링 | `RollingUpdate`·`Recreate` 는 지금처럼 Deployment. 나머지는 Rollout. 카나리는 기존 Service(`<app>`)를 stable 로, `<app>-canary` 를 canary 로 쓴다(HTTPRoute 백엔드 이름이 바뀌지 않는다). 블루그린은 기존 Service 를 active 로, `<app>-preview` 와 미리보기 HTTPRoute `<app>-preview.<tenant>.<appsDomain>` 을 더한다(테넌트 와일드카드 리스너·인증서 안). 차트 0.6.0 부터 `route.enabled` 앱은 전략과 무관하게 `<app>-canary` Service(stable selector, 카나리일 때만 Rollouts 가 해시를 더함)와 두 backendRef HTTPRoute(`<app>` 100, `<app>-canary` 0)를 늘 만든다. 전략 전환이 HTTPRoute 를 바꾸지 않아 Rollout 이 동기화의 HTTPRoute 적용에 의존하지 않는다 (실측 16) |
| 포털이 쓰는 값 | 포털은 앱 공통 `apps/<app>/values-strategy.yaml`(포털 전용 파일)에만 쓴다. 테넌트 ApplicationSet valueFiles 순서는 차트 기본 → `values.yaml` → `values-strategy.yaml` → `envs/<id>/values.yaml` → `values-image.yaml` |
| 전환 (롤링 → 점진) | 한 번에 바꾼다. 테넌트 ApplicationSet 의 `PruneLast=true` 가 동기화 대상 전체가 Healthy 가 된 뒤 Deployment 를 지운다 (실측 7). `workloadRef` 는 쓰지 않는다 |
| 전환 (점진 → 롤링) | 두 단계로 바꾼다. 1단계는 Rollout 에서 Service 참조와 트래픽 라우팅을 뺀 과도 상태(`workload.progressive.detach: true`), 그 Application 이 Synced·Healthy 이고 Service selector 에 `rollouts-pod-template-hash` 가 없어지면 2단계로 `RollingUpdate`. 한 번에 바꾸면 Rollout Pod 가 내려간 뒤 해시 selector 가 남아 약 2초 엔드포인트가 0개다 (실측 8·9) |
| 분석 | 이번 범위 밖이다. 프리셋은 수동 정지만 둔다. 자동 판정(플랫폼 소유 `ClusterAnalysisTemplate`, 테넌트는 이름으로만 선택)은 별도 계획으로 한다 |
| 사람 승인 | 포털이 Argo CD API resource action(`resume`, `promote-full`, `abort`)을 호출한다. 호출 계정은 Keycloak 서비스 계정 `telos-portal-cd-action` 이고 Argo CD 역할은 `applications, get` 과 `applications, action/argoproj.io/Rollout/{resume,promote-full,abort}` 를 `tenant-*/*` 에만 준다(조회 계정과 분리, 플랫폼 프로젝트 제외). 상태 조회는 기존 조회 계정(`applications get`)으로 리소스 API 를 읽는다 (실측 10) |
| 권한 | `deploy:Advance`(진행·완전 승격): developer 는 Alpha·Beta, release-manager 는 모든 환경. `deploy:Abort`(중단): developer 이상 모든 대상 환경. `app:Configure`(전략 변경): developer 는 Alpha, release-manager 는 모든 환경. `deploy:Promote` 는 환경 승격(같은 digest PR) 의미로 그대로 둔다 |
| 안정 이미지 출처 | 진행 중(`stableRS` 가 현재 해시와 다름) Rollout 의 안정 버전 이미지는 Argo CD 리소스 API 가 아니라 포털 런타임 조회 SA(대상 클러스터 앱 네임스페이스 `replicasets` get)로 ReplicaSet `<rollout>-<stableRS>` 를 읽는다. 테넌트 AppProject 허용 목록에 ReplicaSet·Pod 가 없어 Argo CD 가 자식 ReplicaSet 을 트리에서 빼고 리소스 API 가 400 으로 답하기 때문이다(실측 17). 런타임 조회가 꺼졌거나 실패하면 이 값만 비우고 패널은 그대로 답한다. HTTPRoute 조회는 허용 목록 안이라 Argo CD 리소스 API 를 계속 쓴다 |
| 중단과 롤백 | `abort` 는 트래픽을 stable 로 되돌리는 조치일 뿐 롤백이 아니다. 포털은 중단 뒤 같은 화면에서 기존 롤백(`deploy:Rollback`, Git revert)을 제안하고 자동으로 revert 하지 않는다. 단일 원본 원칙(롤백은 Git revert 로만, §2.3)을 지킨다 |
| GitOps 정합 | 테넌트 ApplicationSet `templatePatch` 로 차트 0.5.0 이상 앱에만 건다. ① `ignoreDifferences`: HTTPRoute `jqPathExpressions: [.spec.rules[].backendRefs[].weight]`(없으면 selfHeal 이 플러그인 변경을 1초 만에 되돌린다). ② `syncOptions` 에 `ApplyOutOfSyncOnly=true`(없으면 무관한 변경의 동기화가 Synced 인 HTTPRoute 를 다시 적용해 weight 를 Git 값으로 덮는다). `RespectIgnoreDifferences` 는 쓰지 않는다: 무시 필드를 보존하려고 live 의 `rules[]` 배열을 통째로 가져와 Git 의 라우트 규칙 변경이 반영되지 않는다 (실측 11). 남는 한계: 카나리 정지 중 라우트 규칙 자체를 바꾸면 그 적용이 weight 를 Git 값으로 되돌린다(실측 12). 포털이 Rollout 비율과 HTTPRoute weight 불일치로 알린다. 차트는 HTTPRoute 의 API 서버 기본값(`parentRefs` group·kind, `backendRefs` group·kind·weight)을 모두 적어 Git 과 live 가 weight 외에는 같게 하고, 0.6.0 부터 backendRef 구성도 전략과 무관하게 같게 둔다(실측 16). Service selector 해시 라벨은 예외가 필요 없다 (실측 5) |
| 배포 확인 | 포털 배포 기록 상태는 늘리지 않는다. 일시정지(Argo CD health Suspended)와 진행 중(Progressing)은 기존 "진행 중", 중단(Degraded)은 `DEGRADED` 로 기존 상태 기계에서 떨어진다. 배포 기록은 (커밋, 빌드 번호) 단위라 같은 커밋 재빌드도 다른 행이다(실측 19). 배포 기록 상세에 Rollout 상태(비율 단계, 비율, 미리보기 주소)를 붙인다. 카나리 단계는 pause 를 뺀 비율 단계로 보인다(`weightSteps`, `currentWeightStep`, 실측 20). Rollout 의 비율과 HTTPRoute weight 가 다르면 경고하되(`trafficMismatch`), `PAUSED` 는 정지한 지, `PROGRESSING` 은 Progressing 조건이 바뀐 지 30초가 지난 뒤에만 판정한다(실측 18) |
| 정책 | AppProject `tenant-<tenant>` 의 kind 허용 목록에 `argoproj.io/Rollout` 만 더하고, Argo CD 배포 계정 ClusterRole 에 rollouts 쓰기와 `rollouts/status` patch(리소스 액션용, 실측 13)를 더한다. AnalysisTemplate·AnalysisRun 은 허용하지 않는다. Kyverno 규칙은 Pod 기준 매칭인지 점검한다 |

## 실측 (2026-11-30, nhncloud)

Argo CD v3.6.1(클라이언트측 diff 기본값), Argo Rollouts v1.10.2(차트 2.43.12, `--namespaced`), Gateway API 플러그인 v0.18.0. 시험은 mgmt-kr1 임시 네임스페이스 `telos-verify-rollouts` 와 telos-gitops 임시 브랜치로 했고, 끝난 뒤 CRD·네임스페이스·브랜치를 모두 지웠다. alpha-kr1 이 아니라 mgmt-kr1 에서 한 이유는 Argo CD 의 alpha-kr1 등록이 앱 네임스페이스로 한정돼 있기 때문이다. diff·동기화 판정은 Argo CD 컨트롤러가 하므로 대상 클러스터와 무관하다.

| # | 조건 | 결과 |
|---|---|---|
| 1 | 예외 없음, canary 30% 단계 | 플러그인이 weight 를 70/30 으로 바꾸고 1초 뒤 selfHeal 이 100/0 으로 되돌렸다(관리자 `argocd-controller`). 플러그인은 일시정지 중 다시 patch 하지 않고 "Desired weight 30 verified" 를 남겼다. Rollout 은 30% 라고 보지만 실제 트래픽은 0% 다 |
| 2 | ①만 | 새 canary 는 70/30 을 유지하고 Synced 다. 일시정지 중 무관한 Git 변경으로 동기화가 일어나자 HTTPRoute 를 Git 값으로 다시 적용해 100/0 이 됐는데 상태는 Synced 였다 |
| 3 | ①+`RespectIgnoreDifferences` | 동기화가 live weight 를 보존하지만, live 의 기본값(`group`, `kind`, `matches`)까지 last-applied 에 들어가 Git 매니페스트와 계속 달라졌다. HTTPRoute 가 OutOfSync 로 남고 자동 동기화가 "unchanged" 적용을 되풀이했다 |
| 4 | ①+`RespectIgnoreDifferences`+HTTPRoute 기본값 명시 | Synced. 일시정지 중 무관한 동기화에도 70/30 유지. 다만 이 조합은 Git 의 라우트 규칙 변경을 막는다(실측 11) |
| 5 | blueGreen selector 해시 | preview 전환·승격 뒤에도 Service 는 Synced, 되돌림 없음 (클라이언트측 3방향 diff 가 Git 에 없는 map 키를 무시한다) |
| 6 | 승격·중단 | `status.pauseConditions` 제거(Argo CD `resume` 액션과 같은 변경)로 canary 100/0·stable selector 새 해시, blueGreen active 전환. `status.abort` 로 100/0 복귀, Rollout `Degraded`, Application `Synced/Degraded` |
| 7 | Deployment → Rollout 한 번에 (`PruneLast=true`, 레플리카 2, 0.1초 간격 요청) | 요청 실패 0. Rollout Healthy 와 Service selector 해시 주입 뒤 Deployment 가 지워졌다. `PruneLast` 는 동기화 대상 전체가 Healthy 가 되기를 기다린다: Gateway 에 붙지 않은 HTTPRoute 가 있으면 "waiting for healthy state of HTTPRoute" 로 Deployment 정리가 멈춘다(실제 앱 라우트는 Gateway 에 붙는다) |
| 8 | Rollout → Deployment 한 번에 | 약 2초 동안 요청 4건 실패(연결 실패). Rollout 이 지워져 Pod 가 내려간 뒤 컨트롤러가 Service 의 해시 selector 를 거두기까지 엔드포인트가 0개였다 |
| 9 | Rollout → Service 참조 제거 → Deployment (두 단계) | 요청 실패 0. 1단계 동기화 직후 컨트롤러가 해시 selector 를 거뒀고, 2단계에서 Deployment Pod 가 바로 엔드포인트에 들어갔다 |
| 10 | 포털 조회 계정(`telos-portal-cd-read`)으로 Argo CD API | 앱 조회, 리소스 live manifest(`/resource`), resource-tree, 액션 목록 조회 200. 액션 실행 403(`permission denied`). 토큰 없음 401 |
| 11 | ①+`RespectIgnoreDifferences`, 카나리 정지 중 Git 에서 HTTPRoute timeout 30s → 45s | **반영되지 않았다.** live 는 30s, last-applied 도 30s, Application 은 OutOfSync 로 남고 동기화는 Succeeded 를 되풀이했다. 무시 필드를 보존하려고 live 의 배열(`rules[]`)을 통째로 가져오기 때문이다(실측 3 에서 기본값이 따라 들어온 것과 같은 원인). 라우트 경로·timeout 변경, 롤링 → 카나리 전환 때 canary backendRef 추가가 모두 막힌다 |
| 12 | ①+`ApplyOutOfSyncOnly` (Respect 없음) | 옵션을 바꾸자 밀려 있던 timeout 45s 가 반영됐다. 새 카나리 30% 정지 중 무관한 변경(다른 Service 주석)의 동기화 뒤에도 70/30 유지. 정지 중 라우트 timeout 을 60s 로 바꾸자 반영되고 weight 는 Git 값 100/0 으로 돌아갔다(Rollout 은 30% 로 봄). 플러그인은 차트 ClusterRole 과 같은 HTTPRoute `update` 권한(patch 없음)으로 weight 를 바꿨다 |
| 13 | 포털 액션 계정으로 실제 Rollout 에 promote-full (alpha-kr1, verify-progressive 첫 실행) | **403.** Argo CD 리소스 액션은 Rollout `status` 하위 리소스를 patch 하는데 대상 클러스터 배포 계정에 `rollouts/status` 가 없었다. ClusterRole 에 `rollouts/status`(update, patch)를 더해 해결. 배포 계정 권한은 `rollouts` 와 `rollouts/status` 두 줄이다 |
| 14 | 블루그린 → 롤링(두 단계) 뒤 롤링 → 카나리 한 번에 (alpha-kr1, verify-progressive, 3회 중 1회. 원인 확정, 0.6.0 으로 해소: 실측 16) | **동기화가 멈췄다.** 카나리 커밋 직후 Application 이 새 리비전에서 Synced/Healthy 로 보고됐고(클러스터는 아직 롤링, 이전 manifest 로 비교한 결과가 남음), 자동 동기화는 새 객체(Rollout, `<app>-canary` Service)만 적용하고 HTTPRoute 는 건너뛰었다(`ApplyOutOfSyncOnly`). Rollout 은 canary backendRef 가 없어 Healthy 가 못 되고 동기화는 그 health 를 기다렸다. 동기화 종료 뒤 새 동기화가 HTTPRoute 를 적용하자 20% 정지까지 정상. 같은 경로 재현 2회는 통과해 원인(manifest 캐시 또는 diff 캐시 경합)은 확정하지 못했다. 예방은 커밋 직후 hard refresh, 감지는 포털 경고, 복구는 design.md §4.5 Runbook |
| 15 | 포털 브라우저 시험 (alpha-kr1, developer 계정, `team-sample/sample-app`) | 롤링 → 블루그린(미리보기 주소만 새 버전, 전환 중 요청 222건 실패 0) → 카나리(멈춤 없이 20% 정지, 실제 트래픽 20/100 = HTTPRoute weight, 다음 단계 50%) → 중단(100/0 안정, Rollout Degraded, Application Synced/Degraded, Git 되돌리기 안내) → Git 되돌리기(롤백 확인 창) → 끝까지 진행(206건 실패 0) → 롤링 두 단계 자동(2단계 약 36초 뒤, 193건 실패 0, selector 해시 없음). **시험 중 고친 것**: Argo CD 는 desired 에만 있고 live 에 아직 없는 리소스를 404 가 아니라 400(`... not found as part of application ...`)으로 답하는데, 포털이 이를 오류로 처리해 설정 탭·패널이 "gitops-cd 호출에 실패했습니다 (HTTP 400)" 를 보였다(telos-portal #16 에서 없음으로 처리). **알려진 동작**: 카나리(`manualGate`)에서 Git 되돌리기 커밋도 카나리 단계를 거쳐 20% 에서 멈춘다. 사용자가 "끝까지 진행" 을 눌러야 끝난다(블루그린은 전환 대기). **알려진 한계**: 배포 기록 키가 커밋이라 같은 커밋 재빌드는 기록이 섞인다(design.md §4.5) |
| 16 | 실측 14 원인 조사 (alpha-kr1, Loki 의 Argo CD 컨트롤러 로그, 짧은 재현 8회 중 0회·전체 시나리오 3회 중 2회 멈춤) | **원인 확정.** 차트 0.5.0 앱(multi-source: OCI 차트 + Git `$values` + 추가 Git 소스, `PruneLast`·`ApplyOutOfSyncOnly`, HTTPRoute weight 무시). ① 롤링 → 카나리 커밋(리비전 N) 직후 컨트롤러가 N 을 비교하면서 차트 소스 manifest 캐시 키를 N-1 의 것(`0.5.0\|1964556006`)으로 써서 이전 롤링 manifest 로 비교했고, Application 이 N 에서 Synced 로 보고됐다. ② 몇 초 뒤 hard refresh 로 차트가 새 키(`0.5.0\|2016856946`)로 다시 렌더링(카나리)됐고 같은 리비전 N 에서 자동 동기화가 시작됐다. live 가 바뀌지 않은 HTTPRoute 는 이전 비교의 diff 를 재사용해 `ApplyOutOfSyncOnly` 가 새 객체(Rollout, `<app>-canary` Service)만 적용하고 HTTPRoute(backendRef 하나)를 건너뛰었다. ③ 카나리 Rollout 은 `<app>-canary` backendRef 없이 weight 를 못 바꿔(`TrafficRoutingError: backendRef was not found in httpRoute`) Healthy 가 못 되고, 동기화는 그 health 를 끝없이 기다렸다. ①② 는 Argo CD 내부 동작이라 ③(HTTPRoute ↔ Rollout 의존)을 없앴다: 표준 앱 차트 0.6.0 이 HTTPRoute 를 전략과 무관하게 같은 모양(두 backendRef, 100/0)으로 둔다. 0.6.0 에서도 ①로 새 커밋 반영이 다음 refresh 까지 늦어질 수는 있지만 멈추지는 않는다. 2026-11-30 실측: 샘플 앱 0.5.0 → 0.6.0 갱신 중 요청 318건 실패 0, `make verify-progressive` 전체 2회 PASS 90 FAIL 0(카나리 전환 멈춤 0, 롤링·detach 뒤 HTTPRoute 두 backendRef 유지, 롤링 복귀 뒤 `<app>-canary` selector 해시는 Rollouts 가 거둠) |
| 17 | 안정 버전 이미지가 `-` (2026-12-06 화면 검증, alpha-kr1, `team-sample/sample-app`, 카나리 정지·블루그린 미리보기·중단 모두. 실측 15 의 "블루그린 안정 버전 `-`" 와 같은 원인) | **원인 확정.** Argo CD v3.6.1 의 리소스 조회가 400 `ReplicaSet apps sample-app-<hash> not found as part of application` 으로 답했다. 테넌트 AppProject `namespaceResourceWhitelist`(11종)에 ReplicaSet·Pod 가 없어 Argo CD 가 자식 ReplicaSet 을 리소스 트리에서 빼기 때문이다(redis 캐시 resource-tree 에도 Service·ServiceAccount·Rollout·HTTPRoute 만 있다). 그래서 resource-tree 로도 못 읽는다. 기존 코드는 403·404·"not part of application" 400 을 모두 null 로 삼켜 원인이 숨었다. 수정: 포털 런타임 조회 SA 로 ReplicaSet 을 읽는다(이미 있는 `replicasets` get 권한). AppProject 허용 목록에 ReplicaSet 을 더하는 안은 테넌트가 Git 으로 ReplicaSet 을 직접 배포할 수 있게 허용 범위가 넓어져서 채택하지 않았다. 수정은 라이브 미검증 |
| 18 | 카나리 "다음 단계" 직후 "포털이 읽은 비율(20%)과 실제 라우트 비율(50%)이 달라요" 경고 (2026-12-06 화면 검증, 20 → 50%) | **오탐.** 판정이 한 번의 조회에서 Rollout `status.canary.weights` 와 HTTPRoute weight 가 다르면 참이었다. 액션 직후 컨트롤러가 라우트와 status 를 차례로 바꾸고 Argo CD 캐시도 늦어 몇 초 다르다. 실측 함정 1·2(라우트가 Git 값으로 돌아감)를 잡으려는 목적은 유지하면서 판정을 지속 시간으로 좁혔다: `PAUSED` 는 `pausedSince` 부터, `PROGRESSING` 은 Progressing 조건 `lastUpdateTime` 부터 30초 뒤에만 켠다. PROGRESSING 도 보는 것은 리뷰에서 나왔다(라우트를 못 바꾸고 진행 중에 멈추면 정지 기준만으로는 영영 경고하지 않는다). 기준 시각은 클러스터 시각이고 판정 시각은 포털 시계라 시계 차이만큼 어긋날 수 있다. 수정은 라이브 미검증 |
| 19 | 같은 커밋 재빌드가 한 기록에 합쳐졌다 (2026-12-06 화면 검증, 카나리 빌드 #15 20% 정지가 "배포됨", 블루그린 미리보기(#16)·중단(#17) 중에도 "지금 배포된 버전 #17 정상"(실제 운영 #16), 중단 뒤 "Git 도 되돌리기" 대상이 빌드 #12 인 7812150) | **원인 확정(실측 15 "알려진 한계"의 추정을 코드 대조로 확인).** 기록 키가 `(tenant, app, environment, commit_sha)` 라 재빌드가 같은 행의 빌드·이미지를 덮어쓰고, 상태는 앞으로만 가서 이미 `DEPLOYED` 인 행이 새 빌드에서도 `DEPLOYED` 였다. 롤백 플래너의 "Git 이 앞섬" 규칙도 별도 행이 없어 걸리지 않고 다른 커밋의 가장 최근 `DEPLOYED` 를 골랐다. 수정: 키를 `(commit, build_number)` 로(Flyway V6, `UNIQUE NULLS NOT DISTINCT`, 빌드 번호 없는 기록은 커밋당 하나). 동기화는 값 파일 `trace.buildId` 끝 번호로 행을 고르고 못 읽으면 그 커밋의 가장 새 빌드 행에 붙인다. 롤백 요청·응답에 `targetBuildNumber`, 상세는 `?build=`. V6 이전에 합쳐진 행은 고치지 않는다. 수정은 라이브 미검증 |
| 20 | 단계 표시 "2/4"·"4/4" 와 전략 변경 뒤 "지금 전략" 이 이전 값 (2026-12-06 화면 검증, 실측 15 의 저장 직후 설정 탭과 같은 원인) | ① `totalSteps` 가 pause 를 포함한 `steps` 개수라 20% 정지가 2/4, 50% 정지가 4/4 로 보여 100% 가 남았는데 마지막 단계처럼 보였다. 차트 0.6.0 카나리 표준 프리셋은 setWeight 20, pause, setWeight 50, pause 이고 100% 는 암묵이다. 수정: 포털 BE 가 setWeight 만 세어 `weightSteps` `[20, 50, 100]` 과 `currentWeightStep` 을 내리고 화면은 "20% 단계 (1/3)" 로 보인다. ② 전략 변경 커밋 뒤 한 번만 무효화해 Argo CD 동기화 전 값을 읽었고, 롤링·Healthy 면 폴링도 멈췄다. 수정: 목표 전략이 보일 때까지 5초 간격으로 다시 읽는다(상한 3분, 넘으면 Argo CD 동기화 대기 안내, 그동안 선택은 목표 전략). 둘 다 라이브 미검증 |
| 21 | 점진 → 롤링 1단계(detach) 때 정리 지연 중인 다른 리비전 Pod 가 운영 Service 에 들어감 (2026-12-06, `make verify-progressive`, 실행 `20261206191146` 의 Canary → 롤링 구간 응답 없음 연속 2건으로 의심, 재현 시나리오 `TELOS_PROGRESSIVE_SCENARIO=abort-detach` 실행 `20261206205248`) | **누수 확정, 응답 없음과의 인과는 미확정.** detach 는 Service selector 에서 `rollouts-pod-template-hash` 를 뺀다. 그 순간 Ready 인 중단 카나리 ReplicaSet(abort 뒤 기본 30초 정리 지연)이나 승격 직후 블루그린 이전 active ReplicaSet(`scaleDownDelaySeconds: 30`)의 Pod 가 앱 라벨이 같아 운영 Service 에 들어간다. 재현: 중단 확인 2초 뒤 되돌리기 + detach 를 한 커밋으로 반영하자 운영 Service 엔드포인트(1초 간격 기록)에 r3 Pod 가 한 번(약 2초) 들어왔다. 그 창의 요청 6건 안팎은 모두 stable 이 응답했고 응답 없음은 0건이었다. 블루그린 경로는 같은 구조이나 재현하지 않았다. 대응: 포털이 detach 전에 Rollout 소유 ReplicaSet 중 stableRS 밖이 `replicas > 0` 이면 409 `ROLLOUT_SCALE_DOWN_PENDING` 으로 거부한다(런타임 조회 SA 로 읽는다, 실측 17). Git 을 직접 고치는 경로는 막지 못한다. 검증 스크립트 `all` 시나리오도 같은 조건을 기다린 뒤 detach 한다(실행 `20261206211149`, 94/0: Canary·BlueGreen detach 구간 운영 Service 엔드포인트는 stable Pod 뿐, Canary → 롤링 224건 중 응답 없음 1건은 엔드포인트가 stable 뿐인 창에서 났다. 단발 응답 없음은 누수와 무관한 경로에서도 난다). 포털 수정은 라이브 미검증. 후속 확인: 포털에서 중단 뒤 Git 을 되돌리지 않고 롤링으로 바꾸면 중단한 새 버전이 롤링으로 다시 나간다(Git 에 새 이미지가 남음), 의도한 동작인지 미결정 |

남은 미검증이던 포털 액션 계정의 resource action 경로, 일시정지 중 Application health `Suspended`, Envoy Gateway 의 실제 트래픽 분배는 alpha-kr1 에서 확인했다(`make verify-progressive` PASS 87·FAIL 0, 실측 13~15). Rollout 이 만든 Pod 는 alpha-kr1 의 이미지 출처·Kyverno 정책 아래에서 기동해 응답했다. 남은 미검증은 Beta·Prod 의 PR 경로와 쿼터 부족 경고의 실제 표시다. 2026-12-06 화면 검증 수정(실측 17~20)은 같은 시나리오(카나리 재빌드, 블루그린 전환, 중단, Git 되돌리기 기본 대상, 전략 변경 반영)를 nhncloud 에서 다시 실행해 확인한다(계획 P5, 라이브 미검증).

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| Flagger (Gateway API) | Deployment 를 유지해 차트 변경이 적다. 대신 `-primary` Deployment 를 복제해 Argo CD 가 보는 상태와 실제 트래픽 대상이 어긋나고, 포털이 쓸 Argo CD resource action 이 없다 |
| Git 커밋으로 weight 조정 (컨트롤러 없음) | 새 구성요소가 없고 완전히 GitOps 다. 앱마다 Deployment 두 벌이 필요하고 자동 중단이 없으며, 단계마다 커밋이 쌓인다 |
| Istio ambient + Rollouts | 헤더 기반 라우팅과 mTLS 를 함께 얻는다. 메시 도입 조건(§8.2)이 아직 없다. 메시를 도입하면 트래픽 라우터만 바꾸고 차트 계약은 유지한다 |
| 레플리카 수 기반 카나리 (트래픽 라우터 없음) | 플러그인과 diff 예외가 필요 없다. 비율이 Pod 수로만 근사된다 |
| `workload.strategy` 를 객체(`kind`)로 바꾸기 | 기존 앱 값이 깨져 major 상승이 필요하다 |
| `workloadRef` 로 Deployment 넘겨받기 | 차트가 두 벌 상태를 오래 갖는다. `PruneLast` 로 공백 없이 바뀌었다(실측 7) |
| `RespectIgnoreDifferences` 로 동기화 때 weight 보존 | 배열을 live 로 통째로 가져와 Git 의 라우트 규칙 변경이 반영되지 않는다(실측 11) |
| 안정 이미지를 Argo CD resource-tree 로 읽기 | 테넌트 AppProject 허용 목록 밖의 ReplicaSet·Pod 는 트리에도 없다(실측 17) |
| AppProject 허용 목록에 ReplicaSet 추가 | 테넌트가 Git 으로 ReplicaSet 을 직접 배포할 수 있게 허용 범위가 넓어진다 |
| 배포 기록 키를 이미지 digest 로 | 빌드 이벤트 없이 연 기록을 처리하기 어렵고 재빌드가 재현 가능하면 digest 가 같을 수 있다. 빌드 번호는 이미 이벤트·값 파일(`trace.buildId`)에 있다 |
| 트래픽 불일치를 FE 에서만 억제 | BE 판정과 화면이 어긋난다. 두 번 연속 조회 일치 요구는 상태 저장이 필요하다 |
| 배포 기록 상태 추가(PROGRESSING·PAUSED·ABORTED) | 기존 상태 기계로 맞게 떨어지고, 상태를 늘리면 저장소 스키마·필터·화면을 모두 바꿔야 한다 |
| 포털이 사람이 고치는 `values.yaml` 수정 | YAML 주석·서식을 깨고 사람 변경과 충돌한다 |
| 중단과 함께 자동 revert | Alpha 롤백은 즉시 커밋이라 실수 영향이 크다 |
| 테넌트가 AnalysisTemplate 을 직접 작성 | 임의 PromQL·Job 실행 통로가 되어 ADR 0014 의 원시 매니페스트 금지와 충돌한다 |

## 결과

- 얻는 것: 새 버전을 일부 트래픽이나 미리보기 주소에서 먼저 확인하고, 문제가 보이면 포털에서 바로 stable 로 돌린다. 사용자는 값 하나만 고르고, 진행과 중단은 포털에서 한다. 포털에 클러스터 자격 증명이 새로 생기지 않는다.
- 잃는 것: 대상 클러스터 애드온이 하나 늘고, 차트·AppProject·ApplicationSet·Argo CD RBAC·포털을 함께 고쳐야 한다. 블루그린은 전환하는 동안 Pod 가 두 배라 ResourceQuota 여유가 필요하다. Rollouts 컨트롤러가 HTTPRoute weight 와 Service selector 를 바꾸므로 Git 과 클러스터가 일부 필드에서 의도적으로 다르다. `ApplyOutOfSyncOnly` 는 Application 전체 옵션이라 0.5.0 이상 앱은 동기화 때 OutOfSync 리소스만 적용한다. 카나리 정지 중 라우트 규칙을 바꾸면 비율이 Git 값으로 돌아간다. 점진 → 롤링 전환은 두 커밋이 필요하다. 0.6.0 부터 라우트를 쓰는 앱은 롤링이어도 `<app>-canary` Service 와 weight 0 backendRef 를 갖는다(트래픽 없음, 카나리 → 롤링 뒤 selector 해시가 남으면 엔드포인트도 없다). Git 되돌리기 커밋도 지금 전략의 단계를 거쳐 사람이 끝까지 진행·전환해야 끝난다(실측 15).
- 알려진 한계 (2026-11-30 기록, 2026-12-06 수정, 라이브 미검증): 배포 기록 키가 커밋이라 같은 커밋 재빌드가 섞이던 것, 안정 버전 `-`, 저장 직후 설정 탭 선택이 이전 전략으로 보이던 것은 실측 17~20 으로 고쳤다. 남는 것은 V6 이전에 합쳐진 과거 기록(복원 근거가 없어 고치지 않음), 옛 FE 와 새 BE 조합에서 상세가 그 커밋의 가장 새 빌드를 보이는 것(배포 순서: BE 먼저 그 직후 FE), 관측 배포 전후 비교 기준이 커밋의 가장 이른 배포 시각이라 재빌드 비교 시점이 어긋나는 것(백로그 §6.9 후속)이다. 안정 이미지 조회는 네임스페이스를 `app-<tenant>-<app>` 규칙으로 조립하고(예외 네임스페이스 앱은 `-`), 런타임 조회 브리지는 `KubernetesClientException` 만 감싼다(백로그 §6.9 후속).
- 다시 검토할 조건: 서비스 메시를 도입할 때(트래픽 라우터 교체), Argo CD 를 서버측 diff 로 바꿀 때(무시 설정을 다시 시험한다), Argo CD 를 다른 GitOps 도구로 바꿀 때(Flagger 재검토), Gateway API 표준에 점진 배포 기능이 들어올 때.
