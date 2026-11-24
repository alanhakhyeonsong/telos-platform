# 로컬 환경 프로필: 24 GB Mac + k3d

## 목적

설계서 [§3.9](../design.md)의 7 VM 구성(RAM 29 GB 할당, 호스트 48~64 GB)이 들어가지 않는 24 GB Mac에서, 토폴로지를 줄여 설계 1~4단계를 검증한다. 선택 근거는 [ADR 0001](../adr/0001-local-lab-on-k3d.md), Harbor 배치는 [ADR 0011](../adr/0011-registry-placement-and-tenant-pull-secrets.md)(ADR 0003 대체), 노출은 [ADR 0010](../adr/0010-gateway-api-with-envoy-gateway.md). 브라우저·터미널 접속 방법은 [접속 가이드](../guides/local-access.md).

## 호스트 실측 (2026-11-16)

| 항목 | 값 |
|---|---|
| Mac | Apple M5 Pro 15코어, RAM 24 GB, arm64 |
| Docker Desktop | 29.9.3, Apple Virtualization Framework, cgroup v2 |
| Docker 할당 | CPU 10, 메모리 약 13.7 GiB (설정 14,386 MiB), swap 4 GB |
| Docker 디스크 | 910 GB 중 82.6 GB 사용 |
| amd64 에뮬레이션 | 동작 (`docker run --platform linux/amd64 ... uname -m` → `x86_64`) |
| user namespace | 사용 가능 (`max_user_namespaces=31877`) |
| 내장 Kubernetes | 꺼짐 |
| 호스트 5000 포트 | macOS AirPlay 수신기 사용 중 |
| 기본 kubeconfig | 사내 클러스터 컨텍스트 포함. Telos 는 `$HOME/.telos/local/kubeconfig` 로 격리 |

## 토폴로지

```mermaid
flowchart LR
    subgraph net ["Docker 네트워크 telos-local"]
        subgraph mgmt ["k3d-mgmt"]
            MS["server-0<br/>제어 평면"]
            MA0["agent-0<br/>workload=platform<br/>Argo CD, Jenkins, Harbor, Envoy Gateway"]
            MA1["agent-1<br/>workload=ci-build<br/>taint dedicated=ci-build"]
        end
        subgraph alpha ["k3d-alpha"]
            AS["server-0<br/>제어 평면 겸 워커"]
        end
        Edge["엣지 프록시 telos-local-edge<br/>172.30.255.250, SNI 라우팅"]
    end
    Mac["Mac 브라우저·curl<br/>127.0.0.1:443"] --> Edge
    Edge -->|"*.ops, harbor (:8443)"| MA0
    Edge -->|"*.apps (:443)"| AS
    MS -.->|"Argo CD → https://k3d-alpha-server-0:6443"| AS
    MA1 -->|"push (테넌트 ci-push robot)"| Edge
    AS -->|"pull (테넌트 pull robot, imagePullSecret)"| Edge
```

- 엣지 IP(`172.30.255.250`)는 고정이고 노드 IP 는 아니다. 노드 IP 는 Docker 가 컨테이너 기동 순서대로 배정한다(k3d tools 컨테이너 포함). 엣지는 노드 이름을 10초마다 다시 해석하고, `make start` 는 노드가 뜬 뒤 엣지를 재시작한다.
- 노드는 `harbor.telos.internal` 을 k3d host-alias 로 엣지 IP 에 묶고, `registries.yaml` 로 로컬 CA 를 신뢰한다. 브라우저와 클러스터가 같은 주소·인증서를 쓴다.
- Harbor 는 mgmt 클러스터 안(`telos-harbor`)에서 돈다. 공식 이미지 v2.15 는 amd64 전용이라 arm64 를 내는 v2.16.0 이미지로 고정하고, redis 대신 외부 Valkey 를 쓴다 [임시].

정의 파일: [`profiles/local/k3d/mgmt.yaml`](../../profiles/local/k3d/mgmt.yaml), [`profiles/local/k3d/alpha.yaml`](../../profiles/local/k3d/alpha.yaml). 엣지 정의: [`profiles/local/edge/nginx.conf`](../../profiles/local/edge/nginx.conf), 노드 레지스트리 설정: [`profiles/local/k3d/registries.yaml`](../../profiles/local/k3d/registries.yaml).

### 고정값

