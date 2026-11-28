# 시험 테넌트 정리 런북

시험용으로 등록한 테넌트를 지울 때의 순서다. Telos 에는 테넌트 삭제 대조가 없다(설계로 수용, 계획 `portal-tenant-registration` 이슈 3). 프로비저너는 만들기·맞추기만 하고 지우지 않으며, 프로비저너 신원은 삭제 권한이 없다(design.md §3.14.1 권한 표). 그래서 아래 단계는 Git PR 두 번을 빼면 모두 운영자 수동 작업이다.

- 이 문서는 2026-11-28 저장소 코드(telos-gitops 차트·ApplicationSet, telos-portal 프로비저너)를 읽고 쓴 것이다. **한 번도 실행하지 않았다 (라이브 미검증).** 처음 실행할 때 단계마다 결과를 이 문서에 고친다.
- 유지하는 테넌트(`platform`, `team-sample`, `team-prove`, `team-gopher`)에는 쓰지 않는다. `team-gopher` 는 실측 뒤에도 상시 예시로 유지한다(2026-11-28 결정).
- 클러스터 안을 비우는 작업은 사용자 확인 뒤에만 한다(작업 공간 CLAUDE.md §2.1). 명령은 프로필 kubeconfig 와 `--context telos-<프로필>-<CLUSTER_ID>` 로만 보낸다.

## 1. 순서와 이유

```mermaid
flowchart TD
    A["1 앱 정의 삭제 PR (팀 배포 정의 저장소)"] --> B["2 앱 네임스페이스·앱 Job 조각 삭제 (수동)"]
    B --> C["3 테넌트 파일 삭제 PR (telos-gitops)"]
    C --> D["4 Argo CD 가 남긴 오브젝트 삭제 (수동)"]
    D --> E["5 Jenkins 폴더·cloud 확인 (수동)"]
    E --> F["6 대상 클러스터 테넌트 오브젝트 (수동)"]
    F --> G["7 레지스트리 프로젝트 (수동)"]
    G --> H["8 OpenBao·Keycloak 객체 (수동)"]
    H --> I["9 GitHub 저장소 (저장소 소유자)"]
```

- 앱 정의를 먼저 지운다. 앱 Application 이 남아 있으면 자동 동기화(selfHeal)가 지운 리소스를 다시 만들려 한다.
- 테넌트 파일은 도구 객체(6~8)보다 먼저 지운다. 파일이 남아 있으면 누군가 `make provision`(기본 `TARGET=all`)을 적용할 때 프로비저너가 지운 객체를 다시 만든다.
- Argo CD 가 만든 Application 에는 리소스 finalizer(`resources-finalizer.argocd.argoproj.io`)가 없다(telos-gitops 의 ApplicationSet 템플릿 세 곳 모두). 그래서 ApplicationSet 이 Application 을 지워도 그 안의 리소스는 남는다(Argo CD 기본 동작). 2·4단계가 이것을 지운다.

## 2. 단계

`<t>` 는 테넌트 ID, `<a>` 는 앱 이름, `<target>` 은 대상 클러스터 ID(nhncloud `alpha-kr1`), `<mgmt>` 는 Management 클러스터 ID(nhncloud `mgmt-kr1`)다.

