# 0004. 클러스터 배포 정의는 Helm 차트를 기본으로 한다

- 상태: 채택 (사용자 앱 저장소 위치와 표준 차트 배포 방식은 0012, 차트 계약은 0014 로 갱신)
- 날짜: 2026-11-16

## 배경

GitOps 저장소에는 두 종류의 배포 정의가 들어간다.

- 플랫폼 도구: Argo CD, Jenkins, kube-prometheus-stack, Loki, Keycloak, OpenBao, Kyverno 등. 거의 모두 upstream이 Helm 차트를 공식 배포 방식으로 제공한다.
- 사용자 앱: 처음 설계(§3.5)는 앱마다 Kustomize 매니페스트를 두고, CI 봇이 `image.yaml` 하나만 고치는 방식이었다.

5단계의 Telos 포털은 사용자가 OSS 도구 화면에 들어가지 않고 앱을 연결하고 배포하게 해야 한다(§3.11). 앱마다 매니페스트를 사람이 쓰는 방식은 포털이 생성하기 어렵다.

## 결정

- 플랫폼 도구는 upstream Helm 차트를 쓴다. Argo CD Application은 multi-source로 차트(정확한 버전 고정)와 GitOps 저장소의 values 파일을 함께 참조한다.
- 사용자 앱은 GitOps 저장소의 Telos 표준 앱 차트(`charts/telos-app`) 하나를 공유하고, 앱마다 `values.yaml`(사람)과 `values-image.yaml`(CI 봇)을 둔다.
- 표준 앱 차트는 이미지를 digest로만 받고, 추적 정보(소스 SHA, 빌드 ID)를 Pod annotation으로 전파한다.
- Argo CD 자신은 최초 1회 부트스트랩 스크립트가 `helm install` 로 설치하고, 이후에는 자기 Application으로 관리한다.

## 검토한 대안

| 대안 | 채택하지 않은 이유 |
|---|---|
| Kustomize 기본 (기존 §3.5) | 플랫폼 도구를 Kustomize로 다시 쓰거나 `helmCharts` 생성기로 감싸야 한다. 사용자 앱 매니페스트를 포털이 생성하기 어렵다 |
| Helm + Kustomize 후처리 | Argo CD에 `--enable-helm` 빌드 옵션이 필요하고, 렌더링 단계가 둘이라 디버깅이 어려워진다. 차트가 노출하지 않는 필드를 자주 고쳐야 할 때만 예외로 쓴다 |
| 사용자 앱마다 개별 Helm 차트 | 앱 수만큼 차트를 유지해야 하고, 보안 기본값(비루트, 자원 제한, digest 강제)을 일관되게 지키기 어렵다 |

## 결과

- 얻는 것: 플랫폼 도구 설치가 upstream 문서와 같은 경로를 따른다. 포털은 values만 만들면 앱을 온보딩할 수 있다. 보안 기본값을 표준 차트 한 곳에서 지킨다.
- 잃는 것: Argo CD는 `helm template` 으로 렌더링하므로 Helm 릴리스 기록이 없고 `helm list`·`helm rollback` 을 쓸 수 없다(롤백은 Git revert, 기존 원칙과 같음). Helm hook은 Argo CD hook으로 바뀌어 동작이 다를 수 있어 차트마다 확인해야 한다. 표준 차트를 고치면 모든 앱에 영향이 간다.
- 다시 검토할 조건: 표준 차트로 표현하기 어려운 앱이 늘어날 때. 차트 배포 방식(OCI 버전 고정)은 ADR 0012, 차트 계약은 ADR 0014 로 정했다.
