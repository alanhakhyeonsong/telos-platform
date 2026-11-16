# 로컬 환경 프로필: 24 GB Mac + k3d

## 목적

설계서 [§3.9](../design.md)의 7 VM 구성(RAM 29 GB 할당, 호스트 48~64 GB)이 들어가지 않는 24 GB Mac에서, 토폴로지를 줄여 설계 1~4단계를 검증한다. 선택 근거는 [ADR 0001](../adr/0001-local-lab-on-k3d.md), Harbor 배치는 [ADR 0003](../adr/0003-harbor-placement-on-arm64-lab.md).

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
            MA0["agent-0<br/>workload=platform<br/>Jenkins, Argo CD, 포털"]
            MA1["agent-1<br/>workload=ci-build<br/>taint dedicated=ci-build"]
        end
        subgraph alpha ["k3d-alpha"]
            AS["server-0<br/>제어 평면 겸 워커"]
        end
        Harbor["Harbor (docker compose)<br/>harbor.telos.internal<br/>amd64 에뮬레이션"]
    end
    MS -.->|"Argo CD → https://k3d-alpha-server-0:6443"| AS
    MA1 -->|"push (ci-push robot)"| Harbor
    AS -->|"pull (pull-alpha robot)"| Harbor
```

정의 파일: [`profiles/local/k3d/mgmt.yaml`](../../profiles/local/k3d/mgmt.yaml), [`profiles/local/k3d/alpha.yaml`](../../profiles/local/k3d/alpha.yaml). Harbor 설치 정의는 3단계에서 추가한다.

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
- 3단계에서 Harbor CA를 넣으려고 클러스터를 다시 만들 때는 `make down` 으로 이전 클러스터를 먼저 지운 뒤 같은 ID로 만든다. §3.3.1의 "이전 클러스터 폐기를 먼저 끝낸다" 조건에 해당한다.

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

## 메모리 예산 (추정, 실측으로 갱신)

| 구성요소 | 추정 | 실측 |
|---|---|---|
| k3s 노드 (server 2, agent 2, serverlb·tools 포함) | 각 0.7~1 GB | 약 1.4 GiB (mgmt-server 616 MiB, alpha-server 533 MiB, agent 각 약 100 MiB, 빈 클러스터, 2026-11-16) |
| Jenkins Controller (힙 1 GB 제한) | 1.5 GB | 0.94 GiB (Pod, 빌드 직후, 2026-11-16) |
| Argo CD (non-HA, Dex 끔) | 0.7~1 GB | 약 0.48 GiB (Pod 합계, 2026-11-16) |
| 빌드 Agent Pod (Gradle + BuildKit, 빌드 중) | 4~6 GB | 미측정 |
| Harbor (Trivy 제외, 에뮬레이션 부담 포함) | 1.5~2.5 GB | 미측정 |
| Alpha 앱 | 0.3 GB 이하 | 미측정 |
| **1~4단계 합계** | **약 10.5~13.5 GB** | 미측정 |
| 5단계 추가: 포털, Keycloak, PostgreSQL, OpenBao | +2~3 GB | 미측정 |

1~4단계도 할당 메모리(약 13.7 GiB)에 거의 꽉 찬다. 그래서 다음을 지킨다.

- 빌드는 동시 1개로 제한한다.
- Harbor 취약점 스캐너(Trivy)는 기본으로 끄고, 스캔을 검증할 때만 켠다.
- 5단계 구성요소는 한꺼번에 올리지 않는다. 단계마다 검증한 뒤 내리거나, 그 시점 실측을 보고 Docker 메모리를 16 GB로 올릴지 정한다.

실측은 `make status` 의 컨테이너 자원 스냅샷으로 3단계, 4단계 완료 시점에 기록한다. Harbor 컨테이너는 k3d가 아니므로 `docker stats` 로 따로 잰다.

## Harbor 연동 순서 (3단계)

1. 로컬 프로필용 사설 CA와 `harbor.telos.internal` 인증서를 `$HOME/.telos/local/pki/` 에 만든다 (개인키 0600).
2. 공식 설치기(docker compose)로 Harbor를 띄우고 `telos-local` 네트워크에 연결한다.
3. k3d 클러스터가 Harbor CA를 신뢰하도록 `registries.yaml` 설정을 k3d 정의에 넣는다. 이 설정은 클러스터 생성 시에 들어가므로 **두 클러스터를 다시 만든다.** 1~2단계 상태는 Git과 스크립트로 재현 가능해야 한다.
4. robot 계정(`ci-push-*`, `pull-alpha`)을 만들고 자격 증명을 `$HOME/.telos/local/` 에 보관한다 (5단계에서 OpenBao로 이전).

## 검증 가능 범위

| 설계 단계 | 로컬 | 비고 |
|---|---|---|
| 1. 클러스터, 노드 역할, NetworkPolicy | 가능 | k3s 내장 네트워크 정책 컨트롤러 집행 여부를 시험으로 확인 |
| 2. Jenkins, Agent 수명, 대상 클러스터 차단 | 가능 | |
| 3. 빌드, digest, Harbor push·pull | 조건부 | rootless BuildKit 중첩 실행은 미검증. Harbor는 클러스터 밖 |
| 4. AppProject, 범위 제한 등록, 동기화, Git revert | 가능 | 로컬 검증의 핵심 |
| 5. 서명 검증, 포털 MVP, Keycloak, OpenBao | 부분 | 메모리 때문에 하나씩 |
| 6. 백업 복구, 노드 장애, 확장 | 불가 | 별도 호스트 필요 |

## 이 환경 고유의 위험

| 위험 | 대응 |
|---|---|
| Telos 명령이 사내 클러스터로 감 | `source profiles/local/env.sh`, 스크립트의 `guard_kubeconfig` 와 `kctl` 컨텍스트 검사 |
| Harbor 공식 이미지가 amd64 전용 | 클러스터 밖에서 에뮬레이션 실행 (ADR 0003). 느리면 실측해서 기록 |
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