| 항목 | 값 | 이유 |
|---|---|---|
| k3s 이미지 | `rancher/k3s:v1.35.5-k3s1` (두 클러스터 공통) | 3단계에서 클러스터를 다시 만들 때 버전이 바뀌지 않게 한다. 1단계 검증 결과를 회귀 기준으로 쓴다 |
| kubectl | 1.35.x (`mise.toml`) | 클라이언트·서버 버전 차이를 ±1 마이너 안에 둔다. `make preflight` 가 확인한다 |
| mgmt 주소 대역 | Pod `10.42.0.0/16`, Service `10.43.0.0/16` (k3s 기본) | |
| alpha 주소 대역 | Pod `10.52.0.0/16`, Service `10.53.0.0/16` | 설계서 §6.1: 두 클러스터의 Pod·Service 대역이 겹치지 않게 한다 |

## 클러스터 식별 (CLUSTER_ID)

설계서 §3.3.1을 로컬에서 이렇게 따른다.

- 원본은 [`profiles/local/inventory.yaml`](../../profiles/local/inventory.yaml) 이다. k3d 이름이나 컨텍스트 이름에서 ID를 유추하지 않는다.
- `make up` 이 각 클러스터에 `kube-system/telos-cluster-identity` ConfigMap 을 만든다. 이미 다른 ID가 들어 있으면 덮어쓰지 않고 멈춘다.
- 3단계에서 로컬 CA·host-alias 를 넣으려고 클러스터를 다시 만들 때는 `make down` 으로 이전 클러스터를 먼저 지운 뒤 같은 ID로 만든다. §3.3.1의 "이전 클러스터 폐기를 먼저 끝낸다" 조건에 해당한다.

## 1단계 검증 (`make verify-stage1`)

설계서 §7.1 1단계 완료 기준을 자동으로 확인한다. 각 클러스터에 `telos-verify` 네임스페이스를 만들고 끝나면 지운다.

| §7.1 기준 | 시험 | 통과 조건 |
|---|---|---|
| API·자격 증명 분리 | 한 클러스터의 관리자 클라이언트 인증서로 다른 클러스터 API 호출 | 자기 클러스터는 200, 상대 클러스터는 401 |
| CLUSTER_ID | 인벤토리와 클러스터 안 ConfigMap 대조. id 중복은 `make preflight` 가 막는다 | 두 값이 같다 |
| 정의 파일 반영 | 노드 kubelet 버전, 두 클러스터의 Pod·Service 대역 | 고정 k3s 버전과 같고, 대역이 겹치지 않는다 |
| 노드 역할 | mgmt에 `workload=platform`, `workload=ci-build`(톨러레이션 포함), `workload=ci-build`(톨러레이션 없음) Pod 배치 | 각각 agent-0, agent-1, `untolerated taint` 사유로 스케줄 불가 |
| NetworkPolicy 집행 | 서버 Pod에 "허용 라벨만 들어오기" 정책 적용 전후로 접속 | 적용 전 접속됨, 적용 후 허용 라벨 없는 Pod 는 연속 3회 실패, 그 뒤 허용 라벨 Pod 는 접속됨 (두 클러스터) |
| 스토리지 | 기본 StorageClass로 PVC를 만들고 쓰기·읽기 | PVC `Bound`, Pod 성공 (두 클러스터) |

Management에서 Alpha API로 가는 경로(Argo CD 전제)는 4단계 첫 작업에서 확인한다.

## 2단계 구성과 검증 (`make verify-stage2`)

설치 흐름은 검토 문서 §3.5 A안과 ADR 0007 을 따른다.

1. `make gitops-deploy-key`: Argo CD 가 비공개 `telos-gitops` 를 읽을 읽기 전용 deploy key (개인키는 `$HOME/.telos/local/`, 공개키만 GitHub)
2. `make bootstrap` (Ansible): 접근 가드, CLUSTER_ID, 초기 비밀값(Jenkins 관리자, 저장소 자격 증명), Argo CD 최초 설치, 루트 Application `root-mgmt`
3. Argo CD 가 `telos-gitops/clusters/mgmt/*/application.yaml` 을 동기화: AppProject, Argo CD 자기 관리, 테넌트 빌드 네임스페이스(`tenants/*.yaml` → ApplicationSet → `telos-build-<tenant>`)와 NetworkPolicy, Jenkins

| §7.1 기준 | 시험 | 통과 조건 |
|---|---|---|
| GitOps 관리 | Application 5개 상태, `default` 프로젝트 사용 여부 | 모두 Synced·Healthy, `default` 사용 없음 |
| Controller 배치·권한 | Controller 노드, Jenkins SA `auth can-i` | 플랫폼 노드. 빌드 네임스페이스(`telos-build-platform`) Pod 생성·삭제만 허용, 다른 네임스페이스 Pod·Secret·클러스터 RBAC 거부 |
| 정상·실패 빌드 후 Agent 회수 | `telos-verify/success`, `failure` | 결과 SUCCESS·FAILURE, 끝난 뒤 빌드 네임스페이스에 Pod 없음 |
| 두 번째 동시 요청 대기 | `telos-verify/sleep` 두 번 | Agent Pod 최대 1개, 1개 실행 중 대기열 관찰, 둘 다 성공 |
| Agent 에서 대상 클러스터 차단 | `telos-verify/reachability` + 대조군 Pod | 대조군(빌드 네임스페이스 밖)은 Alpha API 연결. Agent 는 Alpha API·Management API·Argo CD 차단, Jenkins·GitHub 연결, SA 토큰 없음 |