| 단계 | 대상 | 도구·방법 | 자동 여부 |
|---|---|---|---|
| 1 | 팀 배포 정의 저장소 `telos-gitops-<t>` 의 `apps/<a>/` | 사람이 삭제 PR 을 만들고 병합. ApplicationSet `tenant-<t>-apps` 가 Application `<t>-<a>-<target>` 을 지운다 | Application 삭제만 자동. 포털에는 앱 삭제 기능이 없다 |
| 2 | 대상 클러스터 앱 네임스페이스 `app-<t>-<a>` (안의 Deployment·Quota·NetworkPolicy·RoleBinding·ExternalSecret 함께) | `kubectl --context telos-<프로필>-<target> delete namespace app-<t>-<a>` | 수동 |
| 2 | Argo CD 감시 네임스페이스 목록 KV `clusters/<target>/argocd-namespaces` 의 `app-<t>-<a>` | 운영자 OpenBao 세션으로 항목을 빼서 다시 쓴다. 프로비저너는 이 목록에 더하기만 한다 | 수동 |
| 2 | Management `telos-jenkins/jenkins-casc-<t>-app-<a>` ConfigMap (앱 Job 조각) | `kubectl --context telos-<프로필>-<mgmt> -n telos-jenkins delete configmap jenkins-casc-<t>-app-<a>` | 수동 |
| 3 | `telos-gitops` 의 `tenants/<t>.yaml`, `iam/bindings/<t>.yaml` | 사람이 두 파일을 한 PR 로 지우고 병합(CODEOWNERS 리뷰). 포털은 등록 PR 만 만들고 삭제 PR 은 만들지 않는다(ADR 0032) | Application `build-<t>`, `tenant-<t>` 삭제만 자동 |
| 4 | Management 네임스페이스 `telos-build-<t>`, ConfigMap `telos-jenkins/jenkins-casc-<t>`, AppProject `telos-argocd/tenant-<t>`, ApplicationSet `telos-argocd/tenant-<t>-apps`, (nhncloud) 테넌트 TLS Certificate·PushSecret | `kubectl --context telos-<프로필>-<mgmt> delete ...` 로 하나씩 | 수동 |
| 4 | Management ExternalSecret `telos-argocd/repo-gitops-<t>` (Argo CD 저장소 읽기 키) | 같은 방법 | 수동 |
| 5 | Jenkins 폴더 `<t>` 와 cloud `build-<t>` | `jenkins-casc-<t>` 를 지운 뒤 Jenkins 설정 다시 불러오기에서 사라지는지 본다. JCasC 는 이미 만든 Job 을 지우지 않는다(2026-11-28 실측: 앱 조각 `jenkins-casc-team-prove-app-prove-connect` 를 지워도 multibranch Job `team-prove/prove-connect` 가 남았다). Jenkins 관리 화면에서 운영자가 지운다(포털 실행 계정 `telos-portal-ci-run` 은 삭제 권한이 없어 403) | 수동 |
| 6 | 대상 클러스터 ClusterSecretStore `openbao-<t>`, ExternalSecret `telos-kyverno/registry-pull-<t>`, ImageValidatingPolicy `telos-verify-<t>`, ClusterPolicy `telos-sbom-<t>` | 모두 라벨 `telos.io/tenant=<t>`, `telos.io/managed-by=telos-provisioner` 가 붙어 있다. `kubectl --context telos-<프로필>-<target> delete <종류> <이름>` | 수동 |
| 6 | 대상 클러스터 Gateway `public` 의 리스너 `tenant-<t>` 와 인증서(Certificate 또는 ExternalSecret, Secret `public-<t>-tls`) | 프로비저너가 필드 관리자 `telos-provisioner-tenant-<t>` 로 넣은 리스너다. 같은 필드 관리자로 리스너를 뺀 server-side apply 를 하거나 Gateway 를 직접 고친다 | 수동 |
| 7 | 레지스트리(Harbor) 프로젝트 `<t>` 와 그 robot(`ci-push`, `pull`) | Harbor 관리 화면(운영자). 저장소(이미지)를 먼저 지워야 프로젝트가 지워진다. 프로비저너 robot 은 프로젝트 삭제 권한이 없다 | 수동 |
| 8 | OpenBao `kv/tenants/<t>/` 전체(레지스트리·GitOps 저장소·소스 저장소 자격 증명), Transit 키 `cosign-<t>`, 정책 `eso-telos-<target>-<t>`, JWT 역할 `jwt-telos-<target>` 의 `eso-<t>`, (external TLS 일 때) `clusters/<target>/tls/public-<t>` | 운영자 OpenBao 세션. Transit 키는 `deletion_allowed` 를 켠 뒤에만 지워진다. 서명 키를 지우면 그 테넌트 이미지 서명 검증이 영구히 불가하다 | 수동 |
| 8 | Keycloak 그룹 `tenant-<t>` | Keycloak 관리 화면(운영자). 그룹을 지우면 구성원 소속도 사라진다 | 수동 |
| 9 | GitHub 저장소 `telos-gitops-<t>`, 앱 소스 저장소 | 저장소 소유자가 지운다. 저장소와 함께 deploy key 와 App 설치 대상이 사라진다 | 수동 |

## 3. 확인

| 확인 | 기대 결과 |
|---|---|
| Argo CD Application 목록에서 `build-<t>`, `tenant-<t>`, `<t>-*` | 없음 |
| 두 클러스터에서 라벨 `telos.io/tenant=<t>` 인 클러스터 범위 오브젝트, 네임스페이스 `telos-build-<t>`·`app-<t>-*` | 없음 |
| 포털 테넌트·대조 목록 | `<t>` 행 없음 |
| `make provision`(드라이런, `TARGET=all`) | `<t>` 가 대상에 없고 다른 테넌트 변경 0 |

## 4. 남는 위험

- 테넌트 ID 는 다시 쓸 수 있지만, 지우지 못한 객체가 있으면 같은 ID 로 다시 등록할 때 프로비저너가 그 객체를 "이미 있음" 으로 보고 그대로 쓴다. 위 확인을 마친 뒤에만 ID 를 다시 쓴다.
- 레지스트리 프로젝트와 서명 키를 지우면 그 테넌트 이미지의 배포 근거가 사라진다. 실제 팀에는 이 런북을 쓰지 않는다(팀 삭제는 설계 범위 밖).
