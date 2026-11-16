# 구축·검증 사건 기록

구축·검증 중 실패가 나면 한 줄로 남긴다. 최신이 위로 오게 쓴다.

- **판별자**: 같은 증상이 다시 났을 때, 비슷해 보이는 다른 원인과 구분하는 확인 방법이다.
- **회귀 점검**: 다시 일어나지 않았는지 확인하는 명령이나 스크립트다. 쌓이면 `design.md` §5 예외 표와 검증 스크립트로 옮긴다.

| 날짜 | 단계 | 사건 (증상) | 실제 원인 | 판별자 | 조치 | 회귀 점검 |
|---|---|---|---|---|---|---|
| 2026-11-16 | 1 | `make up` 후 `context "k3d-alpha" does not exist` | `k3d kubeconfig get mgmt alpha` 는 YAML 문서 2개를 이어 붙여 출력하고 kubectl 은 첫 문서만 읽는다 | `grep -c '^---' $KUBECONFIG` 가 1 이상이고 `config get-contexts` 에 클러스터 하나만 보임 | 클러스터별로 받아 `kubectl config view --flatten` 으로 합침 (`up.sh`) | `make verify-stage1` (두 컨텍스트를 모두 씀) |