GitHub 소스 저장소 연동(§7.1 2단계 범위)은 `telos-sample-app` 원격과 GitHub App 을 준비할 때 추가한다. 웹훅은 NAT 때문에 수동 실행·폴링으로 시작한다(§6.1).

## 4단계 구성과 검증 (`make verify-stage4`)

1. 테넌트 GitOps 저장소 `telos-gitops-<tenant>` 를 만들고 GitHub App `telos-provisioner-<프로필>` 을 설치한다. 프로비저너가 원격 main 의 `apps/*/app.yaml` 을 읽는다(5-4, `make provision`).
2. `make configure` (Ansible):
   - `chart_repository_harbor`: `telos-charts` 프로젝트(모든 태그 불변), robot `publish`·`argocd`, Argo CD OCI 저장소 자격 증명과 레지스트리 CA
   - `ci_library_github`: Jenkins 가 공유 라이브러리(`telos-platform/pipeline-library`)를 읽는 키
   - `target_platform_addons`: alpha 에 cert-manager, Gateway API·Envoy Gateway, 공용 Gateway (§3.3.2 1안). 테넌트 리스너는 만들지 않는다 (server-side apply, 필드 관리자 `telos-ansible`)
   - `target_cluster_registration`: alpha `argocd-deployer` 토큰과 Argo CD 클러스터 Secret (감시 범위 = 앱 네임스페이스, 목록은 프로비저너가 쓴다)
3. `make provision DRY_RUN=false` (5-4 프로비저너): Argo CD 읽기 키, CI 게시 쓰기 키, `telos-build-sources`, 대상 클러스터 테넌트 오브젝트(ClusterSecretStore `openbao-<tenant>`, Kyverno pull, 서명·SBOM 검증 정책, 인증서, `public` Gateway 리스너 `tenant-<tenant>`), Jenkins 앱 Job(JCasC 조각 `jenkins-casc-<tenant>-app-<app>`), `app-<tenant>-<app>` (PSS restricted, pull secret, RoleBinding, 쿼터, NetworkPolicy), Argo CD 감시 네임스페이스 목록
4. `make chart-publish`: `telos-app` 을 `oci://harbor.telos.internal/telos-charts` 로 게시
5. Argo CD: `tenant-gitops` ApplicationSet → `tenant-<id>` (AppProject, 앱 ApplicationSet) → `<tenant>-<app>-<CLUSTER_ID>`

| §7.1 기준 | 시험 | 통과 조건 |
|---|---|---|
| 범위 제한 등록 | 클러스터 Secret, 배포 계정 `auth can-i` | 감시 범위가 앱 네임스페이스, 클러스터 범위 끔. 앱 네임스페이스 Deployment·HTTPRoute 허용(대조군), Namespace·ClusterRoleBinding·NetworkPolicy·RoleBinding·ResourceQuota·kube-system 거부 |
| `tenant-<tenant>` 경계 | 시험 브랜치와 임시 Application 넷 | ConfigMap 은 동기화(대조군). NetworkPolicy·ClusterRole, kube-system 대상, 허용 밖 저장소는 `not permitted` |
| 소스 변경 한 건으로 Alpha 응답 변경 | 소스 빈 커밋 → 빌드 → 게시 → 자동 동기화 | 배포 태그가 빌드 digest 를 가리킴, 봇 커밋은 `values-image.yaml` 하나, 동기화 주체 automated, `/version` 의 sourceSha 와 Pod digest 가 새 값 |
| Git revert 로 복귀 | 봇 커밋 revert | `/version` 과 Pod digest 가 이전 값 |

- 로컬은 GitHub 웹훅이 들어오지 않아 Argo CD 폴링 주기를 60초로 둔다(`timeout.reconciliation`).
- 앱 주소는 `https://<app>.<tenant>.apps.telos.internal` 이다. 엣지가 `*.apps` 를 alpha Gateway 로 보내고, 테넌트 리스너(`*.<tenant>.apps.telos.internal`)가 자기 테넌트 라우트만 받는다.

## 새 테넌트·앱 추가 (5-4 프로비저너, `make verify-provisioner`)

