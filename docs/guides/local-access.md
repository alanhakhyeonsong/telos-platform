# 로컬 프로필 접속 가이드

로컬 프로필(k3d)의 플랫폼 도구를 Mac 브라우저와 터미널에서 쓰는 방법이다. 클러스터를 만드는 절차는 `docs/profiles/local-k3d.md`, 설계 근거는 design.md §6.1.1, §3.13.8 과 ADR 0010, 0017, 0020 을 본다.

5-3(2026-11-18) 부터 사람 로그인은 Keycloak SSO 하나로 한다. 도구 관리자 계정은 break-glass 용으로만 남는다. 이 문서는 2026-11-20 실측 기준이다.

## 1. 목적

- 브라우저에서 `https://*.telos.internal` 로 Argo CD, Jenkins, Harbor, OpenBao 에 인증서 경고 없이 접속한다.
- 운영자 계정(Keycloak)으로 한 번 로그인해 모든 운영 도구를 쓴다.
- 로그인 정보를 화면이나 셸 이력에 남기지 않고 꺼낸다.
- kubectl 이 사내 클러스터가 아니라 Telos 로컬 클러스터로만 가게 한다.
- 클러스터를 멈췄다가 다시 켜는 방법(`make stop`, `make start`)을 안다.

## 2. 배경: 요청이 지나는 길

```mermaid
flowchart LR
    B["Mac 브라우저 / curl"] -->|"https://*.telos.internal:443"| H["/etc/hosts (127.0.0.1)"]
    H --> E["엣지 프록시 telos-local-edge (nginx stream, SNI)"]
    E -->|"*.ops.telos.internal, harbor"| OPS["mgmt Gateway ops (:8443)"]
    E -->|"*.apps.telos.internal"| ALPHA["alpha Gateway public (:443)"]
    E -->|"sso, portal, 그 밖"| PUB["mgmt Gateway public (:443)"]
    OPS --> SSO{"앞단 SSO (Keycloak 세션, 그룹 확인)"}
    SSO -->|"telos-viewers, telos-operators"| T["Argo CD, Jenkins, Harbor, OpenBao UI"]
    SSO -->|"세션 없음"| KC["sso.telos.internal 로그인 화면"]
    PUB --> KC
```

- 엣지 프록시는 TLS 를 풀지 않고 SNI(접속 호스트 이름)만 보고 클러스터로 넘긴다. TLS 는 각 클러스터의 Envoy Gateway 가 종료한다.
- `ops` Gateway 는 도구보다 앞에서 Keycloak 로그인을 먼저 요구한다. 그룹 `telos-viewers` 나 `telos-operators` 가 없는 사용자는 403 이다. 도구 자체의 OIDC 로그인은 Keycloak 세션이 있으므로 리다이렉트만으로 끝난다.
- 브라우저가 아닌 호출은 앞단 SSO 에서 뺀다: Harbor 레지스트리 API(`/v2/`, `/service/token`), OpenBao API(`/v1/`). 각자의 인증(robot, OpenBao 토큰)을 쓴다.
- 관리 API 를 스크립트나 break-glass 로 부를 때는 `ops` Gateway 대신 port-forward 로 클러스터 안 Service 에 붙는다 (5.1).
- Gateway 인증서는 cert-manager 가 로컬 CA(`ClusterIssuer telos-ca`)로 발급한다. 이 CA 를 Mac 이 신뢰해야 브라우저 경고가 사라진다.
- 클러스터 안의 노드(containerd)와 Pod 도 같은 CA 를 신뢰하고, 도구 이름을 엣지로 찾아간다(노드 `/etc/hosts`, CoreDNS `coredns-custom`). 그래서 이미지 풀과 도구의 OIDC issuer 확인이 브라우저와 같은 주소를 쓴다.

## 3. 처음 한 번 하는 설정

### 3.1 /etc/hosts

```bash
cd telos-platform && source profiles/local/env.sh
for h in $TELOS_HOST_ALIASES; do
  grep -q " $h\$" /etc/hosts || echo "127.0.0.1 $h" | sudo tee -a /etc/hosts
done
```

