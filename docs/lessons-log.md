# 구축·검증 사건 기록

구축·검증 중 실패가 나면 한 줄로 남긴다. 최신이 위로 오게 쓴다.

- **판별자**: 같은 증상이 다시 났을 때, 비슷해 보이는 다른 원인과 구분하는 확인 방법이다.
- **회귀 점검**: 다시 일어나지 않았는지 확인하는 명령이나 스크립트다. 쌓이면 `design.md` §5 예외 표와 검증 스크립트로 옮긴다.

| 날짜 | 단계 | 사건 (증상) | 실제 원인 | 판별자 | 조치 | 회귀 점검 |
|---|---|---|---|---|---|---|
| 2026-11-16 | 2 | 차단 시험 Job 이 컴파일 오류로 FAILURE, 그런데 `SA_TOKEN absent` 항목은 통과로 보고됨 | ① 셸 명령의 닫는 `'` 와 Groovy `'''` 가 붙어 `''''` 가 되며 문자열이 일찍 닫힘 ② 실패 로그에 스크립트 원문이 찍혀 콘솔 문자열 검색이 거짓 통과 | 콘솔 첫 줄에 `MultipleCompilationErrorsException` | ① `'` 와 `'''` 사이 공백 ② 빌드 SUCCESS 일 때만 판정, 줄 전체 일치(`grep -x`) | `make verify-stage2` 5번 시험 |
| 2026-11-16 | 2 | `verify-stage2` 빌드 결과가 끝난 뒤에도 TIMEOUT | yq 의 `.building // "none"` 에서 `//` 는 `false` 도 대체값으로 바꾼다 | 같은 JSON 에 `.building` 은 `false`, 대체 연산 결과는 `none` | `//` 를 쓰지 않음 | `make verify-stage2` 빌드 결과 판정 |
| 2026-11-16 | 2 | 동시 빌드 시험에서 두 번째 빌드가 생기지 않고 스크립트가 멈춤 | Jenkins 는 대기 시간(quiet period, 기본 5초) 중인 같은 Job 요청을 하나로 합친다 | `nextBuildNumber` 가 1만 증가 | 요청에 `delay=0sec`, 빌드 생성 확인 단계 추가 | `verify-stage2` 4번 시험 |
| 2026-11-16 | 2 | JCasC Job 스크립트의 `${...}` 가 빈 값으로 렌더링될 위험 | JCasC 는 설정 안의 `${...}` 를 변수 치환한다 | 렌더링된 Job 정의에 변수 자리가 비어 있음 | Job 스크립트에서 `${` 를 쓰지 않음 (문자열 연결, `cut`) | `verify-stage2` 5번 시험 |
| 2026-11-16 | 2 | `make bootstrap` 이 인벤토리 파싱 경고를 대량 출력, 이어서 `kubernetes` 라이브러리 import 실패 | ansible.cfg 의 `inventory = localhost,` 는 경로로 해석된다. `-i localhost,` 로 바꾸자 시스템 Python 을 인터프리터로 골랐다 | 경고에 `collections/.../tests` 경로, 오류에 시스템 Python 경로 | `-i localhost,` 를 명령행에, `ansible_python_interpreter: "{{ ansible_playbook_python }}"` | `make bootstrap` 재실행 `failed=0` |
| 2026-11-16 | 1 | `make up` 후 `context "k3d-alpha" does not exist` | `k3d kubeconfig get mgmt alpha` 는 YAML 문서 2개를 이어 붙여 출력하고 kubectl 은 첫 문서만 읽는다 | `grep -c '^---' $KUBECONFIG` 가 1 이상이고 `config get-contexts` 에 클러스터 하나만 보임 | 클러스터별로 받아 `kubectl config view --flatten` 으로 합침 (`up.sh`) | `make verify-stage1` (두 컨텍스트를 모두 씀) |