1. 사람이 GitHub 에 테넌트 GitOps 저장소 `telos-gitops-<tenant>` 와 소스 저장소를 만들고 GitHub App `telos-provisioner-local` 설치 범위에 더한다.
2. 테넌트 저장소에 `apps/<app>/app.yaml`(`source.repo: git@github.com:<owner>/<repo>.git`), `values.yaml`, `envs/<CLUSTER_ID>/values.yaml` 을 push 한다.
3. `telos-gitops/tenants/<tenant>.yaml` 을 push 한다. ApplicationSet 이 빌드 네임스페이스 `telos-build-<tenant>` 와 Jenkins cloud·폴더 JCasC 조각 `jenkins-casc-<tenant>` 를 만든다. Jenkins values 에 테넌트 cloud·폴더·앱 Job 을 손으로 넣지 않는다.
4. `make provisioner-login` 뒤 `make provision` 으로 드라이런 차이를 보고, `make provision DRY_RUN=false` 로 적용한다. `make configure` 는 필요 없다. JCasC 조각이 아직 없으면 `CI_ENGINE_NOT_READY` 로 멈추고, 다음 실행이 이어서 맞춘다.
5. `make verify-provisioner` 로 확인한다.

| 시험 | 통과 조건 |
|---|---|
| 등록 | Harbor 프로젝트·robot, Keycloak 팀 그룹, OpenBao 서명 키·정책·역할, 대상 클러스터 테넌트 오브젝트, Gateway 리스너, Jenkins 폴더·cloud·앱 Job, 앱 네임스페이스, Argo CD 감시 목록이 있다 |
| 멱등 | `make provision` 두 번째 실행 변경 0 |
| 빌드·배포 | 시험 앱 빌드 SUCCESS, 게시, Argo CD 동기화, `/version` 의 sourceSha 가 빌드 커밋 |
| 테넌트 간 거부 | 다른 테넌트 KV·스토어·이미지(dry-run) 거부, Jenkins 폴더는 자기 cloud 만, 앱 Job 자격 증명은 그 Job 에서만 보임 (대조군 허용) |

## 메모리 예산 (추정, 실측으로 갱신)

| 구성요소 | 추정 | 실측 |
|---|---|---|
| k3s 노드 (server 2, agent 2, serverlb·tools 포함) | 각 0.7~1 GB | 약 1.4 GiB (mgmt-server 616 MiB, alpha-server 533 MiB, agent 각 약 100 MiB, 빈 클러스터, 2026-11-16) |
| Jenkins Controller (힙 1 GB 제한) | 1.5 GB | 0.94 GiB (2단계), 1.10 GiB (3단계, 플러그인 22개, 빌드 직후) |
| Argo CD (non-HA, Dex 끔) | 0.7~1 GB | 약 0.48 GiB (2단계), 0.76 GiB (3단계, 앱 11개) |
| Envoy Gateway + cert-manager | 0.3 GB | 0.27 GiB (컨트롤러, 프록시 2개, cert-manager, 2026-11-16) |
| 빌드 Agent Pod (Gradle + BuildKit, 빌드 중) | 4~6 GB | portal-api(여러 모듈 Gradle + 시험 PostgreSQL) build 컨테이너 6Gi limit, 일꾼 2개로 통과. 2560Mi 에서 OOMKilled (2026-11-24) |
| Harbor (Trivy 제외, Valkey 포함) | 1~1.5 GB | 0.27 GiB (Pod 합계, 빌드·pull 직후, 2026-11-16) |
| Alpha 앱 | 0.3 GB 이하 | 0.20 GiB (sample-app 1개, 2026-11-17) |
| Alpha 애드온 (cert-manager, Envoy Gateway, 프록시) | 0.3 GB | 0.28 GiB (2026-11-17) |
| **1~4단계 합계** | **약 10.5~13.5 GB** | 미측정 |
| 5단계 추가: 포털, Keycloak, PostgreSQL, OpenBao | +2~3 GB | 포털 Pod 약 0.54 GiB (portal-api 534 MiB, portal-web 9 MiB). k3d 합계 약 10.3 GiB (2026-11-24, 아래 실측 기록) |

1~4단계도 할당 메모리(약 13.7 GiB)에 거의 꽉 찬다. 그래서 다음을 지킨다.

- 빌드는 동시 1개로 제한한다.
- Harbor 취약점 스캐너(Trivy)는 기본으로 끄고, 스캔을 검증할 때만 켠다.
- 5단계 구성요소는 한꺼번에 올리지 않는다. 단계마다 검증한 뒤 내리거나, 그 시점 실측을 보고 Docker 메모리를 16 GB로 올릴지 정한다.