등록되는 이름: `harbor.telos.internal`, `argocd.ops.telos.internal`, `jenkins.ops.telos.internal`, `sso.telos.internal`, `portal.telos.internal`, `openbao.ops.telos.internal`. 이미 있는 이름은 건너뛰므로 5-3 전에 등록했다면 같은 명령을 다시 돌려 `openbao.ops.telos.internal` 만 더한다.

`/etc/hosts` 는 와일드카드를 지원하지 않으므로 사용자 앱 주소는 앱마다 더한다.

```bash
# 4단계 샘플 앱 (형식: <app>.<tenant>.apps.telos.internal)
echo "127.0.0.1 sample-app.team-sample.apps.telos.internal" | sudo tee -a /etc/hosts
# 5-4 시험 테넌트 앱 (make provision 이 Gateway 리스너를 만든 뒤)
echo "127.0.0.1 prove-app.team-prove.apps.telos.internal" | sudo tee -a /etc/hosts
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

## 4. 로그인

### 4.1 운영자 계정 (평소에 쓰는 계정)

| 항목 | 값 |
|---|---|
| 사용자 이름 | `operator` (`profiles/local/operators.yaml`) |
| 그룹 | `telos-operators` |
| 비밀번호 위치 | `~/.telos/local/secrets/keycloak-user-operator` (0600) |
| OTP | 로컬 프로필은 요구하지 않음 (`identity_keycloak_baseline_require_otp: false`) |

비밀번호는 화면에 찍지 않고 클립보드로 복사한다.

```bash
tr -d '\n' < ~/.telos/local/secrets/keycloak-user-operator | pbcopy
```

- 처음 만들 때 이 파일의 값은 임시 비밀번호다. 첫 로그인에서 Keycloak 이 새 비밀번호를 요구한다. 바꾼 뒤에는 파일 값이 더 이상 맞지 않으므로, 새 비밀번호를 같은 파일에 덮어써 두면 다음에도 같은 방법으로 꺼낼 수 있다.

```bash
# 새 비밀번호를 파일에 저장 (화면·셸 이력에 남기지 않는다. 입력 후 Enter)
read -rs pw && (umask 077; printf '%s' "$pw" > ~/.telos/local/secrets/keycloak-user-operator); unset pw
```

- 비밀번호를 잊었으면 4.3 의 Keycloak 관리 콘솔에서 realm `telos` > Users > `operator` > Credentials 로 임시 비밀번호를 다시 설정한다.

### 4.2 도구별 접속

브라우저로 아래 주소에 들어가면 Keycloak 로그인 화면으로 이동한다. 운영자 계정으로 한 번 로그인하면 나머지 도구는 로그인 없이 열린다.

| 도구 | 주소 | 운영자(`telos-operators`) 권한 |
|---|---|---|
| Argo CD | `https://argocd.ops.telos.internal` | 조회, 앱 sync. 설정 변경·삭제는 거부 |
| Jenkins | `https://jenkins.ops.telos.internal` | 조회, 빌드 실행·취소. Replay·스크립트 콘솔·Job 설정은 거부 |
| Harbor | `https://harbor.telos.internal` | 테넌트 프로젝트 저장소 조회(멤버 역할 `guest`). 프로젝트 생성·시스템 설정은 거부 |
| OpenBao UI | `https://openbao.ops.telos.internal/ui/` | 로그인 방식 OIDC, role `operator`. AppRole secret_id 발급만. 비밀값·정책 읽기는 거부 |
| Keycloak 계정 화면 | `https://sso.telos.internal/realms/telos/account/` | 자기 비밀번호 변경 |
| Telos 포털 | `https://portal.telos.internal` | 사용자 단일 화면. 로그인 계정에 따라 메뉴·버튼이 바뀐다(아래 표) |
| 샘플 앱 (alpha) | `https://sample-app.team-sample.apps.telos.internal/version` | 로그인 없음 |
| 시험 테넌트 앱 (alpha, 5-4) | `https://prove-app.team-prove.apps.telos.internal/version` | 로그인 없음 |

