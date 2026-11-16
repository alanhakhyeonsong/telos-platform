# 0003. arm64 로컬 환경에서 Harbor는 클러스터 밖 별도 서버로 둔다

- 상태: 대체됨 (→ 0011, Harbor v2.16.0 arm64 지원)
- 날짜: 2026-11-16

## 배경

레지스트리는 Harbor로 확정했다. 설계 기본안은 Management 플랫폼 노드에 Helm으로 설치하는 것이다. 그런데 로컬 검증 Mac은 Apple Silicon(arm64)이다.

2026-11-16 Docker Hub 매니페스트 조회 결과:

| 이미지 | 태그 | 아키텍처 |
|---|---|---|
| `goharbor/harbor-core`, `harbor-db`, `registry-photon`, `harbor-portal`, `harbor-jobservice`, `nginx-photon`, `trivy-adapter-photon` | v2.15.5 (최신 안정판), v2.14.0 | **linux/amd64 만** |
| `goharbor/harbor-core` | `v2.16.0-dev-arm64`, `dev-arm64` | arm64 (개발 빌드) |

k3s 노드의 containerd는 노드 아키텍처(arm64)에 맞는 이미지가 없으면 pull을 거부한다. 반면 Docker Desktop은 amd64 컨테이너를 에뮬레이션으로 실행한다(`docker run --platform linux/amd64 alpine uname -m` → `x86_64` 확인).

## 결정

로컬 환경에서는 Harbor를 **k3d 클러스터 밖에서** 공식 설치기(docker compose)로 Docker Desktop에 띄우고, `telos-local` Docker 네트워크에 연결한다. 클러스터 입장에서는 설계서의 "별도 서버 Harbor"와 같다.

- 호스트 이름 `harbor.telos.internal`, 로컬 프로필용 사설 CA로 TLS 발급
- 대상 클러스터 노드는 k3s `registries.yaml` 로 그 CA를 신뢰
- amd64 환경(VM, 클라우드)에서는 설계 기본안(Management에 Helm 설치)을 따른다

## 검토한 대안

| 대안 | 탈락 이유 |
|---|---|
| k3d 클러스터 안에 Helm 설치 | arm64 노드에서 amd64 전용 이미지 pull 불가 |
| arm64 개발 빌드 사용 | 안정판이 아니고 태그가 계속 바뀜. 설치 절차가 공식 문서와 어긋남 |
| 커뮤니티 arm64 재빌드 이미지 | 공급망 신뢰를 검증하는 플랫폼에서 출처가 불분명한 이미지를 쓰는 것은 설계 원칙과 맞지 않음 |
| 로컬에서는 단순 registry로 대체 | Harbor 고유 기능(robot 계정, 서명 pull 차단, 스캔, 보존)을 검증할 수 없음 |

## 결과

- 얻는 것: 안정판 Harbor와 그 정책을 로컬에서 그대로 검증한다.
- 잃는 것: 에뮬레이션이라 느리고 메모리를 더 쓴다(실측 필요). Harbor를 GitOps(Argo CD)로 관리하는 경로는 로컬에서 검증하지 못한다. 설치기가 만든 설정 파일과 인증서를 따로 백업해야 한다.
- 다시 검토할 조건: Harbor가 arm64 안정판 이미지를 배포하거나, 로컬 환경을 amd64로 옮길 때.
