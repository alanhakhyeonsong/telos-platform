# telos-platform

Telos 플랫폼 운영자 저장소. 설계 문서, ADR, 로컬 실습 부트스트랩을 둔다.

| 경로 | 내용 |
|---|---|
| `docs/design.md` | **설계 단일 원본** |
| `docs/adr/` | 되돌리기 어려운 결정 기록 |
| `docs/lab/local-k3d.md` | 로컬 실습 프로필 (24 GB Mac, k3d) |
| `docs/lessons-log.md` | 실습 사건 기록 |
| `lab/env.sh` | 실습 환경 변수 (KUBECONFIG 격리) |
| `lab/k3d/` | k3d 클러스터 정의 |
| `lab/inventory.yaml` | 클러스터 인벤토리 (CLUSTER_ID) |
| `mise.toml` | 실습 도구 버전 (kubectl) |
| `scripts/` | preflight, up, status, verify-stage1, down |

## 사용법

```bash
source lab/env.sh        # 필수. KUBECONFIG=$HOME/lab/telos/kubeconfig
make preflight
make up
make verify-stage1     # 1단계 완료 기준 (design.md §7.1)
make status
make down CONFIRM=yes    # 실습 리소스만 삭제
```

실습 kubeconfig 는 current-context 를 비워 둔다. kubectl 은 항상 `--context k3d-mgmt` 또는 `--context k3d-alpha` 를 붙인다.

`make lint` 는 셸 스크립트를 `bash -n` 과 shellcheck 로 검사한다.