- `telos-viewers` 그룹은 같은 도구에서 조회만 된다. 어느 그룹에도 없는 사용자는 Keycloak 로그인은 되지만 `ops` 도구는 403 이다.
- 사용자(개발자) 화면은 Telos 포털 하나다(design.md §3.11). 여기 도구 UI 는 운영자가 구축·검증할 때 쓴다.
- 포털 시험 계정 (로컬 프로필, `profiles/local/test-users.yaml`, 비밀번호는 `~/.telos/local/secrets/keycloak-user-<계정>`):

  | 계정 | 팀·역할 | 포털에서 보이는 것 |
  |---|---|---|
  | `sample-dev` | team-sample 개발자 | 샘플 앱 배포·빌드·이미지·런타임, 롤백·빌드 실행 |
  | `prove-viewer` | team-prove 조회자 | 조회만, 버튼은 꺼지고 사유 툴팁 |
  | `prove-dev`, `prove-release` | team-prove 개발자, 릴리스 관리자 | 역할별 버튼 차이 |
  | `prove-admin` | team-prove 팀 관리자 | 저장소 연결, 구성원 메뉴 |
  | `operator` | 운영자 | 테넌트·대조 메뉴만. Management 포털에는 프로비저너가 없어 대조 실행은 "꺼져 있음"(로컬 `make portal-dev PROVISIONER=true` 에서 실행) |

- ops 도구(Argo CD, Jenkins) 로그인 콜백이 `ERR_HTTP2_PROTOCOL_ERROR` 면 브라우저에 로그인 쿠키가 쌓인 것이다. 그 호스트의 사이트 데이터를 지우고 다시 로그인한다(2026-11-24 이후에는 백그라운드 요청이 쿠키를 만들지 않아 다시 쌓이지 않는다, lessons-log).
- Jenkins 의 테넌트 폴더·cloud 와 앱 Job 은 화면이나 Jenkins values 에서 만들지 않는다. 빌드 네임스페이스 차트와 프로비저너(`make provision`)가 JCasC 조각 ConfigMap 으로 만들고, 손으로 고친 내용은 다음 설정 다시 읽기에서 덮어써진다.

### 4.3 break-glass 계정 (긴급 시에만)

평소에는 쓰지 않는다. 쓸 때는 design.md Runbook R2 처럼 기록을 먼저 남긴다.

| 대상 | 사용자 | 비밀번호 위치 | 접속 방법 |
|---|---|---|---|
| Keycloak 관리 콘솔 (master realm) | `admin` | `~/.telos/local/secrets/keycloak-admin` | `https://sso.telos.internal/admin/` |
| Jenkins (escape hatch) | `admin` | `~/.telos/local/secrets/jenkins-admin` | port-forward (5.1) 뒤 `http://localhost:<포트>/login`, API 는 basic 인증 |
| Harbor | `admin` | `~/.telos/local/secrets/harbor-admin` | port-forward (5.1) 또는 Harbor 로그인 화면 |
| Argo CD | `admin` | 평시 비활성 (`admin.enabled: false`) | 운영자 계정 또는 kubectl |
| OpenBao root | 없음 | root 토큰은 폐기했다 | 필요하면 `bao operator generate-root` (Runbook R5 5번) |

```bash
tr -d '\n' < ~/.telos/local/secrets/keycloak-admin | pbcopy
```

- Harbor 테넌트 robot 비밀값(`~/.telos/local/secrets/harbor-robot-*.json`)은 사람이 로그인하는 데 쓰지 않는다.
- OpenBao unseal 키(`~/.telos/local/openbao/init.json`)는 `make start` 가 읽어 쓴다. 다른 곳에 복사하지 않는다.

### 4.4 OpenBao CLI 로그인과 `make configure`

`make configure` 는 OpenBao 를 Ansible 전용 AppRole 로 설정한다. 그 앞에서 운영자 세션이 필요하다 (ADR 0020).

1. `make configure` 를 실행한다.
2. 운영자 세션(`~/.telos/local/openbao/operator-token`, 8시간)이 없으면 브라우저에 Keycloak 로그인 탭이 열린다. **2분 안에** `operator` 로 로그인한다. 터미널에 `Success` 가 뜨면 탭을 닫는다.
3. 이후 Ansible 이 secret_id(15분, 1회용)로 로그인해 설정하고, 끝나면 토큰을 폐기한다.