실측은 `make status` 의 컨테이너 자원 스냅샷으로 3단계, 4단계 완료 시점에 기록한다. 엣지 프록시는 k3d 가 아니므로 `docker stats` 로 따로 잰다.

## 3단계 구성과 검증 (`make verify-stage3`)

1. `make cluster`: 로컬 CA(`scripts/local-pki.sh`, `$HOME/.telos/local/pki/`, 개인키 0600), 노드 CA 신뢰와 host-alias, 엣지 프록시(`scripts/local-edge.sh`)
2. `make bootstrap`: cert-manager 용 CA Secret, Harbor 관리자 비밀번호
3. Argo CD 가 cert-manager, Gateway API CRD, Envoy Gateway, Gateway(public·ops, 인증서), Harbor 를 설치
4. `make configure` (Ansible, ADR 0007): Harbor 기반 설정(프로젝트 생성은 관리자만, 셀프 가입 끔, robot 기간 90일), 테넌트별 비공개 프로젝트와 robot(`ci-push`, `pull`), 빌드 네임스페이스 레지스트리 설정(`telos-build-sources`, `telos-registry-push`), 샘플 앱 deploy key. robot 비밀값은 `$HOME/.telos/local/secrets/` (5단계에서 OpenBao 로 이전)

| §7.1 기준 | 시험 | 통과 조건 |
|---|---|---|
| 운영 도구 노출 | 엣지를 거쳐 Argo CD, Jenkins, Harbor 접속. 대조군은 로컬 CA 없이 접속 | 200·403·200, TLS 검증 통과. 대조군은 검증 실패 |
| 성공 SHA 와 index digest 기록 | `team-sample/sample-app` 정상 빌드, 빌드 기록 `image.json` 과 Harbor 대조 | SUCCESS. 빌드 태그가 `<branch>-<UTC 시각>-<sha7>` 규칙(§4.4.1)이고 그 digest 가 기록과 같음, 태그는 하나, OCI index(amd64·arm64), `revision` 라벨이 SHA |
| 테스트 실패 시 게시 없음 | `FORCE_TEST_FAILURE=true` 빌드 | FAILURE, JUnit 실패 1건 이상, `image.json` 없음, Harbor 산출물 변화 없음 |
| 테넌트 robot 권한·태그 불변 | Harbor 토큰 서비스가 내준 권한, 태그 삭제 시도 | ci-push `pull,push`(대조군), pull `pull` 만, 다른 테넌트 프로젝트는 권한 없음, 프로젝트 비공개. 규칙 밖 태그는 추가·삭제 가능(대조군), 빌드 태그 삭제는 412 |
| Alpha 가 테넌트 pull robot 으로 pull | Alpha 임시 네임스페이스에 digest Pod 두 개 (`imagePullPolicy: Always`) | Secret 없는 Pod 는 `ErrImagePull`(노드 자격 증명 없음), Secret 있는 Pod 는 실행되고 imageID 가 기록 digest |
| 메모리 재측정 | `docker stats` | 기록만 (아래 실측 기록) |

## 검증 가능 범위

| 설계 단계 | 로컬 | 비고 |
|---|---|---|
| 1. 클러스터, 노드 역할, NetworkPolicy | 가능 | k3s 내장 네트워크 정책 컨트롤러 집행 여부를 시험으로 확인 |
| 2. Jenkins, Agent 수명, 대상 클러스터 차단 | 가능 | |
| 3. 빌드, digest, Harbor push·pull | 가능 | rootless BuildKit 은 `--oci-worker-no-process-sandbox` 로 실행(설계 차이, §3.7). Harbor 는 클러스터 안 |
| 4. AppProject, 범위 제한 등록, 동기화, Git revert | 가능 | 로컬 검증의 핵심. 웹훅 대신 60초 폴링 |
| 5. 서명 검증, 포털 MVP, Keycloak, OpenBao | 부분 | 메모리 때문에 하나씩 |
| 6. 백업 복구, 노드 장애, 확장 | 불가 | 별도 호스트 필요 |

## 이 환경 고유의 위험

| 위험 | 대응 |
|---|---|
| Telos 명령이 사내 클러스터로 감 | `source profiles/local/env.sh`, 스크립트의 `guard_kubeconfig` 와 `kctl` 컨텍스트 검사 |
| Harbor 공식 이미지가 amd64 전용 | arm64 를 내는 v2.16.0 이미지로 고정, redis 는 외부 Valkey (ADR 0011). 차트가 2.16 을 공식 지원하면 고정을 푼다 |
| rootless BuildKit 중첩 실패 | 3단계 첫 작업으로 시험. 실패하면 로컬 프로필에서만 특권 buildkitd를 쓰고 설계와의 차이로 기록 |
| 빌드 이미지 아키텍처 | 노드가 arm64라 기본 빌드 결과도 arm64. index digest 규칙은 그대로 지킨다 |
| Mac 잠자기 후 시계 어긋남 | 토큰·TLS 오류가 나면 노드 시간부터 확인, `k3d cluster stop/start` |
| 디스크 누적 | `docker system df` 주기 확인. 업무 컨테이너 볼륨이 있으므로 `--volumes` 일괄 정리 금지 |

