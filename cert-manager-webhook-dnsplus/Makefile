# cert-manager DNS-01 webhook 솔버 (ADR 0025). 사용법은 README.md
IMAGE ?= ghcr.io/alanhakhyeonsong/telos-cert-manager-webhook-dnsplus
VERSION ?= 0.1.0

.PHONY: test vet image

test:
	go test ./...

vet:
	go vet ./...
	go vet -tags conformance ./...

# push 하지 않는다. push 는 README.md 의 명령으로 사람이 한다
image:
	docker buildx build --platform linux/amd64 -t $(IMAGE):$(VERSION) --load .
