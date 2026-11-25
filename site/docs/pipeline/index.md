---
title: 표준 파이프라인
sidebar_position: 1
description: 모든 사용자 앱이 같은 단계를 따르는 CI/CD 표준
---

# 표준 파이프라인

Telos 에서는 **모든 앱이 같은 파이프라인**을 탑니다. 앱마다 다른 것은 툴체인(gradle, maven, go, npm, pnpm)과 앱 이름뿐입니다. 레지스트리 주소, 자격 증명, 배포 정의 저장소는 플랫폼이 넣어 줍니다.

```mermaid
flowchart TB
    subgraph CI ["모든 브랜치"]
        direction LR
        C["Checkout"] --> T["Test"] --> P["Package"] --> I["Image (amd64 + arm64)"]
    end
    I --> G{"main 브랜치 빌드?"}
    G -->|"예"| PU["push, 서명, SBOM"]
    G -->|"아니오"| X["이미지 빌드만 (push 없음)"]
    PU --> R["Record"]
    R --> PB{"autoDeploy?"}
    PB -->|"true"| GC["배포 정의 커밋 (Alpha)"]
    PB -->|"false"| W["포털 배포 버튼으로 커밋"]
    GC --> CD["Argo CD 동기화"]
```

## 단계

| 단계 | 하는 일 | 앱이 준비할 것 |
|---|---|---|
| Checkout | 소스를 받고 커밋 SHA, 빌드 시각, 빌드 태그(`<브랜치>-<UTC 시각>-<sha7>`)를 정합니다 | 없음 |
| Test | 툴체인의 테스트 명령을 돌리고 JUnit 결과를 모읍니다 | 테스트가 통과하는 저장소 |
| Package | 실행 산출물을 만듭니다 (JAR, 바이너리, 정적 파일) | 툴체인 표준 명령으로 빌드되는 저장소 |
| Image | Dockerfile 로 `linux/amd64`, `linux/arm64` 두 아키텍처 이미지를 만듭니다 | [Dockerfile](./build-files.md#dockerfile) |
| 서명·SBOM | push 한 digest 에 서명과 SBOM(CycloneDX)을 붙입니다 | 없음 |
| 취약점 스캔 | push 되면 레지스트리(Harbor Trivy)가 자동으로 스캔합니다. 파이프라인 단계가 아니며 빌드를 막지 않습니다 | 없음 |
| Record | 이미지·digest·커밋·빌드 ID 를 빌드 기록으로 남깁니다 | 없음 |
| Publish | `autoDeploy: true` 면 Alpha 배포 정의에 digest 를 커밋합니다 | `app.yaml` 의 `autoDeploy` |

툴체인별 명령과 버전은 [툴체인과 버전](./toolchains.md)에 있습니다.

## 브랜치 규칙

| 브랜치 | 테스트·이미지 빌드 | 레지스트리 push, 서명 | 배포 정의 커밋 |
|---|---|---|---|
| `main` | 함 | 함 | `autoDeploy: true` 일 때 |
| 그 밖의 브랜치, PR | 함 | 안 함 | 안 함 |

- 게시 자격 증명은 **`main` 브랜치 빌드의 게시 단계에만** 잠깐 주어집니다. 판단은 Jenkins 가 실제 SCM 브랜치로 하므로, Jenkinsfile 에서 브랜치 이름 변수를 바꿔도 우회되지 않습니다.
- 빌드는 **포털의 "빌드 실행"** 으로 시작합니다. 지금은 push 만으로 빌드가 자동으로 시작되지 않습니다. 포털은 `main` 브랜치를 빌드합니다.

## 배포와 되돌리기

- **자동 배포(`autoDeploy: true`)**: `main` 빌드가 성공하면 게시 단계가 Alpha 배포 정의(`envs/<Alpha>/values-image.yaml`)에 digest 를 커밋합니다. Argo CD 가 그 변경을 가져가 배포합니다.
- **수동 배포(`autoDeploy: false`)**: 이미지는 레지스트리에 남고, 포털의 "배포" 가 같은 커밋을 만듭니다.
- **순서 역전 방지**: 늦게 끝난 오래된 빌드가 새 배포를 덮지 않습니다. 배포 정의의 현재 커밋이 이번 커밋의 조상이 아니면 커밋하지 않습니다. 그래서 소스 저장소의 `main` 이력을 다시 쓰면(force push) 게시가 실패합니다.
- **되돌리기**: 포털의 롤백이 배포 정의의 게시 커밋을 되돌립니다. 다시 빌드하지 않습니다.
- 파이프라인은 Argo CD 를 직접 호출하지 않습니다. CI 에는 배포 권한이 없습니다.

## 다음

1. [서비스 등록하기](./onboarding.md): 저장소 준비부터 첫 배포까지
2. [Jenkinsfile 과 Dockerfile](./build-files.md): 최소 작성법과 예시
3. [툴체인과 버전](./toolchains.md)
