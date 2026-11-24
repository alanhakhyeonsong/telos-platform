# Argo CD 에서 표준 차트 앱 읽는 법

Telos 의 앱(포털 포함)은 공통 파이프라인과 표준 앱 차트 `telos-app` 으로 배포된다. 그래서 Argo CD 화면에서 "내 Deployment, Service, Ingress 가 어디 있나"를 찾기가 일반 앱보다 어렵다. 이 문서는 Application 이름에서 시작해 Deployment, Service, HTTPRoute, Gateway 까지 따라가는 방법을 정리한다.

## 1. 목적

- Argo CD 화면에서 앱 하나의 배포 상태(이미지, Pod, 노출 주소)를 빠르게 찾는다.
- 표준 차트 values 한 줄이 어떤 Kubernetes 리소스가 되는지 연결한다.
- Ingress 대신 쓰는 Gateway API(HTTPRoute, Gateway)가 화면 어디에 나오는지 안다.

## 2. 배경

일반 앱은 저장소 하나에 Deployment·Service·Ingress YAML 이 다 있고, Argo CD Application 도 하나다. Telos 는 세 겹으로 나뉜다.

| 겹 | 어디에 있나 | 누가 바꾸나 |
|---|---|---|
| 차트 (리소스 모양) | `telos-gitops/charts/telos-app`, Harbor OCI `telos-charts/telos-app` | 플랫폼 운영자 |
| 앱 값 (무엇을 띄우나) | 테넌트 저장소 `telos-gitops-<tenant>/apps/<app>/` | 팀 (포털 PR) |
| 이미지 태그 | 같은 위치 `envs/<CLUSTER_ID>/values-image.yaml` | 공통 파이프라인 게시 단계 |

Application 은 사람이 만들지 않는다. 테넌트마다 ApplicationSet `tenant-<tenant>-apps` 가 `apps/*/app.yaml` 과 그 안의 `environments` 를 곱해서 만든다. 그래서 YAML 원본을 찾으려면 Application 이 아니라 테넌트 저장소를 봐야 한다.

## 3. 설계: 이름 규칙

| 대상 | 규칙 | 예 (포털 API) | 예 (샘플 앱) |
|---|---|---|---|
| Application | `<tenant>-<app>-<CLUSTER_ID>` | `platform-portal-api-mgmt` | `team-sample-sample-app-alpha` |
| AppProject | `tenant-<tenant>` | `tenant-platform` | `tenant-team-sample` |
| 배포 네임스페이스 | `app-<tenant>-<app>` | `app-platform-portal-api` | `app-team-sample-sample-app` |
| Helm 릴리스, 리소스 이름 | `<app>` | `portal-api` | `sample-app` |
| 노출 주소 | values `route.hostnames`, 없으면 `<app>.<tenant>.apps.<도메인>` | `portal.telos.internal` | `sample-app.team-sample.apps.telos.internal` |
| Application 라벨 | `telos.io/tenant`, `telos.io/app`, `telos.io/cluster-id` | | |

Argo CD 목록 화면에서 왼쪽 필터의 **Labels** 에 `telos.io/tenant=team-sample` 을 넣으면 그 팀 앱만 남는다. **Projects** 필터로 `tenant-<tenant>` 를 골라도 같다.

## 4. 동작 흐름: Application 이 만들어지기까지

```mermaid
flowchart LR
    root["root-mgmt"] --> tg["tenant-gitops (ApplicationSet)"]
    tg --> tapp["tenant-TENANT (Application)"]
    tapp --> proj["AppProject tenant-TENANT"]
    tapp --> aset["tenant-TENANT-apps (ApplicationSet)"]
    repo[("telos-gitops-TENANT apps/*/app.yaml")] -->|"git generator"| aset
    aset --> app["TENANT-APP-CLUSTER_ID (Application)"]
    chart[("Harbor OCI telos-charts/telos-app")] -->|"chart"| app
    repo -->|"$values"| app
    app --> res["Deployment, Service, HTTPRoute ..."]
```

