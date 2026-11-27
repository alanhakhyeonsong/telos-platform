---
title: Jenkinsfile 과 Dockerfile
sidebar_position: 3
description: 표준 파이프라인용 최소 Jenkinsfile 과 Dockerfile 작성법, 툴체인별 예시
---

# Jenkinsfile 과 Dockerfile

## Jenkinsfile

Jenkinsfile 은 **한 줄**입니다. 단계, 빌드 Pod, 자격 증명, 게시는 플랫폼 공유 라이브러리가 맡습니다.

```groovy title="Jenkinsfile"
@Library('telos') _
telosPipeline(type: 'gradle', app: 'my-api')
```

| 인자 | 필수 | 값 | 설명 |
|---|---|---|---|
| `type` | 예 | `gradle` · `maven` · `go` · `npm` · `pnpm` | 툴체인 ([버전](./toolchains.md)) |
| `app` | 예 | 소문자·숫자·`-` | 포털에 연결한 앱 이름과 같아야 합니다 |
| `dir` | 아니오 | 저장소 안 경로 (기본 `.`) | 테스트·패키징 명령을 돌릴 위치 |
| `context` | 아니오 | 저장소 안 경로 (기본 `dir`) | 이미지 빌드 컨텍스트이자 `Dockerfile` 위치 |
| `services` | 아니오 | `['postgres']` | 테스트용 PostgreSQL 18 사이드카 |
| `buildMemory` | 아니오 | `1Gi` ~ `16Gi` | 큰 빌드만 올립니다. 팀 빌드 쿼터 안이어야 합니다 |
| `alsoPublish` | 아니오 | 앱 이름 목록 (예: `['my-worker']`) | 같은 이미지를 같은 팀의 다른 앱에도 배포합니다. 그 앱의 배포 정의(`apps/<앱>/app.yaml`)가 있어야 합니다 |

- Jenkinsfile 에 `stage`, `agent`, `credentials` 를 직접 쓰지 않습니다. 쓰더라도 게시 자격 증명에는 닿지 않습니다.
- 빌드 Pod 에는 Docker 가 없어 **Testcontainers 를 쓸 수 없습니다.** DB 시험이 필요하면 `services: ['postgres']` 를 씁니다. 테스트에는 `TELOS_TEST_POSTGRES_URL`, `TELOS_TEST_POSTGRES_USER` 가 넘어갑니다(127.0.0.1, 비밀번호 없음).

### 한 저장소에 앱이 여럿일 때

앱마다 Jenkinsfile 을 두고, 포털 연결 뒤 `app.yaml` 의 `source.jenkinsfile` 로 경로를 줍니다.

```groovy title="backend/Jenkinsfile"
@Library('telos') _
telosPipeline(type: 'gradle', app: 'shop-api', context: 'backend', services: ['postgres'])
```

```groovy title="frontend/Jenkinsfile"
@Library('telos') _
telosPipeline(type: 'npm', app: 'shop-web', dir: 'frontend')
```

## Dockerfile

이미지는 Package 단계 **산출물을 담기만** 하는 것을 기본으로 합니다. 소스 빌드는 이미 Test·Package 단계에서 끝났습니다.

### 꼭 지킬 것

| 규칙 | 이유 |
|---|---|
| **숫자 UID 로 `USER`** 를 지정합니다 (예: `USER 10001:10001`) | 앱 Pod 는 `runAsNonRoot` 로 뜹니다. 사용자 이름만 있으면 쿠버네티스가 루트가 아님을 확인하지 못해 컨테이너를 띄우지 않습니다 |
| 루트 파일시스템에 쓰지 않습니다. 임시 파일은 `/tmp` | 기본 `readOnlyRootFilesystem: true`, `/tmp` 만 쓰기 가능한 빈 볼륨입니다 |
| 1024 이상 포트를 듣습니다 (예: 8080) | 비특권 사용자는 낮은 포트를 열 수 없습니다 |
| `/healthz`, `/readyz` 를 응답합니다 (웹 서비스) | 표준 차트의 시작·살아 있음·준비 상태 확인 경로입니다 |
| 비밀값, 환경별 설정을 이미지에 넣지 않습니다 | 설정은 `values.yaml` 의 `env`·`config`, 비밀값은 플랫폼 비밀값 저장소에서 주입합니다 |
| 베이스 이미지는 **digest 로 고정**합니다 | 같은 커밋이 같은 이미지가 되게 합니다 |

### 권장

- **최종 단계에 `RUN` 을 두지 않습니다.** 이미지는 amd64·arm64 두 아키텍처로 만들어지므로, 최종 단계의 `RUN` 은 다른 아키텍처를 에뮬레이션해야 합니다. 산출물 `COPY` 만 있으면 에뮬레이션 없이 빌드됩니다.
- 파이프라인이 빌드 인자 `TELOS_SOURCE_SHA`, `TELOS_BUILD_ID`, `TELOS_BUILD_TIME` 을 넘깁니다. `ENV` 로 받아 두면 앱이 자기 버전을 알려 줄 수 있습니다(예: `/version`).
- 앱 로그는 표준 출력으로, 가능하면 JSON 한 줄씩 씁니다.

