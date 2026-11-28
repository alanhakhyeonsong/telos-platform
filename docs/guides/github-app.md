# 프로비저너 GitHub App 준비 가이드

프로비저너(5-4)가 GitHub 저장소에 연결할 때 쓰는 GitHub App 을 만들고 설치하는 방법이다. 설계 근거는 [ADR 0022](../adr/0022-provisioner-machine-identity-and-github-app.md), design.md §3.14.1 이다. 이 문서는 2026-11-23 GitHub 화면 기준이다.

## 1. 목적

- 프로비저너가 사람 토큰 없이 저장소 연결 확인, `main` 보호 확인, deploy key 등록을 한다.
- App 은 사람이 고른 저장소에만 닿는다.
- 개인키는 프로필 상태 디렉토리와 OpenBao 에만 둔다.

## 2. 흐름

```mermaid
sequenceDiagram
    participant H as "운영자 (GitHub 화면)"
    participant G as "GitHub"
    participant S as "프로필 상태 디렉토리"
    participant A as "Ansible (make configure)"
    participant B as "OpenBao"
    participant P as "프로비저너"
    H->>G: "1. App 생성, 개인키 발급"
    G-->>S: "2. 개인키 .pem (0600)"
    H->>G: "3. 저장소 선택 설치"
    A->>B: "4. appId, privateKey 를 kv/platform/provisioner/source-control 에"
    P->>B: "5. AppRole telos-provisioner 로 읽기"
    P->>G: "6. App JWT, 저장소별 설치 조회, 설치 토큰"
```

## 3. App 만들기 (한 번)

1. GitHub 계정 Settings → Developer settings → GitHub Apps → New GitHub App.
2. 아래 값으로 채운다. 표에 없는 항목은 기본값 그대로 둔다.

| 항목 | 값 |
|---|---|
| GitHub App name | `telos-provisioner-<프로필>` (예: `telos-provisioner-local`). GitHub 전체에서 겹치면 안 된다 |
| Homepage URL | `telos-platform` 저장소 주소 |
| Webhook | Active 해제 |
| Repository permissions | Administration: Read and write, Contents: Read-only. Metadata 는 Read-only 로 자동 지정된다. 나머지는 No access |
| Organization·Account permissions | 모두 No access |
| Where can this GitHub App be installed? | Only on this account |

3. Create GitHub App 을 누르고 App ID 를 적는다.
4. 왼쪽 메뉴 Credentials → Key pairs → New key 로 개인키를 받는다. 받은 파일을 아래 경로로 옮긴다.

```bash
mv ~/Downloads/<app-slug>.<날짜>.private-key.pem ~/.telos/local/secrets/github-app-telos-provisioner-local.pem
chmod 600 ~/.telos/local/secrets/github-app-telos-provisioner-local.pem
```

5. 받은 키가 GitHub 화면의 지문과 같은지 본다. 화면에 `SHA256:<지문>` 으로 나오는 값과 아래 출력이 같아야 한다.

```bash
openssl rsa -in ~/.telos/local/secrets/github-app-telos-provisioner-local.pem -pubout -outform DER 2>/dev/null \
  | openssl sha256 -binary | openssl base64
```

6. `profiles/<프로필>/provisioner.yaml` 의 `sourceControl.github.appId`, `appSlug`, `privateKeyFile` 을 맞춘다.

## 4. 저장소에 설치 (저장소가 늘 때마다)

1. App 설정 화면 → Install App → 계정 옆 Install(이미 설치했으면 Configure).
2. Only select repositories 를 고르고 대상 저장소를 추가한다.

| 저장소 | 필요한 이유 |
|---|---|
| `telos-gitops` | 프로비저너가 `tenants/*.yaml` 을 읽는다 (private) |
| 테넌트 GitOps 저장소 (`telos-gitops-<tenant>`) | Argo CD 읽기, CI 게시 deploy key 등록 |
| 앱 소스 저장소 | Jenkins 읽기 deploy key 등록 |

