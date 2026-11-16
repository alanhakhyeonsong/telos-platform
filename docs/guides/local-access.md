# 로컬 프로필 접속 가이드

로컬 프로필(k3d)의 플랫폼 도구를 Mac 브라우저와 터미널에서 쓰는 방법이다. 클러스터를 만드는 절차는 `docs/profiles/local-k3d.md`, 설계 근거는 design.md §6.1.1 과 ADR 0010 을 본다.

## 1. 목적

- 브라우저에서 `https://*.telos.internal` 로 Argo CD, Jenkins, Harbor 에 인증서 경고 없이 접속한다.
- 도구별 관리자 로그인 정보를 화면이나 셸 이력에 남기지 않고 꺼낸다.
- kubectl 이 사내 클러스터가 아니라 Telos 로컬 클러스터로만 가게 한다.

## 2. 배경: 요청이 지나는 길

```mermaid
flowchart LR
    B["Mac 브라우저 / curl"] -->|"https://*.telos.internal:443"| H["/etc/hosts (127.0.0.1)"]
    H --> E["엣지 프록시 telos-local-edge (nginx stream, SNI)"]
    E -->|"*.ops.telos.internal, harbor"| OPS["mgmt Gateway ops (:8443)"]
    E -->|"*.apps.telos.internal"| ALPHA["alpha Gateway public (:443)"]
    E -->|"그 밖"| PUB["mgmt Gateway public (:443)"]
    OPS --> T["Argo CD, Jenkins, Harbor"]
```

- 엣지 프록시는 TLS 를 풀지 않고 SNI(접속 호스트 이름)만 보고 클러스터로 넘긴다. TLS 는 각 클러스터의 Envoy Gateway 가 종료한다.
- Gateway 인증서는 cert-manager 가 로컬 CA(`ClusterIssuer telos-ca`)로 발급한다. 이 CA 를 Mac 이 신뢰해야 브라우저 경고가 사라진다.
- 클러스터 안의 노드(containerd)도 같은 CA 를 신뢰하고, `harbor.telos.internal` 을 엣지로 찾아간다(k3d host-alias). 그래서 Pod 이미지 풀과 BuildKit push 가 브라우저와 같은 주소를 쓴다.

## 3. 처음 한 번 하는 설정

### 3.1 /etc/hosts

```bash
cd telos-platform && source profiles/local/env.sh
for h in $TELOS_HOST_ALIASES; do
  grep -q " $h\$" /etc/hosts || echo "127.0.0.1 $h" | sudo tee -a /etc/hosts
done
```

등록되는 이름: `argocd.ops.telos.internal`, `jenkins.ops.telos.internal`, `harbor.telos.internal`, `sso.telos.internal`, `portal.telos.internal`. `/etc/hosts` 는 와일드카드를 지원하지 않으므로 사용자 앱 주소는 앱마다 더한다.

```bash
# 4단계 샘플 앱 (형식: <app>.<tenant>.apps.telos.internal)
echo "127.0.0.1 sample-app.team-sample.apps.telos.internal" | sudo tee -a /etc/hosts
```

### 3.2 로컬 CA 신뢰

```bash
sudo security add-trusted-cert -d -r trustRoot \
  -k /Library/Keychains/System.keychain ~/.telos/local/pki/ca.crt
```

- 등록한 뒤 브라우저를 다시 시작한다. Chrome 과 Safari 는 시스템 키체인을 따른다. Firefox 는 자체 저장소를 쓰므로 설정 > 인증서에서 따로 가져온다.
- CA 는 `scripts/local-pki.sh` 가 처음 한 번 만들고(`CN=Telos local CA`, 10년), `make down` 뒤에도 그대로 다시 쓴다. 그래서 신뢰 등록도 한 번이면 된다.
- 확인:

```bash
security find-certificate -c "Telos local CA" /Library/Keychains/System.keychain > /dev/null && echo trusted
```

## 4. 도구별 접속과 로그인

| 도구 | 주소 | 사용자 | 비밀번호 위치 |
|---|---|---|---|
| Argo CD | `https://argocd.ops.telos.internal` | `admin` | 클러스터 Secret `telos-argocd/argocd-initial-admin-secret` |
| Jenkins | `https://jenkins.ops.telos.internal` | `admin` | `~/.telos/local/secrets/jenkins-admin` |
| Harbor | `https://harbor.telos.internal` | `admin` | `~/.telos/local/secrets/harbor-admin` |
| 샘플 앱 (alpha) | `https://sample-app.team-sample.apps.telos.internal/version` | 없음 | |

비밀번호는 화면에 찍지 않고 클립보드로 복사한다.

```bash
cd telos-platform && source profiles/local/env.sh

# Argo CD
kubectl --context telos-local-mgmt -n telos-argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d | pbcopy

# Jenkins
tr -d '\n' < "$TELOS_STATE_DIR/secrets/jenkins-admin" | pbcopy

# Harbor
tr -d '\n' < "$TELOS_STATE_DIR/secrets/harbor-admin" | pbcopy
```