## 실측 기록

| 날짜 | 항목 | 값 |
|---|---|---|
| 2026-11-16 | k3d 버전 | v5.9.0 |
| 2026-11-16 | k3s 버전 | v1.35.5-k3s1 (정의 파일에 고정, 노드 kubelet 버전으로 재확인) |
| 2026-11-16 | 주소 대역 | mgmt Pod 10.42.x/24 ×3, kube-dns 10.43.0.10 / alpha Pod 10.52.0.0/24, kube-dns 10.53.0.10 |
| 2026-11-16 | `make up` (두 클러스터 새로 생성) | 약 1분 |
| 2026-11-16 | `make verify-stage1` | PASS 18, FAIL 0, 약 55초 (busybox 이미지 첫 pull 포함). 리뷰 반영 후 PASS 21, FAIL 0 (`/bin/bash` 3.2 로 실행) |
| 2026-11-16 | k3s NetworkPolicy 차단 방식 | REJECT. 막힌 쪽 wget 은 시간 초과가 아니라 `Connection refused`. 오류 문구로는 서버 다운과 구분되지 않는다 |
| 2026-11-16 | 테인트로 막힌 Pod 의 스케줄러 메시지 | `untolerated taint(s)` 만 나오고 테인트 키는 나오지 않는다 |
| 2026-11-16 | `make bootstrap` (Argo CD 최초 설치 포함) | 약 2분 15초. 재실행 `changed=0` |
| 2026-11-16 | `make verify-stage2` | PASS 30, FAIL 0, 약 10분 (Argo CD 대기 + 빌드 9회) |
| 2026-11-16 | 2단계 완료 시점 k3d 컨테이너 메모리 | 합계 약 3.5 GiB: mgmt-agent-0 1.73 GiB (Jenkins, Argo CD), mgmt-server-0 1.03 GiB, alpha-server-0 0.56 GiB, mgmt-agent-1 0.16 GiB (빌드 없음) |
| 2026-11-16 | 차트 버전 | argo-cd 10.18.0 (Argo CD v3.6.1), jenkins 5.13.3 (Jenkins 2.580.2) |
| 2026-11-16 | k3s NetworkPolicy, Agent 차단 결과 | ci 밖 Pod 는 Alpha API 연결, ci Agent 는 Alpha API·Management API·Argo CD 차단, Jenkins·GitHub 연결 |
| 2026-11-16 | 네임스페이스 | `telos-argocd`, `telos-jenkins`, `telos-build-platform` (ADR 0008). 바꾸면서 두 클러스터를 다시 만듦 |
| 2026-11-16 | rootless BuildKit v0.35.0 (빌드 노드 agent-1) | 샌드박스 유지 구성은 `/proc` 마운트 거부로 실패. `--oci-worker-no-process-sandbox` 로 성공(약 10초). 사용자 네임스페이스 구성은 하위 UID 범위 부족으로 실패 (design.md §3.7) |
| 2026-11-16 | 클러스터 재생성 직후 Argo CD 이미지(218 MB, quay.io) 내려받기 | 10분 이상 걸린 사례. 캐시가 없으면 부트스트랩 시간이 이미지 내려받기에 좌우된다 |
| 2026-11-16 | 네임스페이스 이전 후 재검증 (클러스터 새로 생성) | `verify-stage1` PASS 21, `verify-stage2` PASS 30 |
| 2026-11-16 | `make verify-tenancy` (테넌트 platform, team-sample) | PASS 23, FAIL 0, 약 2분 |
| 2026-11-16 | Harbor 최신 안정판 | v2.15.5, 공식 이미지 linux/amd64 전용 |
| 2026-11-16 | `make verify-stage3` | PASS 21, FAIL 0, 약 12분 25초 (정상 빌드 8분 4초, 실패 빌드 3분 56초, Gradle 배포판을 매번 내려받음) |
| 2026-11-16 | 3단계 완료 시점 k3d 컨테이너 메모리 (빌드 직후) | 합계 약 6.0 GiB: mgmt-agent-0 2.96 GiB (Argo CD, Jenkins, Harbor, Envoy Gateway), mgmt-server-0 1.92 GiB, alpha-server-0 0.87 GiB, mgmt-agent-1 0.23 GiB (빌드 없음), 엣지 3 MiB. 빌드 중 최고치는 다음 측정 |
| 2026-11-16 | 3단계 차트·이미지 | cert-manager v1.21.3, gateway-helm·gateway-crds-helm v1.10.0 (Gateway API v1.6.1 standard), harbor 차트 1.19.4 + 이미지 v2.16.0, Valkey 8.1 |
| 2026-11-16 | 새 노드 첫 빌드 이미지 내려받기 | `jenkins/inbound-agent` (jdk25) 약 2분 40초. Agent 연결 대기 기본 100초를 넘김 |
| 2026-11-16 | `make verify-stage3` (빌드 태그·태그 불변 규칙 반영 후) | PASS 24, FAIL 0, 약 14분 |
| 2026-11-17 | 4단계 k3d 컨테이너 메모리 (빌드 없음) | 합계 약 7.2 GiB: mgmt-agent-0 2.98 GiB, alpha-server-0 2.05 GiB (애드온·앱 추가로 +1.2 GiB), mgmt-server-0 1.89 GiB, mgmt-agent-1 0.22 GiB |
| 2026-11-17 | 4단계 차트·버전 | 표준 앱 차트 telos-app 0.1.0 (OCI telos-charts), alpha cert-manager v1.21.3, Envoy Gateway v1.10.0 |
| 2026-11-17 | 게시 → 응답 변경 | 빌드 성공 후 게시 커밋까지 약 4초, 커밋 후 Alpha 반영 60초 안 (폴링 60초) |
| 2026-11-17 | `make verify-stage4` | PASS 27, FAIL 0, 약 9분 (첫 실행 FAIL 4 는 판정 오류: 거부 문구, 롤링 업데이트 중 옛 Pod) |
| 2026-11-17 | 5-1 차트·버전 | OpenBao 차트 0.30.6 (OpenBao 2.7.2, pebbledb), External Secrets 2.14.0 (mgmt Argo CD, alpha 부트스트랩), Jenkins 플러그인 mask-passwords 220 |
| 2026-11-17 | 5-1 k3d 컨테이너 메모리 (빌드 없음) | 합계 약 7.8 GiB (4단계 대비 +0.6 GiB): mgmt-agent-0 3.35 GiB (+0.37, OpenBao·ESO), alpha-server-0 2.09 GiB (ESO), mgmt-server-0 2.03 GiB, mgmt-agent-1 0.26 GiB |
| 2026-11-17 | 5-1 회귀 (게시 자격 증명 OpenBao 경로) | `verify-stage3` PASS 26, `verify-stage4` PASS 27. 빌드 기록 9건에서 push 비밀번호·auth·GitOps 키 0건, Agent Pod 에 게시 Secret 마운트 없음 |
| 2026-11-17 | 5-2 서명·검증 | Kyverno 3.9.2 (v1.19.2, admission·reports 만). 서명 digest 허용, 서명 없음·다른 키 서명 거부(Deny). `verify-stage3` PASS 26, `verify-stage4` PASS 27 (Deny 상태, 서명된 이미지로 배포·revert) |
| 2026-11-17 | 5-2 SBOM | Syft v1.57.1-debug 사이드카 (limit 512Mi, 빌드 Pod limit 합계 5120Mi = `build-quota` 5Gi), SBOM 생성 약 11초, CycloneDX 0.4MB (파일 목록 제외, 패키지 161개). 배포 시 SBOM 검사는 Kyverno `ClusterPolicy` (Enforce). `verify-stage3` PASS 26, `verify-stage4` PASS 27 (서명·SBOM 모두 Deny), `make configure` 재실행 changed=0 |
| 2026-11-17 | 5-2 완료 k3d 컨테이너 메모리 (빌드 직후) | 합계 약 9.97 GiB (5-1 대비 +2.2 GiB): mgmt-agent-0 3.90 GiB, alpha-server-0 3.17 GiB (Kyverno·ESO), mgmt-server-0 2.41 GiB, mgmt-agent-1 0.47 GiB. 증설 판단 기준 11 GiB 까지 약 1 GiB |
| 2026-11-17 | Docker Desktop 메모리 증설 | 14 GB → 18 GB (VM 17.57 GiB). 증설 판단 기준 11 GiB → 14.5 GiB (할당의 약 80%). 재시작 뒤 복구에 약 30분 (원인과 절차는 lessons-log 2026-11-17, `scripts/cluster-hosts.sh`) |
| 2026-11-18 | `make stop` → `make start` | stop 14초, start 392초 (k3d alpha 대기 180초 제한 발동 포함, OpenBao 자동 unseal, Unknown `jenkins-0` 정리, init 재시작 0). 재기동 뒤 `verify-stage3` PASS 26, `verify-stage4` PASS 27 |
| 2026-11-18 | 5-3a 차트·버전 | CloudNativePG 연산자 1.30.2 (차트 0.29.2), PostgreSQL 18.7 (공유 Cluster `telos-postgresql`, 인스턴스 1, 2Gi), Keycloak 26.8.2 (keycloakx 7.4.0), community.general 13.5.1. Keycloak 첫 기동(스키마 생성 포함) 약 2분 |
| 2026-11-18 | 5-3a k3d 컨테이너 메모리 (빌드 없음) | 합계 약 9.0 GiB: mgmt-agent-0 3.96 GiB (Keycloak·PostgreSQL·CNPG 포함), mgmt-server-0 2.42 GiB, alpha-server-0 2.36 GiB, mgmt-agent-1 0.25 GiB. 증설 판단 기준 14.5 GiB |
| 2026-11-18 | 5-3 완료 회귀 | 5-3b 뒤 `verify-tenancy` PASS 23, `verify-stage3` PASS 26, `verify-stage4` PASS 27. 5-3c 뒤 `verify-stage2` PASS 30, `verify-tenancy` PASS 23, `verify-stage3` PASS 27 (ops SSO 대조군 추가), `verify-stage4` PASS 27. AppRole 경로 `make configure` 2회 `changed=0` |
| 2026-11-18 | 5-3 완료 k3d 컨테이너 메모리 (빌드 없음) | 합계 약 9.8 GiB: mgmt-agent-0 4.50 GiB (Keycloak·PostgreSQL 포함), alpha-server-0 2.53 GiB, mgmt-server-0 2.51 GiB, mgmt-agent-1 0.29 GiB. 증설 판단 기준 14.5 GiB |
| 2026-11-20 | `make stop` → `make start` (엣지 기동 순서·resolve, Jenkins init 복구 반영) | 1차(수정 전) start 446초: 엣지가 k3d 보다 먼저 떠 9회 재시작, 정지 전 `jenkins-0` init `Error`(Unknown 정리로 재생성). 2차(수정 후) stop 뒤 start 401초: 엣지 재시작 0, OpenBao 자동 unseal, alpha 앱 ReplicaSet 1개 재생성. 노드 IP 전후 동일(mgmt-server .3, agent-0 .5, agent-1 .4, alpha-server .8) |
| 2026-11-20 | 재기동 뒤 회귀 | `verify-stage1` PASS 21 (68초), `verify-stage2` PASS 30 (186초), `verify-tenancy` PASS 23 (125초, Terminating `telos-verify` 에서 시작), `verify-stage3` PASS 27 (282초), `verify-stage4` PASS 27 (365초) |
| 2026-11-20 | 재기동 뒤 `make configure` (AppRole 경로) | 운영자 OIDC 로그인(임시 비밀번호 변경 포함) 뒤 1회차 `changed=0` (ok 330), 2회차 78초 `changed=0`, 운영자 세션 재사용으로 로그인 없음, 래핑 secret_id 파일 사용 후 삭제 |
| 2026-11-20 | 재기동 뒤 k3d 컨테이너 메모리 (빌드 없음) | 합계 약 8.8 GiB: mgmt-agent-0 4.15 GiB, alpha-server-0 2.45 GiB, mgmt-server-0 2.00 GiB, mgmt-agent-1 0.17 GiB, 엣지 2.5 MiB |
| 2026-11-23 | 5-4 프로비저너 완료 회귀 (시험 테넌트 team-prove) | `make verify-provisioner` PASS 29, `verify-provisioner-identity` PASS 63, `verify-tenancy` PASS 28, `verify-stage3` PASS 27, `verify-stage4` PASS 27, `make configure` 변경 0, `make provision` 두 번째 실행 변경 0 |
| 2026-11-24 | 5-5 포털 Management 배포 | portal-web 빌드 616초(Gradle 없음), portal-api 빌드 1332초(Gradle 배포판 내려받기 약 3분, 시험 단계 16분 34초, PostgreSQL 사이드카), 게시 커밋 → Argo CD 배포 1분 안, portal-api 기동 4.6초 |
| 2026-11-24 | 5-5 k3d 컨테이너 메모리 (포털 배포, 빌드 없음) | 합계 약 10.3 GiB: mgmt-agent-0 4.49 GiB, alpha-server-0 2.67 GiB, mgmt-server-0 2.33 GiB, mgmt-agent-1 0.76 GiB. 포털 Pod: portal-api 534 MiB, portal-web 9 MiB |
