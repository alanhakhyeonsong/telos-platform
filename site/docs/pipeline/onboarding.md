---
title: 서비스 등록하기
sidebar_position: 2
description: 소스 저장소 준비, GitHub App 설치, 포털 저장소 연결, 첫 빌드와 배포
---

# 서비스 등록하기

사용자 서비스를 Telos 에 올리는 순서입니다. 사람 토큰이나 도구 계정을 만들 일은 없습니다. 저장소 접근 키는 플랫폼이 저장소마다 따로 만들어 붙입니다.

```mermaid
sequenceDiagram
    participant O as 저장소 소유자
    participant G as GitHub
    participant A as 팀 관리자 (포털)
    participant T as 팀 배포 정의 저장소
    participant P as 프로비저너
    participant D as 개발자 (포털)

    O->>G: 1. 소스 저장소 준비 (main, Jenkinsfile, Dockerfile)
    O->>G: 2. 플랫폼 GitHub App 을 저장소에 설치
    A->>T: 3. 포털 "저장소 연결" 이 apps/앱/ PR 생성
    A->>T: 4. PR 검토, 병합
    P->>G: 5. 읽기 전용 deploy key 등록
    P->>P: 5. Jenkins Job, 앱 네임스페이스, 레지스트리 준비
    D->>D: 6. 포털 "빌드 실행", 배포 확인
```

## 1. 소스 저장소 준비

| 항목 | 요구 |
|---|---|
| 위치 | GitHub 저장소. 지금 검증 환경은 플랫폼 GitHub App 이 설치된 계정의 저장소만 연결할 수 있습니다 |
| 기본 브랜치 | `main`. 배포는 `main` 빌드만 합니다 |
| `Jenkinsfile` | 저장소 루트 (한 저장소에 앱이 여럿이면 앱별 경로) |
| `Dockerfile` | 이미지 빌드 컨텍스트(기본 저장소 루트)에 둡니다 |
| 툴체인 파일 | gradle 은 `gradlew`, maven 은 `mvnw`, npm 은 `package-lock.json`, pnpm 은 `pnpm-lock.yaml` 과 `packageManager`, go 는 `go.mod` |
| 상태 확인 경로 | 웹 서비스는 `/healthz`(살아 있음), `/readyz`(요청 받을 준비)를 응답해야 합니다 |

작성법은 [Jenkinsfile 과 Dockerfile](./build-files.md)에 있습니다.

### main 브랜치 보호 (권장)

GitHub 저장소 Settings → Branches(또는 Rules → Rulesets)에서 `main` 에 아래를 겁니다.

- PR 을 거쳐서만 병합 (Require a pull request before merging)
- force push 금지, 브랜치 삭제 금지

force push 로 `main` 이력이 바뀌면 순서 역전 검사가 이전 배포 커밋을 찾지 못해 게시가 실패합니다. 플랫폼은 저장소 연결 때 보호 여부를 확인하도록 설계했지만, 지금 검증 환경은 이 확인을 끈 상태입니다.

## 2. GitHub App 설치

플랫폼은 GitHub App 두 개를 씁니다. 사람 토큰 대신 App 이 저장소별 권한으로 일합니다.

| App | 설치할 저장소 | 하는 일 | 권한 |
|---|---|---|---|
| 프로비저너 App | 앱 소스 저장소, 팀 배포 정의 저장소 | 저장소 확인, `main` 보호 확인, deploy key 등록 | Administration 읽기·쓰기, Contents 읽기 |
| 포털 App | 팀 배포 정의 저장소 | 저장소 연결 PR, 롤백 커밋 | 배포 정의 저장소 쓰기 |

설치 방법:

1. App 설정 화면에서 **Install App** → 계정 옆 **Install**(이미 설치했으면 **Configure**)
2. **Only select repositories** 를 고르고 새 소스 저장소를 추가합니다
3. 저장소 전체 허용(All repositories)은 쓰지 않습니다

App 이 설치되지 않은 저장소는 플랫폼이 연결 단계에서 멈추고 "App 미설치"로 알려 줍니다.

## 3. 포털에서 저장소 연결

**팀 관리자(team-admin)** 가 포털의 **저장소 연결** 화면에서 합니다. 한 화면에 질문 하나씩 묻습니다.

| 질문 | 입력 | 결과 |
|---|---|---|
| 팀 | 내가 관리하는 팀 | 팀 배포 정의 저장소 |
| 저장소 | `owner/name` 또는 저장소 주소 | `app.yaml` 의 `source.repo` |
| 앱 이름 | 소문자·숫자·`-` (저장소 이름에서 제안) | `apps/<앱>/`, 레지스트리 저장소 이름, Job 이름 |
| 종류 | 웹 서비스 / 백그라운드 작업 | 웹 서비스면 주소가 열립니다 |
| 포트 | 웹 서비스가 듣는 포트 (기본 8080) | `containerPort` |
| 자동 배포 | 켜기 / 끄기 | `autoDeploy` |