- 여기 적은 관리자 계정은 로컬 프로필에서 구축·검증할 때만 쓴다. 사용자 로그인은 5단계에서 Keycloak SSO 로 바뀌고, 사용자는 Telos 포털 하나로 들어온다(design.md §3.11, ADR 0005).
- Harbor 테넌트 robot 비밀값은 `~/.telos/local/secrets/harbor-robot-<tenant>-<ci-push|pull>.json` 에 있다. 사람이 로그인하는 데 쓰지 않는다.

### 4.1 터미널에서 확인

```bash
CA=~/.telos/local/pki/ca.crt
for h in argocd.ops.telos.internal jenkins.ops.telos.internal harbor.telos.internal; do
  printf "%-28s " "$h"
  curl -s -o /dev/null -w "%{http_code} tls_verify=%{ssl_verify_result}\n" --cacert "$CA" "https://$h/"
done
```

정상값은 Argo CD `200`, Jenkins `403`(로그인 전), Harbor `200`, `tls_verify=0` 이다. `/etc/hosts` 를 고치기 전이면 `--resolve <호스트>:443:127.0.0.1` 을 붙인다.

## 5. kubectl 접근

이 Mac 의 `~/.kube/config` 에는 사내 클러스터가 있을 수 있다. Telos 명령은 항상 프로필 kubeconfig 와 `--context` 를 명시해서 쓴다.

```bash
cd telos-platform && source profiles/local/env.sh   # KUBECONFIG=~/.telos/local/kubeconfig
kubectl --context telos-local-mgmt get nodes
kubectl --context telos-local-alpha get nodes
kubectl --context telos-local-mgmt -n telos-argocd get applications
```

| 컨텍스트 | 클러스터 | 주요 네임스페이스 |
|---|---|---|
| `telos-local-mgmt` | Management | `telos-argocd`, `telos-jenkins`, `telos-harbor`, `telos-gateway`, `telos-build-<tenant>` |
| `telos-local-alpha` | Alpha (dev) | `app-<tenant>-<app>` (4단계부터) |

- 프로필 kubeconfig 의 current-context 는 비워 둔다. `kubectl config use-context` 를 쓰지 않는다.
- 프로필 kubeconfig 를 `~/.kube/config` 에 병합하지 않는다.

### 5.1 Gateway 없이 붙어야 할 때 (port-forward)

Gateway 나 엣지가 고장 났을 때만 쓴다. 로컬 포트는 비어 있는 값을 고른다.

```bash
kubectl --context telos-local-mgmt -n telos-argocd  port-forward svc/argocd-server 18091:80
kubectl --context telos-local-mgmt -n telos-jenkins port-forward svc/jenkins       18090:8080
kubectl --context telos-local-mgmt -n telos-harbor  port-forward svc/harbor-core   18092:80
```

이때 주소는 `http://localhost:<포트>` 다. Harbor 는 `externalURL` 이 `https://harbor.telos.internal` 이라 화면 일부가 그 주소로 이동하므로 API 확인에만 쓴다.

## 6. 문제 해결

| 증상 | 확인 | 조치 |
|---|---|---|
| 브라우저 "연결이 비공개로 설정되어 있지 않음" | 3.2 의 `trusted` 확인 | CA 신뢰 등록 뒤 브라우저 재시작 |
| 접속 거부 (connection refused) | `docker ps --filter name=telos-local-edge` | `scripts/local-edge.sh` 로 엣지를 다시 띄운다. 호스트 443 을 다른 프로세스가 쓰는지 `lsof -iTCP:443 -sTCP:LISTEN` |
| 503 | `kubectl --context telos-local-mgmt -n <도구 ns> get pods` | 도구 Pod 가 Ready 가 아니다. Argo CD Application 상태를 본다 |
| 404 | `kubectl --context telos-local-mgmt get httproute -A` | 라우트가 없거나 Gateway 에 붙지 않았다 (`ATTACHED ROUTES`) |
| Gateway `PROGRAMMED False` | `kubectl --context telos-local-mgmt -n telos-gateway get certificate` | 인증서가 `READY True` 인지 본다. cert-manager 가 Healthy 인지 본다 |

## 7. 정리 (원래 상태로 돌리기)

```bash
# CA 신뢰 해제
sudo security delete-certificate -c "Telos local CA" /Library/Keychains/System.keychain
# /etc/hosts 항목 제거
sudo sed -i '' '/telos\.internal$/d' /etc/hosts
```

CA 개인키(`~/.telos/local/pki/ca.key`)는 저장소에 커밋하지 않고 다른 곳에 복사하지 않는다. 이 키가 새면 이 Mac 이 신뢰하는 아무 인증서나 만들 수 있으므로, 로컬 프로필을 더 쓰지 않으면 신뢰를 해제하고 `~/.telos/local/pki/` 를 지운다.