- 플랫폼 테넌트 저장소 `telos-gitops-platform`(포털 배포 값)과 소스 `telos-portal` 도 같은 규칙이다. 테넌트 GitOps 저장소를 빼먹으면 프로비저너가 `GITOPS_REPOSITORY` 단계에서 `SCM_APP_NOT_INSTALLED` 로 멈춘다(2026-11-24).
- 포털 App(`telos-portal-local`, 5-5)은 별개 App 이다. 저장소 연결 PR·롤백 커밋을 하므로 **테넌트 GitOps 저장소**(`telos-gitops-<tenant>`, `telos-gitops-platform`)에 설치한다. 소스 저장소에는 설치하지 않는다.
- 포털 App 은 플랫폼 카탈로그 `telos-gitops` 에도 설치한다(2026-11-28, [ADR 0032](../adr/0032-portal-platform-catalog-pull-requests.md)). 포털 팀 등록이 `portal/register-tenant-<id>` 브랜치와 PR(`tenants/<id>.yaml`, `iam/bindings/<id>.yaml`)을 연다. 권한은 테넌트 저장소 설치와 같다(Contents·Pull requests 쓰기, Metadata 읽기). 병합은 사람이 한다(main 보호, CODEOWNERS). 빠지면 등록 요청이 503 `CATALOG_WRITE_UNAVAILABLE` 이고 테넌트 목록은 AppProject 행만 보인다.
- `telos-platform` 에도 설치한다(2026-11-28, 계획 `infra-solver-backup-drift` S). DNS-01 솔버가 플랫폼 테넌트 빌드 전용 앱(`platform/cert-manager-webhook-dnsplus`)이고 소스가 이 저장소라, 프로비저너가 Jenkins 읽기 deploy key 를 등록한다(앱 소스 저장소와 같은 규칙). 빠지면 그 앱의 `SOURCE_REPOSITORY` 단계가 `SCM_APP_NOT_INSTALLED` 로 멈춘다.
- 설치 ID 는 적지 않아도 된다. 프로비저너가 저장소마다 조회한다.

## 5. OpenBao 로 옮기기

```bash
source profiles/local/env.sh
make configure
```

`secrets_handoff` 가 개인키 파일이 0600 인지 확인하고 `kv/platform/provisioner/source-control` 에 쓴다. 파일이 없거나 권한이 다르면 멈춘다.

## 6. 확인

| 확인 | 기대 결과 |
|---|---|
| App JWT 로 `GET /repos/<owner>/<repo>/installation` | 설치한 저장소 200, 설치하지 않은 저장소 404 |
| 설치 토큰으로 `GET /installation/repositories` | 고른 저장소만 나온다 |
| 설치 토큰으로 `GET /repos/<owner>/<repo>/keys` | 200 (deploy key 목록) |
| `kv/metadata/platform/provisioner` 목록 (운영자) | `source-control` |
| ESO 플랫폼 스토어로 `platform/provisioner/source-control` ExternalSecret | 403 `permission denied` 로 거부 (대조군 `platform/source-control/pipeline-library` 는 동기화) |

토큰은 `curl -K -` 나 0600 헤더 파일로만 넘긴다. 명령행 인자에 넣지 않는다.

## 7. 키 교체와 사고 대응

| 경우 | 할 일 |
|---|---|
| 정기 교체 | Credentials 에서 New key 로 새 키를 받고 3장 4~5번, `make configure` 로 KV 갱신, 프로비저너 재시작 뒤 옛 키를 Delete |
| 개인키 유출 의심 | 바로 옛 키를 Delete(그 키로 받은 설치 토큰은 1시간 안에 만료), 새 키 발급과 KV 갱신, 그 사이 deploy key 목록에 모르는 키가 생겼는지 저장소마다 확인 |
| 저장소에 App 이 안 보임 | 설치 화면의 저장소 목록 확인. 프로비저너는 `SCM_APP_NOT_INSTALLED` 로 멈춘다 |