마지막에 포털이 팀 배포 정의 저장소에 **PR** 을 엽니다. PR 에는 `apps/<앱>/app.yaml`, `apps/<앱>/values.yaml`, 환경별 `apps/<앱>/envs/<환경>/values.yaml`(빈 값)이 들어갑니다.

```yaml title="apps/<앱>/app.yaml"
chart:
  version: <차트 버전>       # 표준 앱 차트 버전 (포털이 채움)
autoDeploy: true            # main 빌드 성공 시 Alpha 배포 정의 자동 커밋
environments:
  - clusterId: alpha        # 첫 항목이 자동 배포 대상, 나머지는 승격 PR
owners:
  - <팀>
source:
  repo: git@github.com:<owner>/<repo>.git
  # jenkinsfile: services/api/Jenkinsfile   # 한 저장소에 앱이 여럿일 때만
```

```yaml title="apps/<앱>/values.yaml (포털이 만든 값)"
workload:
  type: service
containerPort: 8080
route:
  enabled: true             # https://<앱>.<팀>.apps.<도메인>
```

`values.yaml` 은 팀이 고치는 파일입니다. 필요한 값을 PR 로 더합니다. 키 목록은 표준 앱 차트 values 에 있습니다.

```yaml title="apps/<앱>/values.yaml (예: 자원과 환경 변수를 더한 모양)"
workload:
  type: service
  replicas: 1
containerPort: 8080
resources:
  requests: { cpu: 100m, memory: 320Mi }
  limits: { memory: 512Mi }   # CPU limit 은 두지 않습니다
route:
  enabled: true
env:
  JAVA_TOOL_OPTIONS: "-XX:MaxRAMPercentage=75"
```

`envs/<환경>/values-image.yaml` 은 게시·승격 단계만 씁니다. 사람이 고치지 않습니다.

## 4. PR 병합

팀에서 PR 을 검토하고 병합합니다. 포털의 연결 상세 화면에서 PR 상태를 볼 수 있습니다.

## 5. 플랫폼 준비 (프로비저너)

병합 뒤 프로비저너가 팀 배포 정의 저장소를 읽고 아래를 만듭니다.

- 소스 저장소의 **읽기 전용 deploy key** (Jenkins 가 소스를 받을 때만 씀)
- Jenkins **multibranch Job** `<팀>/<앱>`
- 대상 클러스터의 **앱 네임스페이스** `app-<팀>-<앱>` 과 쿼터·네트워크 정책·이미지 pull 계정
- 이미지가 아직 없으면 **첫 `main` 빌드**

:::note 검증 환경
지금 검증 환경에서는 프로비저너를 운영자가 실행합니다. PR 을 병합한 뒤 운영자에게 알려 주세요.
:::

## 6. 첫 빌드와 확인

1. 포털 앱 상세의 **빌드** 탭에서 **빌드 실행** (developer 이상)
2. 빌드 로그에서 단계 진행을 봅니다. 실패하면 실패한 단계와 로그가 보입니다
3. `autoDeploy: true` 면 빌드 성공 뒤 배포 기록이 **빌드 성공 → 배포 정의 반영 → 배포 정상** 순으로 바뀝니다. "배포 정상"은 Argo CD 가 Synced·Healthy 를 보고한 상태입니다
4. 웹 서비스는 `https://<앱>.<팀>.apps.<도메인>` 에서 응답을 확인합니다
5. 런타임 탭에서 Pod 상태, 이벤트, 최근 로그를 봅니다
6. 이미지 탭에서 digest, 서명·SBOM, **취약점 요약**을 봅니다. Alpha 는 취약점이 있어도 배포를 막지 않고 표시만 합니다

## 자주 막히는 곳

| 증상 | 원인 | 할 일 |
|---|---|---|
| 연결 단계가 "App 미설치"로 멈춤 | 소스 또는 배포 정의 저장소에 App 미설치 | 2장대로 저장소 추가 |
| Test 단계에서 JUnit 결과 없음으로 실패 (gradle, maven) | 테스트가 하나도 없거나 결과 경로가 표준과 다름 | 테스트 추가, 표준 경로 사용 |
| Image 단계에서 `COPY` 실패 | Package 산출물 경로와 Dockerfile 경로가 다름 | Dockerfile 의 경로를 툴체인 산출물에 맞춤 |
| Pod 가 `CreateContainerConfigError` | 이미지가 루트 사용자로 실행 | Dockerfile 에 숫자 UID 의 `USER` 지정 |
| Pod 가 준비되지 않음 | `/readyz` 가 없거나 포트가 다름 | 상태 확인 경로와 `containerPort` 확인 |
| 게시가 "소스 이력에 없음"으로 실패 | `main` 이력을 force push 로 바꿈 | 운영자에게 문의. 이후 `main` 보호 |
