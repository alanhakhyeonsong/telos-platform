---
title: 툴체인과 버전
sidebar_position: 4
description: 플랫폼이 제공하는 gradle, maven, go, npm, pnpm 빌드 환경과 버전
---

# 툴체인과 버전

빌드는 팀별 빌드 공간에서 빌드마다 새로 뜨는 Pod 안에서 돕니다. 툴체인 컨테이너 이미지는 **digest 로 고정**되어 있어, 같은 커밋은 같은 도구 버전으로 빌드됩니다.

:::info 기준
2026-11-25 기준 값입니다. 이미지 digest 는 분기마다 갱신하고, 바뀌면 이 페이지도 갱신합니다.
:::

## 제공 버전

| `type` | 빌드 이미지 | 언어·런타임 버전 | 빌드 도구 버전 |
|---|---|---|---|
| `gradle` | `eclipse-temurin:25-jdk` | JDK 25.0.5+8 (Temurin) | **저장소의 Gradle wrapper 가 정합니다** (`gradle/wrapper/gradle-wrapper.properties`). 검증한 버전: Gradle 9.9.1 |
| `maven` | `eclipse-temurin:25-jdk` | JDK 25.0.5+8 (Temurin) | **저장소의 Maven wrapper 가 정합니다** (`.mvn/wrapper/maven-wrapper.properties`). `./mvnw` 필수 |
| `go` | `golang:1.27` | Go 1.27.4 | `go.mod` 의 `go`·`toolchain` 지시자 |
| `npm` | `node:26` | Node.js 26.13.1 | 이미지에 포함된 npm |
| `pnpm` | `node:26` | Node.js 26.13.1 | `package.json` 의 `packageManager` (예: `"pnpm@10.x.y"`). corepack 으로 그 버전을 씁니다 |

- JDK 는 25 하나입니다. 앱의 `toolchain`·`release` 설정을 25 이하로 두면 됩니다. 실행 이미지(JRE)도 25 를 권장합니다.
- Gradle·Maven 은 wrapper 가 버전을 고정하므로 **팀이 고릅니다.** wrapper 가 없으면 빌드가 실패합니다.
- Node 25 부터 corepack 이 Node 배포본에서 빠졌습니다. pnpm 빌드는 corepack 이 없으면 사용자 영역에 설치한 뒤 `packageManager` 버전을 씁니다.

## 툴체인별 명령

| `type` | Test | Package | JUnit 결과 |
|---|---|---|---|
| `gradle` | `./gradlew --no-daemon test` | `./gradlew --no-daemon bootJar -x test` | `build/test-results/test/*.xml`. **비면 실패** |
| `maven` | `./mvnw -B test` | `./mvnw -B -DskipTests package` | `target/surefire-reports/*.xml`. **비면 실패** |
| `go` | `go test ./...` | `go build ./...` | `test-results/**/*.xml` 이 있으면 수집 |
| `npm` | `npm ci && npm test` | `npm run build --if-present` | `test-results/**/*.xml` 이 있으면 수집 |
| `pnpm` | `pnpm install --frozen-lockfile && pnpm test` | `pnpm run --if-present build` | `test-results/**/*.xml` 이 있으면 수집 |

- 성패는 명령 종료 코드로 판단합니다. go·npm·pnpm 은 JUnit 리포터를 강제하지 않지만, `test-results/` 아래 XML 을 남기면 포털과 Jenkins 에서 결과를 볼 수 있습니다.
- gradle 은 `bootJar` 를 부르므로 Spring Boot 플러그인이 있는 프로젝트를 전제로 합니다.
- npm 은 `package-lock.json`, pnpm 은 `pnpm-lock.yaml` 이 있어야 합니다(잠금 파일 기준 설치).

## 빌드 환경

| 항목 | 값 |
|---|---|
| 이미지 아키텍처 | `linux/amd64`, `linux/arm64` 두 개를 한 번에 (index digest) |
| 실행 사용자 | 빌드 명령은 비 root (UID·GID 1000)로 돕니다. 쓰기는 작업 공간, `$HOME`, `/tmp` 에 합니다. `apt-get install` 같은 시스템 설치는 되지 않습니다 |
| 이미지 빌더 | BuildKit (rootless) |
| 빌드 제한 시간 | 30분 |
| 빌드 메모리 | 툴체인 기본값 (gradle 2560Mi). 큰 빌드는 `buildMemory` 로 올립니다 |
| 테스트 DB | `services: ['postgres']` 로 PostgreSQL 18 사이드카 |
| SBOM | Syft 로 CycloneDX 생성, 이미지에 첨부 (`main` 빌드) |
| 빌드 기록 보관 | 30개 |
| 의존성 미러·빌드 캐시 | 아직 없음. 빌드마다 공개 저장소에서 받습니다 |