- Application 화면 상단 **Source** 가 두 개다. 첫째가 차트(`harbor.telos.internal/telos-charts`, 버전은 `app.yaml` 의 `chart.version`), 둘째가 values 저장소(`ref: values`)다.
- **App Details → Parameters** 에 values 파일 세 개(`values.yaml`, `envs/<id>/values.yaml`, `envs/<id>/values-image.yaml`)와 `global.*` 파라미터가 나온다. 없는 파일은 건너뛴다(`ignoreMissingValueFiles`).
- 자동 동기화(prune, selfHeal)다. 클러스터에서 손으로 고친 값은 되돌려진다. 바꾸려면 테넌트 저장소를 고친다.

## 5. 화면에서 찾기

### 5.1 리소스 트리

Application 을 열면 기본이 트리 화면이다. 표준 차트가 만드는 리소스는 아래가 전부다.

```mermaid
flowchart LR
    app["Application platform-portal-api-mgmt"] --> sa["ServiceAccount portal-api"]
    app --> cm["ConfigMap portal-api-config-files"]
    app --> es["ExternalSecret portal-api-secret-files"]
    es -.->|"ESO 가 만든다"| sec["Secret portal-api-secret-files"]
    app --> svc["Service portal-api"]
    app --> dep["Deployment portal-api"]
    dep --> rs["ReplicaSet"]
    rs --> pod["Pod"]
    app --> rt["HTTPRoute portal-api"]
    rt -.->|"parentRefs"| gw["Gateway telos-gateway/public (다른 Application)"]
    rt -.->|"backendRefs"| svc
```

| 보고 싶은 것 | 찾는 곳 |
|---|---|
| 지금 도는 이미지 | Deployment 클릭 → **Summary** 의 이미지, 또는 Pod → **Summary** `Images`. 태그 형식은 `<branch>-<시각>-<sha7>@sha256:...` |
| 배포 이력 | 상단 **History and Rollback**. 동기화마다 values 저장소 SHA 가 남는다. 롤백은 포털에서 한다(Git 이 원본, 8절) |
| Pod 로그·이벤트 | Pod 클릭 → **Logs**, **Events** |
| 설정 파일 | ConfigMap `<app>-config-files` (values `config.files`) |
| 비밀값 연결 상태 | ExternalSecret 클릭 → **Summary** 의 `Ready` 조건. 값 자체는 Argo CD 에 나오지 않는다 |
| Ingress 에 해당하는 것 | HTTPRoute `<app>`. 아래 5.2 |

Secret 은 Application 이 직접 만든 리소스가 아니다. ESO 가 만들고 소유자를 ExternalSecret 으로 두므로, 트리에서 ExternalSecret 아래 자식으로 나온다.

### 5.2 Ingress 대신 HTTPRoute

Telos 는 Ingress 를 쓰지 않는다. 노출은 Gateway API 두 조각이다.

| 조각 | 담당 | Argo CD 에서 |
|---|---|---|
| Gateway `telos-gateway/public` (리스너, TLS 인증서) | 플랫폼. Management 는 `gateway` Application, 대상 클러스터는 Ansible 애드온 + 프로비저너가 테넌트 리스너(`tenant-<tenant>`, `*.<tenant>.apps.<도메인>`)를 더한다 | 앱 Application 트리에는 없다 |
| HTTPRoute `<app>` (호스트 이름, 경로, 대상 Service) | 앱. values `route.*` | 앱 Application 트리에 있다 |

HTTPRoute 를 클릭하고 **Live Manifest** 를 열면 다음을 확인한다.

- `spec.hostnames`: 접속 주소
- `spec.parentRefs`: 붙는 Gateway (`telos-gateway/public`)
- `spec.rules[].backendRefs`: 받을 Service 와 포트
- `status.parents[].conditions`: `Accepted=True`, `ResolvedRefs=True` 면 Gateway 가 받아들였다. `Accepted=False` 면 호스트 이름이 테넌트 리스너 와일드카드 밖이거나 네임스페이스가 허용되지 않은 것이다.

일반 Ingress 와 다른 점이 두 가지 있다.

