# cert-manager-webhook-dnsplus

cert-manager ACME DNS-01 webhook 솔버다. NHN Cloud DNS Plus 에 `_acme-challenge.` TXT 를 만들고 지운다 (ADR 0025).
구조는 [cert-manager/webhook-example](https://github.com/cert-manager/webhook-example) 을 따르고, 프레임워크는 `github.com/cert-manager/cert-manager v1.21.3` 의 `pkg/acme/webhook` 이다.

- 차트: `telos-gitops/charts/telos-cert-manager-webhook-dnsplus`
- 배포: `telos-gitops/clusters/mgmt-kr1/cert-manager-webhook-dnsplus` (mgmt-kr1 에만, 네임스페이스 `telos-cert-manager-dnsplus`)
- 이미지: `ghcr.io/alanhakhyeonsong/telos-cert-manager-webhook-dnsplus` (비공개, digest 로 배포)

```mermaid
flowchart LR
    CM["cert-manager 컨트롤러<br/>(telos-cert-manager)"] -->|"ChallengeRequest<br/>v1alpha1.acme.telos.io"| API["kube-apiserver<br/>(APIService)"]
    API -->|"HTTPS 443 → 8443"| W["솔버 Pod<br/>(telos-cert-manager-dnsplus)"]
    W -->|"get Secret dnsplus-appkey"| API
    W -->|"HTTPS 443"| DP["DNS Plus API v1.0<br/>zone telos-srep.cloud. 만"]
```

## 동작

| 요청 | 동작 |
|---|---|
| Present | 같은 이름 TXT 레코드 세트가 없으면 만든다(POST). 같은 값이 있으면 그대로 둔다. 다른 값만 있으면 값을 더해 수정한다(PUT). 와일드카드와 apex 를 함께 발급하면 같은 이름에 값이 둘 생긴다 |
| CleanUp | 이 챌린지 값만 뺀다(PUT). 남는 값이 없으면 그 `_acme-challenge.` TXT 레코드 세트만 지운다(`DELETE /zones/{zoneId}/recordsets?recordsetIdList=<id>`) |

API 경로와 요청·응답 형식은 `scripts/dnsplus-sync.py` 와 같다. TXT 값은 큰따옴표로 감싸 보내고, 비교할 때는 따옴표 유무를 무시한다.

## 격리 제한 (코드에서 강제, 단위 시험 있음)

- 허용 zone 은 상수 `telos-srep.cloud.` 하나다. `ResolvedZone` 이 다르면 거부한다. zone id 는 API zone 목록에서 이름이 정확히 같은 것만 쓴다.
- 이름은 `_acme-challenge.` 로 시작하고 허용 zone 으로 끝나야 한다. 사이 라벨은 일반 호스트 라벨만 받는다 (와일드카드, 빈 라벨 거부).
- 타입은 TXT 만 다룬다. 수정·삭제 직전에 API 가 돌려준 레코드 세트의 이름·타입을 한 번 더 확인한다.
- 챌린지 값은 base64url 문자만 받는다 (따옴표·공백 주입 방지).
- appkey 는 솔버 자기 네임스페이스(`POD_NAMESPACE`)의 Secret `dnsplus-appkey` 키 `appkey` 에서만 매 요청 읽는다 (교체가 바로 반영된다). Issuer `config` 로 Secret 을 가리킬 수 없다. `config` 는 선택이며 `ttl`(10~3600) 하나만 받고 모르는 필드는 거부한다.
- appkey 는 URL 경로에 들어가므로 HTTP 오류에서 URL 을 빼고, 남은 문자열도 마스킹한다.
- HTTP: 요청 타임아웃 15초, TLS 1.2 이상 검증, 5xx·429·네트워크 오류는 3회까지 재시도(0.5초부터 두 배). POST 는 중복 생성을 피하려고 429 일 때만 재시도한다.
- 같은 이름의 동시 챌린지는 프로세스 안 잠금으로 직렬화한다. 그래서 레플리카는 1 이다.

## 시험

```bash
cd telos-platform/cert-manager-webhook-dnsplus
make test   # go test ./...  (httptest 가짜 DNS Plus, 네트워크·자격 증명 없음)
make vet    # go vet, conformance 태그 포함
```

conformance 시험(`conformance_test.go`)은 실제 DNS Plus 에 `_acme-challenge.conformance.telos-srep.cloud.` TXT 를 만들고 지운다. 빌드 태그와 envtest 바이너리가 있어야 돈다.

```bash
# envtest 바이너리 경로 (setup-envtest 등으로 받은 etcd, kube-apiserver, kubectl)
export TEST_ASSET_ETCD=<...> TEST_ASSET_KUBE_APISERVER=<...> TEST_ASSET_KUBECTL=<...>
# appkey 는 셸 기록에 남기지 않는다
set -a; . "$HOME/.telos/nhncloud/dnsplus.env"; set +a
TEST_ZONE_NAME=telos-srep.cloud. go test -tags conformance -run TestConformance -v .
```

## 이미지 빌드 (Telos 파이프라인)

이미지는 Telos 파이프라인이 만든다 (ADR 0025 "빌드" 행, 계획 `infra-solver-backup-drift` S). 출처가 파이프라인 하나이고 서명·SBOM 이 붙는다.

```mermaid
flowchart LR
    J["Jenkins platform/cert-manager-webhook-dnsplus<br/>(main 빌드)"] -->|"push, 서명, SBOM"| H["Harbor<br/>platform/cert-manager-webhook-dnsplus"]
    H -->|"Mirror 단계<br/>digest 그대로 (.sig, .att 포함)"| G["GHCR<br/>telos-cert-manager-webhook-dnsplus"]
    O["운영자"] -->|"digest 커밋"| V["telos-gitops<br/>clusters/mgmt-kr1/cert-manager-webhook-dnsplus/values.yaml"]
    G -->|"ghcr-pull"| P["솔버 Pod"]
```

- Jenkinsfile 은 이 디렉토리의 `Jenkinsfile` 이다: `telosPipeline(type: 'go', app: 'cert-manager-webhook-dnsplus', dir: 'cert-manager-webhook-dnsplus', mirror: true)`.
- Job 은 플랫폼 테넌트의 **빌드 전용 앱**이다 (`telos-gitops-platform/apps/cert-manager-webhook-dnsplus/app.yaml`, `environments: []`, `autoDeploy: false`). 프로비저너가 Jenkins Job 과 이 저장소 읽기 deploy key 를 만들고, ApplicationSet 은 Application 을 만들지 않는다. 솔버는 APIService 와 kube-system RoleBinding 이 있어 표준 앱 차트로 배포할 수 없다.
- 빌드는 자동으로 돌지 않는다. 솔버를 바꾸면 포털이나 Jenkins 에서 `main` 빌드를 건다. 빌드는 amd64·arm64 두 아키텍처다.
- 보호 브랜치 빌드의 Mirror 단계가 Harbor 에 게시·서명한 digest 를 GHCR 로 그대로 복사한다 (`pipeline-library/resources/io/telos/oci-mirror.sh`). 대상 저장소는 Jenkins Controller 환경 `TELOS_MIRROR_TARGETS`(telos-gitops Jenkins values)에서만 정하고, 쓰기 토큰은 OpenBao `kv/platform/container-registry/ghcr-mirror` 다(Ansible 이 `$HOME/.telos/nhncloud/ghcr-mirror.env` 에서 넣는다). 빌드 기록의 `mirror.json` 에 digest 가 있다.
- 배포는 GHCR digest 를 쓴다. 부트스트랩은 인증서가 나오기 전, 즉 Harbor 가 뜨기 전에 솔버를 받아야 하기 때문이다. 새 digest 는 운영자가 `telos-gitops/clusters/mgmt-kr1/cert-manager-webhook-dnsplus/values.yaml` 의 `image.digest` 에 커밋한다 (봇은 플랫폼 저장소에 쓰지 않는다). 태그로 배포하지 않는다.
- 어드미션 서명 검증은 솔버에 걸지 않는다 (재구축하면 OpenBao Transit 키가 바뀌고, 부트스트랩 구성요소가 검증에 막히면 재구축 전체가 멈춘다). 서명은 출처 확인용이다:

```bash
# 플랫폼 공개키는 OpenBao transit/keys/cosign-platform 의 최신 버전 (운영자 읽기)
cosign verify --key cosign-platform.pub --insecure-ignore-tlog \
  ghcr.io/alanhakhyeonsong/telos-cert-manager-webhook-dnsplus@<digest>
```

### 비상 절차: 최초 1회 수동 빌드 (운영자 Mac)

Harbor·Jenkins 가 한 번도 뜬 적 없는 새 환경이고 GHCR 에 쓸 수 있는 digest 도 없을 때만 쓴다. 서명·SBOM 이 없으므로 파이프라인이 돌면 바로 파이프라인 digest 로 바꾼다. 2026-11-25 첫 이미지(`0.1.0`)가 이 방법이었다.

```bash
cd telos-platform/cert-manager-webhook-dnsplus
IMAGE=ghcr.io/alanhakhyeonsong/telos-cert-manager-webhook-dnsplus
VERSION=0.1.0

# GHCR 로그인: write:packages 토큰을 0600 파일에서 표준 입력으로 넘긴다 (명령행 인자에 남기지 않는다)
docker login ghcr.io -u alanhakhyeonsong --password-stdin < "$HOME/.telos/nhncloud/ghcr-push.token"

docker buildx build --platform linux/amd64 -t "$IMAGE:$VERSION" --push .

# 배포에 쓸 digest
docker buildx imagetools inspect "$IMAGE:$VERSION" --format '{{json .Manifest.Digest}}'
```

- 패키지는 비공개로 둔다. 클러스터는 읽기 전용 pull Secret `ghcr-pull` (솔버 네임스페이스) 로 받는다.
- 자리표시(`sha256:<to-be-filled>`)가 남아 있으면 차트가 렌더링을 거부한다.
- 코드를 바꾸면 차트 `appVersion` 을 함께 올린다.
