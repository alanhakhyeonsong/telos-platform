# 0034. 대상 클러스터 애드온 드리프트는 managedFields 로 읽기 전용 점검하고, 복구는 사람이 플래그로 한다

- 상태: 채택 (2026-11-28 결정, 계획 `infra-solver-backup-drift` D-D1·D-D2, 구현 완료, 2026-11-28 W4 재설치에서 실측: 대조군 clean 229개, scale·label·삭제 감지, 경보 발생 07:09:53Z·해제 07:30:29Z, ADDON_RECONCILE 복구, Runbook. 실측 중 클러스터 안 `items: null` 버그와 집계 ClusterRole 오탐을 고쳤다)
- 날짜: 2026-11-28
- 관계: design.md §3.3.2 1안(대상 클러스터 애드온은 Ansible 이 helm 으로 넣고 Argo CD 는 보지 않는다)의 비용을 줄인다. §6.4 "범위 밖" 의 대상 클러스터 애드온 부분을 닫는다. ADR 0029·0030(관측 경로)을 경보·기록에 쓴다. ADR 0006·0007(도구 경계)

## 배경

- 대상 클러스터 애드온(cert-manager, Envoy Gateway·Gateway, ESO, Kyverno, 관측 수집기)은 Argo CD 가 관리하지 않아, 누가 `kubectl edit` 로 바꿔도 알림도 기록도 없다(로드맵 4.3 이월 과제, 6-1).
- 계획 초안은 "대상 클러스터 CronJob 이 읽기 전용 ServiceAccount 로 helm 릴리스 manifest 와 직접 적용 매니페스트를 `kubectl diff --server-side` 로 비교" 였다. 구현 전 확인에서 두 가지가 막혔다.
  - 서버측 dry-run 도 쓰기 요청과 같은 인가를 받는다. 읽기 전용 SA 로는 `kubectl diff --server-side` 가 돌지 않는다.
  - helm 릴리스 manifest 는 릴리스 Secret 에 있다. 읽으려면 애드온 네임스페이스 Secret 읽기 권한이 필요하고, 그 네임스페이스에는 CA 키 같은 비밀값 Secret 이 함께 있다.
- 복구 경로도 막혔다. Ansible helm 모듈은 차트 버전과 values 가 같으면 upgrade 를 건너뛴다(`kubernetes.core` 6.6.0 `helm.py`). `make configure` 를 다시 돌려도 사람이 바꾼 helm 애드온은 돌아오지 않는다.

## 결정