- Argo CD 는 Ingress 의 주소를 Application 카드의 외부 링크로 보여 주지만, 지금 HTTPRoute 앱은 외부 링크가 비어 있다(`status.summary.externalURLs` 가 비어 있음, 2026-11-24 확인). 주소는 위 `spec.hostnames` 에서 읽는다.
- **Network** 보기(트리 옆 아이콘)는 Ingress 기준으로 그린다. HTTPRoute 앱은 트리 보기에서 HTTPRoute → Service → Deployment 를 따라가는 편이 정확하다.

### 5.3 같은 호스트를 여러 앱이 나눠 쓸 때 (포털)

포털은 `portal.telos.internal` 하나를 두 앱이 나눈다. `portal-api` 의 HTTPRoute 가 `/api`, `/oauth2`, `/login`, `/logout` 을, `portal-web` 의 HTTPRoute 가 나머지(`/`)를 받는다. 경로가 더 긴 규칙이 먼저 맞으므로 두 Application 을 따로 봐야 전체 경로 분기가 보인다.

## 6. 예외·에러 처리: 상태별 확인 순서

| 화면 상태 | 먼저 볼 것 | 흔한 원인 |
|---|---|---|
| OutOfSync 가 계속 남음 | **App Diff** | 클러스터에서 손으로 고침(selfHeal 이 되돌린다), 차트 버전과 values 가 맞지 않음 |
| Sync 실패, `ComparisonError` | Application **Conditions** | values 파일 YAML 오류, 차트 버전이 Harbor 에 없음, 차트 `_validate.tpl` 거부(메시지에 키 이름이 나온다) |
| Progressing 에서 멈춤 | Deployment → Pod **Events** | 이미지 서명 검증 거부(Kyverno `telos-verify-<tenant>` 메시지), 이미지 pull 실패, readiness 실패 |
| Degraded | Pod **Logs** | 앱 기동 실패, ExternalSecret 미준비로 Secret 마운트 실패 |
| 접속이 안 되는데 Healthy | HTTPRoute `status.parents` | 리스너 밖 호스트 이름, 경로 규칙 |
| ExternalSecret `SecretSyncedError` | ExternalSecret **Events** | OpenBao 경로·속성 이름 오타, 스토어 조건 밖 네임스페이스 |

명령으로 같은 정보를 보려면 (Management 기준, 대상 클러스터는 컨텍스트만 바꾼다):

```bash
source telos-platform/profiles/local/env.sh
kubectl --context telos-local-mgmt -n telos-argocd get applications -l telos.io/tenant=platform
kubectl --context telos-local-mgmt -n telos-argocd get application platform-portal-api-mgmt \
  -o jsonpath='{range .status.resources[*]}{.kind}{"\t"}{.namespace}{"\t"}{.name}{"\t"}{.status}{"\n"}{end}'
kubectl --context telos-local-mgmt -n app-platform-portal-api get deploy,svc,httproute,externalsecret
kubectl --context telos-local-mgmt -n app-platform-portal-api get httproute portal-api -o yaml
```

Argo CD 3.x 는 리소스별 health 를 Application status 에 저장하지 않는다. 위 jsonpath 의 health 칸이 비어도 정상이다. health 는 화면이나 `argocd app get` 으로 본다.

## 7. 운영 고려사항

- 사용자에게는 이 화면이 아니라 포털을 안내한다(design.md §3.11). 이 문서는 운영자와 플랫폼 개발자용이다.
- 테넌트 사용자는 Argo CD 에 직접 들어오지 않는다. 운영 도구 접속은 ops SSO 뒤에 있다(`local-access.md`).
- 차트가 만드는 리소스 종류를 늘리면(예: NetworkPolicy) 이 문서 5.1 표를 같이 고친다.

## 8. 롤백·장애 대응

- 롤백은 포털의 롤백(테넌트 저장소 커밋)으로 한다. Argo CD 는 자동 동기화가 켜진 Application 의 **Rollback** 을 거부하고, 자동 동기화를 꺼서 돌리면 Git 과 클러스터가 어긋난다.
- 포털을 쓸 수 없으면 테넌트 저장소에서 `envs/<id>/values-image.yaml` 을 바꾼 커밋을 `git revert` 하고 push 한다.
- 차트 문제로 모든 앱이 깨지면 `app.yaml` 의 `chart.version` 을 이전 버전으로 되돌린다(차트는 같은 버전을 다른 내용으로 다시 올리지 않는다).
