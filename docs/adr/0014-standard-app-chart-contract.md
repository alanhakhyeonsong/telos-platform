# 0014. 표준 앱 차트 계약: 워크로드 유형 하나의 차트, 플랫폼 주입 값, 고정된 보안 기본값

- 상태: 채택
- 날짜: 2026-11-16

## 배경

ADR 0004 는 사용자 앱이 표준 앱 차트 하나를 공유한다고 정했고, ADR 0012 는 그 차트를 OCI 로 게시해 앱이 버전을 고정한다고 정했다. 차트의 values 는 포털, 테넌트, CI 봇, 플랫폼 ApplicationSet 이 함께 쓰는 계약이라 한번 퍼지면 바꾸기 어렵다.

앱마다 차트를 복사하거나 환경별 values 를 통째로 복제하는 방식은 흔하지만 다음 문제가 반복된다.

- 차트 버전이 없어 어느 앱이 어떤 템플릿으로 배포됐는지 추적할 수 없다.
- 환경 파일의 차이는 몇 줄인데 수백 줄이 복제되고, 잔재가 쌓인다.
- 덮어쓸 수 있는 태그와 문자열 치환으로 이미지 값을 바꿔, 커밋과 이미지의 대응이 깨진다.
- Secret 평문, 사용자 라벨 selector, 보안 컨텍스트 누락 같은 기본값 실수가 앱마다 반복된다.
- 앱 차트가 네트워크 정책·게이트웨이·스토리지 같은 플랫폼 소유 리소스를 만들어 테넌트 경계가 흐려진다.

## 결정

- 차트 하나(`telos-app`)가 `workload.type`(`service`, `worker`, `cronjob`)으로 모든 앱 유형을 다룬다.
- values 는 다섯 겹이다: 차트 기본값 → 앱 공통 → 환경별 → `values-image.yaml`(게시·승격 단계 전용) → 플랫폼 주입 `global.*`(ApplicationSet `helm.parameters`, 테넌트가 덮어쓸 수 없음).
- 이미지는 `repository`, `tag`(ADR 0013 태그), `digest`(필수)로 받아 `<repository>:<tag>@<digest>` 로 렌더링한다. `latest` 는 거부한다.
- `values.schema.json` 이 모르는 키와 형식을 거부하고, 템플릿 `fail` 이 교차 조건(필수 주입 값, 예약 라벨, 포트 조합)을 막는다.
- restricted PSS 기본값(비루트, seccomp, capability 제거, 권한 상승 금지, SA 토큰 미마운트)은 values 로 끌 수 없다. 루트 파일시스템 읽기 전용만 앱이 끌 수 있다.
- selector 라벨은 차트가 고정한다(`app.kubernetes.io/name`, `instance`). 사용자 라벨은 selector 에 들어가지 않는다.
- 차트는 Namespace, ResourceQuota, LimitRange, NetworkPolicy, RBAC, pull secret, SecretStore, Gateway, 인증서, PVC·StorageClass, 임의 사이드카·initContainer·원시 매니페스트를 만들지 않는다. AppProject `tenant-<tenant>` 의 kind 허용 목록이 이를 한 번 더 막는다.
- 비밀값은 ExternalSecret 참조만 받는다. 평문 값을 받는 키가 없다.
- 버전은 semver 다. values 호환이 깨지면 major 를 올리고, 앱은 정확한 버전을 고정해 PR 로 올린다.

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| 유형별 차트 (웹, 배치, 워커) | 보안·관측 기본값이 차트마다 갈라진다. 대부분 템플릿이 같아 Pod spec 공유로 충분하다 |
| 앱마다 차트 복사 (vendoring) | 버전 추적과 일괄 개선이 불가능하다 |
| `extraObjects`·사이드카 자유 입력 허용 | 테넌트가 정책 밖 리소스를 만드는 우회 통로가 된다. 필요하면 차트 기능으로 추가하고 버전을 올린다 |
| Secret 값을 values 로 받기 | 비밀값이 Git 에 들어간다 (§3.13) |
| 앱 메트릭을 PodMonitor 기본 켬 | 관측 수집 경로가 OTLP 와 스크레이프 둘로 나뉜다(§6.5). 예외로 켠다 |

## 결과

- 얻는 것: 포털은 values 만 만들면 된다. 보안·관측·종료 기본값을 한 곳에서 지키고, 차트 개선을 앱이 버전으로 골라 받는다. 잘못된 values 는 PR 단계 렌더링에서 실패한다.
- 잃는 것: 차트가 지원하지 않는 형태(상태 저장, 사이드카가 필요한 앱, DB 마이그레이션 훅)는 차트 기능 추가를 기다려야 한다. 플랫폼 운영자가 차트 호환성과 게시를 책임진다.
- 다시 검토할 조건: 차트 밖 예외 요청이 반복될 때(상태 저장 앱, 일회성 Job), 서비스 메시 도입 시(§8.2), Gateway API 의 다른 라우트 종류(GRPCRoute)가 필요할 때.