### gradle (Spring Boot)

Package 단계가 `./gradlew bootJar -x test` 로 `build/libs/<앱>.jar` 를 만듭니다. jar 이름을 고정하려면 `bootJar { archiveFileName = "<앱>.jar" }` 를 둡니다.

```dockerfile title="Dockerfile"
# syntax=docker/dockerfile:1
FROM eclipse-temurin:25-jre@sha256:<digest>

ARG TELOS_SOURCE_SHA=unknown
ARG TELOS_BUILD_ID=unknown
ARG TELOS_BUILD_TIME=unknown
ENV TELOS_SOURCE_SHA=${TELOS_SOURCE_SHA} \
    TELOS_BUILD_ID=${TELOS_BUILD_ID} \
    TELOS_BUILD_TIME=${TELOS_BUILD_TIME}

WORKDIR /app
COPY --chown=10001:10001 build/libs/my-api.jar /app/app.jar
USER 10001:10001
EXPOSE 8080
ENTRYPOINT ["java", "-XX:MaxRAMPercentage=75", "-jar", "/app/app.jar"]
```

Spring Boot Actuator 로 상태 확인 경로를 엽니다.

```properties title="application.properties"
management.endpoints.web.exposure.include=health
management.endpoint.health.probes.enabled=true
management.endpoint.health.group.liveness.additional-path=server:/healthz
management.endpoint.health.group.readiness.additional-path=server:/readyz
```

### maven (Spring Boot)

Package 단계가 `./mvnw -B -DskipTests package` 로 `target/` 에 jar 를 만듭니다. `pom.xml` 의 `<finalName>` 으로 이름을 고정하면 Dockerfile 이 단순해집니다. 저장소에 Maven wrapper(`./mvnw`)가 있어야 합니다.

```dockerfile title="Dockerfile"
# syntax=docker/dockerfile:1
FROM eclipse-temurin:25-jre@sha256:<digest>
WORKDIR /app
COPY --chown=10001:10001 target/my-api.jar /app/app.jar
USER 10001:10001
EXPOSE 8080
ENTRYPOINT ["java", "-XX:MaxRAMPercentage=75", "-jar", "/app/app.jar"]
```

### go

Package 단계의 `go build ./...` 는 컴파일 확인용이고, 빌드 노드 아키텍처 하나로만 만듭니다. 그래서 Go 는 **Dockerfile 에서 아키텍처별로 교차 컴파일**합니다. 빌드 단계를 `--platform=$BUILDPLATFORM` 으로 두면 `RUN` 이 빌드 노드 아키텍처에서 돌고, `GOARCH` 로 대상 아키텍처 바이너리를 만듭니다.

```dockerfile title="Dockerfile"
# syntax=docker/dockerfile:1
FROM --platform=$BUILDPLATFORM golang:1.27@sha256:<digest> AS build
ARG TARGETOS
ARG TARGETARCH
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath -o /out/app ./cmd/app

FROM gcr.io/distroless/static-debian12:nonroot@sha256:<digest>
COPY --from=build /out/app /app
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/app"]
```

### npm · pnpm (정적 웹)

Package 단계가 `npm run build`(pnpm 은 `pnpm run build`)로 `dist/` 를 만듭니다. 정적 파일은 아키텍처와 무관하므로 그대로 담습니다.

```dockerfile title="Dockerfile"
# syntax=docker/dockerfile:1
FROM nginxinc/nginx-unprivileged:1.30.6-alpine@sha256:<digest>
COPY nginx/nginx.conf /etc/nginx/nginx.conf
COPY dist/ /usr/share/nginx/html/
USER 101:101
EXPOSE 8080
ENTRYPOINT ["nginx", "-g", "daemon off;"]
```

`nginx.conf` 에서 8080 을 듣고, `/healthz`·`/readyz` 에 200 을 돌려주는 `location` 을 둡니다. 임시 파일 경로(`client_body_temp_path` 등)와 pid 파일은 `/tmp` 아래로 둡니다.

### npm · pnpm (Node 서버)

`node_modules` 에 네이티브 모듈이 있으면 빌드 노드 아키텍처로만 컴파일됩니다. 그대로 `COPY` 하면 다른 아키텍처 이미지에서 깨집니다. 네이티브 모듈이 없는 앱만 아래처럼 담고, 있으면 Go 예시처럼 Dockerfile 안에서 아키텍처별로 설치합니다.

```dockerfile title="Dockerfile"
# syntax=docker/dockerfile:1
FROM node:26-slim@sha256:<digest>
WORKDIR /app
COPY --chown=10001:10001 package.json package-lock.json ./
COPY --chown=10001:10001 node_modules/ ./node_modules/
COPY --chown=10001:10001 dist/ ./dist/
USER 10001:10001
ENV NODE_ENV=production
EXPOSE 8080
ENTRYPOINT ["node", "dist/server.js"]
```

:::info 검증 범위
gradle 경로는 샘플 앱과 포털로 클라우드 검증 환경에서 실측했습니다. npm(정적 웹)은 포털 웹으로 실측했습니다. maven, go, pnpm 과 Node 서버 예시는 같은 계약으로 설계했지만 아직 실측하지 않았습니다.
:::