| 항목 | 내용 |
|---|---|
| 감지 | 대상 클러스터 CronJob `telos-drift/telos-addon-drift`(15분, Python 표준 라이브러리 스크립트 `addon-drift.py`)가 애드온 오브젝트의 **managedFields** 를 읽는다. 허용 목록 밖 관리자(`kubectl-*` 등)가 쓴 필드가 있으면 changed, status 하위 리소스는 보지 않는다. 마지막 `make configure` 가 남긴 오브젝트 목록(ConfigMap `telos-addon-drift-inventory`)에서 사라진 것은 missing |
| 범위 | 애드온 네임스페이스의 오브젝트(Secret 제외), 클러스터 범위는 helm 릴리스 네임스페이스가 애드온 네임스페이스인 것, Ansible 이 직접 적용한 이름 목록, Gateway API·Envoy Gateway CRD 그룹. 목록·허용 관리자·무시 규칙은 Git(`target_platform_addons` defaults) |
| 권한 | get·list 만. 네임스페이스 리소스는 애드온 네임스페이스 RoleBinding 으로만, Secret 권한 없음. 메타데이터만 받는다(PartialObjectMetadataList). 들어오는 연결 없음, 나가는 연결은 DNS·API 서버 포트만 |
| 기록·경보 | 결과는 Pod 로그 JSON 한 줄씩(오브젝트, 관리자, 필드 이름. 값 없음) → Alloy → Loki. Job 실패 → kube-state-metrics → mgmt Prometheus `TelosAddonDrift`: 마지막 성공이 20분(주기 15분 + 제한 5분)보다 오래됨, 한 번도 성공 못 했으면 CronJob 생성 시각 기준. 드리프트가 남아 있는 동안 계속 울리고(실행 중에도 꺼지지 않는다) 점검 오류·정지(suspend, 예약 누락)도 같은 경보다. CronJob 지표 자체가 없으면 `TelosAddonDriftCheckMissing`(30분) |
| 복구 | 자동 복구 없음. 사람이 원인을 본 뒤 `make configure ADDON_RECONCILE=true`. 이 플래그는 helm 애드온마다 같은 차트·values 로 `helm upgrade` 를 다시 실행한다(three-way merge 로 manifest 필드를 되돌림, `--force` 없음). 직접 적용 오브젝트는 평소 configure 가 되돌린다. 값이 바뀐 필드는 되돌릴 때 소유권이 helm·Ansible 로 넘어가 관리자 기록이 사라진다(2026-11-28 실측: `kubectl scale` 2 를 reconcile 이 1 로 되돌리고 기록도 사라짐, 지운 Service 도 다시 생김). **값이 이미 같은 필드와 manifest 밖 필드는 reconcile 로 기록이 지워지지 않는다**(Update 는 값이 바뀔 때만 소유권을 옮긴다). manifest 밖 필드는 사람이 같은 도구로 지우면 되고, 값이 같아진 필드는 아래 Runbook 으로 그 관리자 항목만 지운다 |
| 관리자 기록 지우기 | 관리자 기록 지우기(Runbook): 사람이 값을 원래대로 다시 넣었는데(예: `kubectl scale` 2 → 1) 그 관리자가 필드를 계속 소유해 드리프트가 남으면, 그 항목 하나만 JSON patch 로 지운다: `i=$(kubectl --context <ctx> -n <ns> get <kind> <name> -o json --show-managed-fields \| jq '[.metadata.managedFields[].manager] \| index("<관리자>")')` 로 위치를 찾고(**`--show-managed-fields` 필수**: kubectl 은 기본으로 managedFields 를 숨겨 null 이 된다), 숫자인지 확인한 뒤(`[[ "$i" =~ ^[0-9]+$ ]]`) `kubectl --context <ctx> -n <ns> patch <kind> <name> --type=json -p '[{"op":"test","path":"/metadata/managedFields/'$i'/manager","value":"<관리자>"},{"op":"remove","path":"/metadata/managedFields/'$i'"}]'`. 관리자 이름은 점검 출력의 `manager` 를 그대로 쓴다(`kubectl scale` 은 `kubectl`, 하위 리소스 scale). managedFields 를 전부 비우지 않는다(`[{}]`): helm·Ansible SSA·프로비저너 소유 기록까지 사라져 이후 적용 동작이 바뀐다. 사람이 manifest 밖 필드(라벨·주석)를 **같은 도구로 지우면** 그 관리자가 가진 필드가 없어져 API 서버가 항목을 스스로 지우므로 이 절차가 필요 없다 (2026-11-28 W4 실측: `kubectl label` 추가 → 제거로 항목 사라짐, `kubectl scale` 2 → 1 은 남아 이 절차로 지워 clean) |
| 운영 조치 예외 | `kubectl rollout restart` 의 재시작 시각 주석(`restartedAt`)만 가진 `kubectl-rollout` 항목은 무시한다(필드 단위 무시 규칙). 설정 변경이 아니고 manifest 밖 필드라 영구 경보가 되기 때문이다. 같은 관리자가 다른 필드도 바꿨으면 드리프트다 |
| 운영자 점검 | `make drift-check` 가 같은 스크립트를 운영자 kubeconfig 로 돌린다. `MODE=report` 는 관리자 이름별 개수(허용 목록 조정용) |

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| 서버측 dry-run 비교 (`kubectl diff --server-side`) | 쓰기 권한이 필요하다. 드리프트 점검 계정이 애드온 전체를 고칠 수 있게 된다 |
| 기준선 매니페스트를 ConfigMap 에 두고 live 와 부분 비교 | 누가 바꿨는지와 무관하게 값 차이를 잡는 장점이 있다. 직접 적용 오브젝트 정의를 변수로 옮기는 부트스트랩 역할 재작성이 필요하고, CRD·Secret 을 빼고도 ConfigMap 크기(1 MiB)를 관리해야 한다. 컨트롤러 기본값 때문에 무시 목록이 커진다 |
| 운영자 Mac 정기 실행 (`ansible --check`, cron) | 무인 실행이 안 된다(운영자 세션). helm 모듈 check 는 values 비교라 live 변경을 못 본다 |
| 애드온을 Argo CD 관리로 이전 (§3.3.2 2안) | 이미 기각했다. Argo CD 에 대상 클러스터 클러스터 범위 권한이 필요하다 |
| 자동 복구 (드리프트를 찾으면 바로 reconcile) | 누가 왜 바꿨는지(장애 대응 중 임시 조치일 수 있다) 보기 전에 되돌리면 장애를 키울 수 있다 |

