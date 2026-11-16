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
| `scripts/` | preflight, up, status, down |

## 사용법

```bash
source lab/env.sh        # 필수. KUBECONFIG=$HOME/lab/telos/kubeconfig
make preflight
make up
make status
make down CONFIRM=yes    # 실습 리소스만 삭제
```

`make lint` 는 셸 스크립트를 `bash -n` 과 shellcheck 로 검사한다.
