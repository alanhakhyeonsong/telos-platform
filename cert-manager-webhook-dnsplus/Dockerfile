# cert-manager DNS-01 webhook 솔버 (NHN Cloud DNS Plus, ADR 0025)
# 대상 노드(NKS)는 amd64 다. Mac(arm64)에서는 buildx 로 --platform linux/amd64 를 준다 (README.md).
# 기반 이미지는 태그와 digest 로 고정한다. 올릴 때는 두 값을 함께 바꾼다.

FROM --platform=$BUILDPLATFORM golang:1.27.4-trixie@sha256:0f82c58710c405cc012da2fbd2b04bde9ced20392a89f66062822d711d7d6b4b AS build
ARG TARGETOS=linux
ARG TARGETARCH=amd64
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
# 단위 시험을 통과해야 이미지가 만들어진다
RUN CGO_ENABLED=0 go test ./...
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
    go build -trimpath -ldflags="-s -w" -o /out/webhook .

# distroless static nonroot (uid 65532). 태그 nonroot 를 digest 로 고정한다 (2026-11-25 조회)
FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /out/webhook /webhook
USER 65532:65532
ENTRYPOINT ["/webhook"]