## 결과

- 얻는 것: Secret·쓰기 권한 없이 "누가 언제 어떤 필드를 바꿨는지" 가 Loki 와 경보로 남는다. 관리자 이름이 남으므로 원인 추적이 쉽다. 같은 판정 코드를 운영자 Mac 에서도 쓴다.
- 잃는 것: 허용된 관리자 이름(helm, telos-ansible 등)으로 한 변경은 잡지 못한다. 사람이 `helm upgrade` 를 직접 돌리거나 `--field-manager` 를 흉내 내면 보이지 않는다. 이 점검은 통제가 아니라 기록이다. 값이 같아도 관리자 기록이 남으면 changed 이고, 그 기록은 reconcile 로 지워지지 않을 수 있어 Runbook 으로 지운다. 경보가 울리는 동안에는 새 드리프트가 새 알림을 만들지 않으므로(같은 경보), 원인 확인 뒤 빨리 정리한다. 허용 목록은 실제 컨트롤러 이름으로 맞춰야 하고, 처음에는 오탐이 있을 수 있다(W4 대조군에서 `MODE=report` 로 맞춘다).
- 권한의 한계: get·list 는 객체 전체를 돌려줄 수 있는 권한이다. 메타데이터만 받는 것은 클라이언트의 선택이다. 그래서 애드온 네임스페이스 ConfigMap 의 값도 읽을 수 있는 권한이다(지금은 CA 번들·설정뿐). 애드온 네임스페이스에 비밀 성격의 ConfigMap 을 두지 않는다. NetworkPolicy 는 API 서버 주소를 프로필마다 몰라 443·6443 을 모든 목적지로 연다(이미지는 digest 고정).
- 범위 밖: 프로비저너가 만드는 테넌트 오브젝트(검증 정책 `telos-verify-*`·`telos-sbom-*`, 테넌트 스토어 등)는 이 점검이 아니라 프로비저너 대조(드라이런 차이)로 본다. 그 관리자만 가진 오브젝트는 목록에서 빠진다(테넌트 삭제가 missing 이 되지 않게). Kyverno 가 스스로 만드는 웹훅 설정, Gateway API 실험 그룹 CRD 도 범위 밖이다.
- 다시 검토할 조건: 대상 클러스터 애드온을 Argo CD 가 관리하게 되면(§3.3.2 재검토) 이 점검은 Argo CD 동기화 상태로 바꾼다. 쓰기 감사가 필요하면(누가 바꿨는지를 통제로 쓰려면) API 서버 감사 로그 수집으로 바꾼다(NKS 감사 로그 제공 여부 확인 필요).
