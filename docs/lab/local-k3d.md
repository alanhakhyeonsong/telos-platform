# 로컬 실습 프로필: 24 GB Mac + k3d

## 목적

설계서 [§3.9](../design.md)의 7 VM 구성(RAM 29 GB 할당, 호스트 48~64 GB)이 들어가지 않는 개인 Mac에서, 토폴로지를 줄여 설계 1~4단계를 검증한다. 선택 근거는 [ADR 0001](../adr/0001-local-lab-on-k3d.md), Harbor 배치는 [ADR 0003](../adr/0003-harbor-placement-on-arm64-lab.md).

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
| 기본 kubeconfig | 사내 클러스터 컨텍스트 포함. 실습은 `$HOME/lab/telos/kubeconfig` 로 격리 |

## 토폴로지

```mermaid
flowchart LR
    subgraph net ["Docker 네트워크 telos-lab"]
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

정의 파일: [`lab/k3d/mgmt.yaml`](../../lab/k3d/mgmt.yaml), [`lab/k3d/alpha.yaml`](../../lab/k3d/alpha.yaml). Harbor 설치 정의는 3단계에서 추가한다.

## 메모리 예산 (추정, 실측으로 갱신)

| 구성요소 | 추정 | 실측 |
|---|---|---|
| k3s server 2개 | 각 0.7~1 GB | 미측정 |
| Jenkins Controller (힙 1 GB 제한) | 1.5 GB | 미측정 |
| Argo CD (non-HA, Dex 끔) | 0.7~1 GB | 미측정 |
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

1. 실습용 사설 CA와 `harbor.telos.internal` 인증서를 `$HOME/lab/telos/pki/` 에 만든다 (개인키 0600).
2. 공식 설치기(docker compose)로 Harbor를 띄우고 `telos-lab` 네트워크에 연결한다.
3. k3d 클러스터가 Harbor CA를 신뢰하도록 `registries.yaml` 설정을 k3d 정의에 넣는다. 이 설정은 클러스터 생성 시에 들어가므로 **두 클러스터를 다시 만든다.** 1~2단계 상태는 Git과 스크립트로 재현 가능해야 한다.
4. robot 계정(`ci-push-*`, `pull-alpha`)을 만들고 자격 증명을 `$HOME/lab/telos/` 에 보관한다 (5단계에서 OpenBao로 이전).

## 검증 가능 범위

| 설계 단계 | 로컬 | 비고 |
|---|---|---|
| 1. 클러스터, 노드 역할, NetworkPolicy | 가능 | k3s 내장 네트워크 정책 컨트롤러 집행 여부를 시험으로 확인 |
| 2. Jenkins, Agent 수명, 대상 클러스터 차단 | 가능 | |
| 3. 빌드, digest, Harbor push·pull | 조건부 | rootless BuildKit 중첩 실행은 미검증. Harbor는 클러스터 밖 |
| 4. AppProject, 범위 제한 등록, 동기화, Git revert | 가능 | 이번 실습의 핵심 |
| 5. 서명 검증, 포털 MVP, Keycloak, OpenBao | 부분 | 메모리 때문에 하나씩 |
| 6. 백업 복구, 노드 장애, 확장 | 불가 | 별도 호스트 필요 |

## 이 환경 고유의 위험

| 위험 | 대응 |
|---|---|
| 실습 명령이 사내 클러스터로 감 | `source lab/env.sh`, 스크립트의 `guard_kubeconfig` 와 `kctl` 컨텍스트 검사 |
| Harbor 공식 이미지가 amd64 전용 | 클러스터 밖에서 에뮬레이션 실행 (ADR 0003). 느리면 실측해서 기록 |
| rootless BuildKit 중첩 실패 | 3단계 첫 작업으로 시험. 실패하면 실습에서만 특권 buildkitd를 쓰고 설계와의 차이로 기록 |
| 빌드 이미지 아키텍처 | 노드가 arm64라 기본 빌드 결과도 arm64. index digest 규칙은 그대로 지킨다 |
| Mac 잠자기 후 시계 어긋남 | 토큰·TLS 오류가 나면 노드 시간부터 확인, `k3d cluster stop/start` |
| 디스크 누적 | `docker system df` 주기 확인. 업무 컨테이너 볼륨이 있으므로 `--volumes` 일괄 정리 금지 |

## 실측 기록

| 날짜 | 항목 | 값 |
|---|---|---|
| 2026-11-16 | k3d 버전 | v5.9.0 |
| 2026-11-16 | k3s 버전 | v1.35.5-k3s1 (k3d v5.9.0 기본값, 클러스터 생성 후 노드에서 재확인) |
| 2026-11-16 | Harbor 최신 안정판 | v2.15.5, 공식 이미지 linux/amd64 전용 |