세션이 살아 있는 8시간 동안은 다시 로그인하지 않는다. 2분을 넘기면 `timed out waiting for response from provider` 로 멈추고, 클러스터는 바뀌지 않는다. 다시 실행하면 된다.

### 4.5 터미널에서 확인

```bash
CA=~/.telos/local/pki/ca.crt
for h in argocd.ops.telos.internal jenkins.ops.telos.internal harbor.telos.internal openbao.ops.telos.internal; do
  printf "%-28s " "$h"
  curl -s -o /dev/null -w "%{http_code} tls_verify=%{ssl_verify_result} %{redirect_url}\n" --cacert "$CA" "https://$h/" | cut -c1-110
done
# 앞단 SSO 예외 (기계 호출 경로)
curl -s -o /dev/null -w "harbor /v2/ %{http_code}\n" --cacert "$CA" https://harbor.telos.internal/v2/
curl -s -o /dev/null -w "openbao /v1/sys/health %{http_code}\n" --cacert "$CA" https://openbao.ops.telos.internal/v1/sys/health
```

정상값 (2026-11-20 실측):

| 요청 | 기대 |
|---|---|
| `ops` 도구 4개의 `/` | `302` → `https://sso.telos.internal/realms/telos/protocol/openid-connect/auth?client_id=ops-gateway...`, `tls_verify=0` |
| `harbor /v2/` | `401` (Harbor 자체 인증) |
| `openbao /v1/sys/health` | `200` (봉인 해제 상태) |

`/etc/hosts` 를 고치기 전이면 `--resolve <호스트>:443:127.0.0.1` 을 붙인다.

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
| `telos-local-mgmt` | Management | `telos-argocd`, `telos-jenkins`, `telos-harbor`, `telos-keycloak`, `telos-openbao`, `telos-gateway`, `telos-build-<tenant>` |
| `telos-local-alpha` | Alpha (dev) | `app-<tenant>-<app>` |

- 프로필 kubeconfig 의 current-context 는 비워 둔다. `kubectl config use-context` 를 쓰지 않는다.
- 프로필 kubeconfig 를 `~/.kube/config` 에 병합하지 않는다.
- kubectl 은 아직 OIDC 로그인을 쓰지 않는다(6단계 이후, design.md §3.13.6).

### 5.1 port-forward (관리 API, break-glass)

`ops` Gateway 는 브라우저 전용이라, 관리 API 를 직접 부르거나 break-glass 계정을 쓸 때는 port-forward 로 붙는다. 검증 스크립트도 이 방식을 쓴다. 로컬 포트는 `:<원격 포트>` 로 비워 두면 kubectl 이 빈 포트를 골라 출력한다.

```bash
kubectl --context telos-local-mgmt -n telos-jenkins port-forward svc/jenkins       :8080
kubectl --context telos-local-mgmt -n telos-harbor  port-forward svc/harbor-core   :80
kubectl --context telos-local-mgmt -n telos-argocd  port-forward svc/argocd-server :80
kubectl --context telos-local-mgmt -n telos-openbao port-forward svc/openbao       :8200
```

이때 주소는 `http://localhost:<출력된 포트>` 다. Harbor 는 `externalURL` 이 `https://harbor.telos.internal` 이라 화면 일부가 그 주소로 이동하므로 API 확인에만 쓴다.

## 6. 멈추고 다시 켜기

```bash
cd telos-platform && source profiles/local/env.sh
make stop    # alpha → mgmt → 엣지 순서로 멈춘다. 데이터는 남는다 (약 15초)
make start   # 다시 쓸 수 있는 상태까지 복구한다 (약 7분)
```

`make start` 가 하는 일:

1. k3d 클러스터를 켠다. k3d 가 준비 신호를 3분 안에 주지 않으면 컨테이너가 떠 있는지만 보고 넘어간다.
2. 노드가 IP 를 받은 뒤 엣지 프록시를 (다시) 켠다. 노드 IP 는 Docker 가 켜는 순서대로 다시 배정해 바뀔 수 있다. 엣지는 노드 이름을 10초마다 다시 찾아 따라간다.
3. 노드 `/etc/hosts`, CoreDNS, k3s 에이전트의 서버 주소 캐시를 맞춘다.
4. 상태를 잃은 Pod(`Unknown`)를 지우고, OpenBao 봉인을 풀고, ESO 를 다시 동기화한다.
5. 모든 Pod 가 Ready, Argo CD 앱이 Synced·Healthy 가 될 때까지 최대 15분 기다린다. 그 사이 Jenkins init 이 실패하면 Pod 를 다시 만든다.

마지막 줄이 `기동 완료: 모든 Pod Ready, Argo CD 앱 Synced·Healthy` 면 끝이다. Jenkins 는 플러그인을 다시 받아 가장 늦게 뜬다.

## 7. 문제 해결

| 증상 | 확인 | 조치 |
|---|---|---|
| 브라우저 "연결이 비공개로 설정되어 있지 않음" | 3.2 의 `trusted` 확인 | CA 신뢰 등록 뒤 브라우저 재시작 |
| 접속 거부 (connection refused) | `docker ps --filter name=telos-local-edge` | `make start` 를 다시 돌리거나 `scripts/local-edge.sh` 로 엣지를 다시 띄운다. 호스트 443 을 다른 프로세스가 쓰는지 `lsof -iTCP:443 -sTCP:LISTEN` |
| `ops` 도구가 로그인 뒤 403 | Keycloak 계정 화면이나 관리 콘솔에서 사용자 그룹 | `telos-viewers` 또는 `telos-operators` 에 넣는다 |
| `make configure` 가 `timed out waiting for response from provider` | 브라우저 로그인 탭 | 2분 안에 로그인. 다시 실행 (4.4) |
| OpenBao UI·ESO 오류, `/v1/sys/health` 가 `503` | `kubectl --context telos-local-mgmt -n telos-openbao exec openbao-0 -- bao status -address=http://127.0.0.1:8200` 의 `Sealed` | `make start` 가 봉인을 푼다. Docker Desktop 만 다시 켰을 때도 `make start` 를 돌린다 |
| Jenkins Pod `Init:Error` 또는 `Init:CrashLoopBackOff` | `kubectl --context telos-local-mgmt -n telos-jenkins logs jenkins-0 -c init --tail=5` 가 `cp: overwrite ...?` | `make start` 가 자동으로 Pod 를 다시 만든다. 수동이면 `kubectl --context telos-local-mgmt -n telos-jenkins delete pod jenkins-0` |
| 엣지 로그 `no live upstreams` | `docker logs --tail 20 telos-local-edge` | 기동 직후에는 Gateway 가 아직 준비되지 않은 것이다. 계속되면 `make start` |
| 503 | `kubectl --context telos-local-mgmt -n <도구 ns> get pods` | 도구 Pod 가 Ready 가 아니다. Argo CD Application 상태를 본다 |
| 404 | `kubectl --context telos-local-mgmt get httproute -A` | 라우트가 없거나 Gateway 에 붙지 않았다 (`ATTACHED ROUTES`) |
| Gateway `PROGRAMMED False` | `kubectl --context telos-local-mgmt -n telos-gateway get certificate` | 인증서가 `READY True` 인지 본다. cert-manager 가 Healthy 인지 본다 |

## 8. 정리 (원래 상태로 돌리기)

```bash
# CA 신뢰 해제
sudo security delete-certificate -c "Telos local CA" /Library/Keychains/System.keychain
# /etc/hosts 항목 제거
sudo sed -i '' '/telos\.internal$/d' /etc/hosts
```

CA 개인키(`~/.telos/local/pki/ca.key`)는 저장소에 커밋하지 않고 다른 곳에 복사하지 않는다. 이 키가 새면 이 Mac 이 신뢰하는 아무 인증서나 만들 수 있으므로, 로컬 프로필을 더 쓰지 않으면 신뢰를 해제하고 `~/.telos/local/pki/` 를 지운다.
