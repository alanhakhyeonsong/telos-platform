#!/usr/bin/env bash
# 3단계 완료 기준 검증 (design.md §7.1, §4.4, ADR 0010·0011).
#   1. Gateway 로 운영 도구가 프로필 신뢰 CA 인증서로 노출된다 (local: 엣지 프록시와 프로필 CA, nhncloud: NHN LB 와 Let's Encrypt)
#   2. 정상 빌드: 성공한 소스 SHA 에 대응하는 index digest 가 Harbor 에 기록된다 (빌드 태그 규칙, 두 플랫폼, revision 라벨)
#   3. 실패 빌드: 테스트가 실패하면 이미지 게시가 없다 (Harbor 산출물 변화 없음, 기록 파일 없음)
#   4. 테넌트 robot 권한과 태그 불변: pull robot 은 push 불가, 다른 테넌트 접근 불가, 빌드 태그는 삭제 불가 (대조군 포함)
#   5. Alpha 노드는 레지스트리 자격 증명이 없고, 테넌트 pull robot imagePullSecret 으로만 digest pull 한다
#   6. 노드별 메모리 사용량 기록 (판정 없음)
# Jenkins Job team-sample/sample-app 을 두 번 실행한다(약 13분). Alpha 에 telos-verify 네임스페이스를 잠시 만든다.
# 4단계부터 정상 빌드는 게시 단계까지 가서 alpha 에 배포된다(autoDeploy: true).
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd curl ""
require_cmd yq "brew install yq"
require_cmd jq "brew install jq"
require_cmd openssl "brew install openssl"
guard_kubeconfig

readonly TENANT="team-sample"
readonly OTHER_TENANT="platform"
readonly APP="sample-app"
readonly REGISTRY="harbor.${TELOS_DOMAIN}"
readonly JENKINS_HOST="jenkins.ops.${TELOS_DOMAIN}"
readonly ARGOCD_HOST="argocd.ops.${TELOS_DOMAIN}"
# 프로필 신뢰 CA (profile-ca 면 프로필 CA, acme-dnsplus 면 Let's Encrypt 루트)
CA_FILE="$(trust_ca_file)"; readonly CA_FILE
# multibranch Job 의 main 브랜치 Job (게시 판정이 SCM head 를 읽는다, ADR 0016)
readonly JOB_PATH="job/${TENANT}/job/${APP}/job/main"
readonly NS_VERIFY="telos-verify"
readonly BUILD_WAIT_SEC=1500       # 첫 빌드는 Gradle 배포판·의존성 내려받기와 두 플랫폼 이미지 빌드가 들어간다
readonly POD_WAIT_SEC=180

passed=0
failed=0
pass() { log "PASS $*"; passed=$((passed + 1)); }
fail() { log "FAIL $*"; failed=$((failed + 1)); }

workdir="$(mktemp -d "$TELOS_STATE_DIR/verify3.XXXXXX")"
cleanup() {
  pf_close_all
  rm -rf "$workdir"
  kctl "$TELOS_CTX_ALPHA" delete namespace "$NS_VERIFY" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

[[ -f "$CA_FILE" ]] || die "신뢰 CA 가 없습니다: $CA_FILE (local 은 make cluster, nhncloud 는 make bootstrap)"
for f in "harbor-admin" "jenkins-admin"; do
  [[ -f "$TELOS_STATE_DIR/secrets/$f" ]] || die "비밀값 파일이 없습니다: secrets/$f (make configure)"
done
readonly OB_TOKEN_FILE="$TELOS_STATE_DIR/openbao/bootstrap-token"
[[ -s "$OB_TOKEN_FILE" ]] || die "OpenBao 기반 설정 토큰이 없습니다: $OB_TOKEN_FILE (make configure)"

# 비밀번호는 0600 curl 설정 파일로 넘겨 프로세스 목록·로그에 남지 않게 한다. local 은 주소를 /etc/hosts 없이 엣지로 보낸다
curl_conf() { # 파일 사용자 비밀번호
  (umask 077; {
    printf 'user = "%s:%s"\n' "$2" "$3"
    printf 'cacert = "%s"\n' "$CA_FILE"
    edge_resolve_conf "$REGISTRY" "$JENKINS_HOST" "$ARGOCD_HOST"
  } > "$1")
}
# 테넌트 robot 은 프로비저너가 만들고 자격 증명은 OpenBao KV tenants/<t>/container-registry/<robot> 에만 있다 (5-4, design.md §3.14.1).
# 기반 설정 토큰(kv 읽기)으로 읽어 작업 디렉토리(0700)의 {username, secret} 파일로 둔다. 값은 출력하지 않는다
pf_open OB_URL "$TELOS_CTX_MGMT" telos-openbao svc/openbao 8200
(umask 077; printf 'X-Vault-Token: %s\n' "$(tr -d '\n' < "$OB_TOKEN_FILE")" > "$workdir/ob.hdr")
[[ "$(curl -s -o /dev/null -w '%{http_code}' -H @"$workdir/ob.hdr" "$OB_URL/v1/auth/token/lookup-self" || true)" == "200" ]] \
  || die "OpenBao 기반 설정 토큰이 만료됐습니다 (make configure 가 다시 발급한다)"
kv_data() { curl -s -H @"$workdir/ob.hdr" "$OB_URL/v1/kv/data/$1" | jq -c '.data.data // empty' 2>/dev/null || true; }
load_robots() {
  local kv
  kv="$(kv_data "tenants/$TENANT/container-registry/ci-push")"
  [[ -n "$kv" ]] || die "KV tenants/$TENANT/container-registry/ci-push 가 없습니다 (make provision DRY_RUN=false)"
  (umask 077; jq '{username: .username, secret: .password}' <<<"$kv" > "$workdir/robot-ci-push.json")
  kv="$(kv_data "tenants/$TENANT/container-registry/pull")"
  [[ -n "$kv" ]] || die "KV tenants/$TENANT/container-registry/pull 가 없습니다 (make provision DRY_RUN=false)"
  # pull 은 .dockerconfigjson 모양이다. auth(base64 "user:password") 에서 꺼낸다
  (umask 077; jq '.[".dockerconfigjson"] | fromjson | .auths | to_entries[0].value.auth | @base64d
    | {username: (split(":")[0]), secret: (split(":")[1:] | join(":"))}' <<<"$kv" > "$workdir/robot-pull.json")
}
load_robots
robot_field() { jq -r ".$2" < "$workdir/robot-$1.json"; }

curl_conf "$workdir/harbor.conf" admin "$(tr -d '\n' < "$TELOS_STATE_DIR/secrets/harbor-admin")"
curl_conf "$workdir/jenkins.conf" admin "$(tr -d '\n' < "$TELOS_STATE_DIR/secrets/jenkins-admin")"
curl_conf "$workdir/pull.conf" "$(robot_field pull username)" "$(robot_field pull secret)"
curl_conf "$workdir/push.conf" "$(robot_field ci-push username)" "$(robot_field ci-push secret)"

hcurl() { curl -s -K "$workdir/harbor.conf" "$@"; }
jcurl() { curl -s -K "$workdir/jenkins.conf" -b "$workdir/cookies" -c "$workdir/cookies" "$@"; }
# 관리 API 는 port-forward 로 클러스터 안 Service 에 붙는다. ops Gateway 는 브라우저 전용 앞단 SSO 다 (5-3c, design.md §6.1.1)
pf_open HARBOR_URL "$TELOS_CTX_MGMT" telos-harbor svc/harbor-core 80
pf_open JENKINS_URL "$TELOS_CTX_MGMT" telos-jenkins svc/jenkins 8080
HARBOR_API="$HARBOR_URL/api/v2.0"

# ---------------------------------------------------------------- 1. 노출
verify_exposure() {
  log "== 1. Gateway 로 운영 도구 노출 (ops 앞단 SSO, 5-3c)"
  local host out
  # 미인증 브라우저 요청은 Keycloak 로그인으로 보낸다
  for host in "$ARGOCD_HOST" "$JENKINS_HOST" "$REGISTRY"; do
    out="$(edge_curl "$host" -s -o /dev/null -w '%{http_code} %{ssl_verify_result} %{redirect_url}' --max-time 15 \
      --cacert "$CA_FILE" "https://$host/" || true)"
    if [[ "$out" == "302 0 https://sso.${TELOS_DOMAIN}/realms/telos/protocol/openid-connect/auth?"* ]]; then
      pass "https://$host 미인증 요청은 Keycloak 로그인으로 리다이렉트"
    else
      fail "https://$host 응답 '${out:0:120}' (기대: 302 → sso 로그인)"
    fi
  done
  # 대조군: 기계 호출 경로(레지스트리 API)는 앞단 SSO 를 거치지 않고 Harbor 자체 인증으로 답한다
  out="$(edge_curl "$REGISTRY" -s -o /dev/null -w '%{http_code}' --max-time 15 --cacert "$CA_FILE" "https://$REGISTRY/v2/" || true)"
  if [[ "$out" == "401" ]]; then
    pass "https://$REGISTRY/v2/ 는 앞단 SSO 예외 (Harbor 자체 인증 401)"
  else
    fail "https://$REGISTRY/v2/ 응답 '$out' (기대 401)"
  fi
  # TLS 는 openssl 로 그 CA 파일만 믿고 검증한다 (macOS curl 은 --cacert 를 줘도 키체인 루트를 믿는다, lib.sh tls_verify)
  for host in "$ARGOCD_HOST" "$JENKINS_HOST" "$REGISTRY"; do
    if tls_verify "$host" "$CA_FILE"; then pass "$host 인증서가 프로필 신뢰 CA 만으로 검증됨"; else fail "$host 인증서가 프로필 신뢰 CA 로 검증되지 않음"; fi
  done
  # 대조군: 관계없는 CA 로는 검증에 실패해야 한다 (위 통과가 검증을 건너뛴 결과가 아니라는 뜻)
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=telos-verify-unrelated-ca" \
    -keyout "$workdir/unrelated.key" -out "$workdir/unrelated.crt" >/dev/null 2>&1
  if tls_verify "$REGISTRY" "$workdir/unrelated.crt"; then
    fail "관계없는 CA 로도 TLS 검증이 통과함"
  else
    pass "관계없는 CA 로는 TLS 검증 실패 (대조군)"
  fi
}

# ---------------------------------------------------------------- Jenkins
prepare_jenkins() {
  local crumb
  crumb="$(jcurl "$JENKINS_URL/crumbIssuer/api/json" | yq -p json -r '.crumbRequestField + ":" + .crumb' 2>/dev/null || true)"
  [[ "$crumb" == *:* ]] || die "Jenkins crumb 조회 실패 (port-forward·관리자 인증 확인)"
  echo "header = \"$crumb\"" >> "$workdir/jenkins.conf"
}
job_json() { jcurl "$JENKINS_URL/$JOB_PATH/${1:-}api/json"; }
has_param() { job_json | yq -p json -r '[.property[].parameterDefinitions[]?.name] | contains(["FORCE_TEST_FAILURE"])' 2>/dev/null || echo false; }
# 파라미터 정의는 Jenkinsfile 에 있어 첫 빌드 전에는 Job 에 없다. 그때 정상 빌드는 /build 로 건다
run_build() { # force_failure(true|false) → 빌드 번호 출력
  local force="$1" n path
  n="$(job_json | yq -p json -r '.nextBuildNumber')"
  if [[ "$(has_param)" == "true" ]]; then
    path="buildWithParameters?FORCE_TEST_FAILURE=${force}&delay=0sec"
  elif [[ "$force" == "false" ]]; then
    path="build?delay=0sec"
  else
    die "Job 에 FORCE_TEST_FAILURE 파라미터가 없습니다 (정상 빌드를 먼저 한 번 실행)"
  fi
  jcurl -X POST -o /dev/null "$JENKINS_URL/$JOB_PATH/$path"
  echo "$n"
}
build_result() { # 번호 → 끝날 때까지 기다려 결과 출력
  local deadline=$((SECONDS + BUILD_WAIT_SEC)) json building
  while (( SECONDS < deadline )); do
    json="$(job_json "$1/" || true)"
    # yq 의 // 는 false 도 대체값으로 바꾸므로 쓰지 않는다
    building="$(yq -p json -r '.building' <<<"${json:-{\}}" 2>/dev/null || echo none)"
    if [[ "$building" == "false" ]]; then
      yq -p json -r '.result' <<<"$json"
      return 0
    fi
    sleep 10
  done
  echo "TIMEOUT"
}

# ---------------------------------------------------------------- Harbor
artifacts_json() { hcurl "$HARBOR_API/projects/$TENANT/repositories/$APP/artifacts?page_size=100&with_tag=true&with_label=false"; }
artifact_json() { hcurl "$HARBOR_API/projects/$TENANT/repositories/$APP/artifacts/$1?with_tag=true"; }

SOURCE_SHA=""
DIGEST=""
IMAGE_TAG=""

# ---------------------------------------------------------------- 2. 정상 빌드
verify_success_build() {
  log "== 2. 정상 빌드: 소스 SHA 와 index digest 기록"
  local n result record art media tags refs child revision
  n="$(run_build false)"
  log "     team-sample/sample-app #$n 실행 중 (최대 $((BUILD_WAIT_SEC / 60))분)"
  result="$(build_result "$n")"
  if [[ "$result" == "SUCCESS" ]]; then pass "정상 빌드 #$n SUCCESS"; else fail "정상 빌드 #$n 결과 $result"; return; fi

  record="$(jcurl "$JENKINS_URL/$JOB_PATH/$n/artifact/image.json" || true)"
  SOURCE_SHA="$(yq -p json -r '.sourceSha' <<<"${record:-{\}}" 2>/dev/null || true)"
  DIGEST="$(yq -p json -r '.digest' <<<"${record:-{\}}" 2>/dev/null || true)"
  IMAGE_TAG="$(yq -p json -r '.tag' <<<"${record:-{\}}" 2>/dev/null || true)"
  if [[ "$SOURCE_SHA" =~ ^[0-9a-f]{40}$ && "$DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    pass "빌드 기록 image.json: sourceSha ${SOURCE_SHA:0:12}, digest ${DIGEST:0:19}"
  else
    fail "빌드 기록 image.json 이 없거나 형식이 틀림"; return
  fi

  # 게시 판정: main 브랜치 Job 은 SCM head 로 허용되고 이미지를 push 한다 (design.md §3.13.10)
  local gate_line pushed
  # 타임스탬프 접두사가 붙을 수 있어 줄 끝까지의 전체 판정 문자열로 확인한다 (성공 빌드에서만 판독)
  gate_line="$(jcurl "$JENKINS_URL/$JOB_PATH/$n/consoleText" | grep -cE '(^|[[:space:]])TELOS_GATE allowed=true head=main type=GitBranchSCMHead changeRequest=false$' || true)"
  if [[ "$gate_line" == "1" ]]; then pass "게시 판정: main SCM head 허용"; else fail "게시 판정 줄이 없거나 다름 (일치 ${gate_line:-0}건)"; fi
  pushed="$(yq -p json -r '.pushed' <<<"${record:-{\}}" 2>/dev/null || true)"
  if [[ "$pushed" == "true" ]]; then pass "image.json pushed=true"; else fail "image.json pushed='${pushed:-없음}' (기대 true)"; fi

  # 빌드 태그 <branch>-<UTC YYYYMMDDHHmmss>-<sha7> (design.md §4.4.1)
  if [[ "$IMAGE_TAG" =~ ^[a-z0-9][a-z0-9.-]{0,29}-[0-9]{14}-[0-9a-f]{7}$ && "$IMAGE_TAG" == *"-${SOURCE_SHA:0:7}" ]]; then
    pass "빌드 태그 규칙: $IMAGE_TAG"
  else
    fail "빌드 태그 '${IMAGE_TAG:-없음}' 가 규칙과 다름"; return
  fi
  art="$(artifact_json "$IMAGE_TAG" || true)"
  if [[ "$(yq -p json -r '.digest' <<<"${art:-{\}}" 2>/dev/null)" == "$DIGEST" ]]; then
    pass "Harbor $TENANT/$APP:$IMAGE_TAG 의 digest 가 빌드 기록과 같음"
  else
    fail "Harbor 태그 $IMAGE_TAG 의 digest 가 빌드 기록과 다름"; return
  fi
  media="$(yq -p json -r '.manifest_media_type' <<<"$art")"
  refs="$(yq -p json -r '[.references[]?.platform.architecture] | sort | join(",")' <<<"$art")"
  if [[ "$media" == "application/vnd.oci.image.index.v1+json" && "$refs" == "amd64,arm64" ]]; then
    pass "OCI index, 플랫폼 $refs"
  else
    fail "manifest $media, 플랫폼 '${refs:-없음}' (기대 OCI index, amd64,arm64)"
  fi
  tags="$(yq -p json -r '[.tags[]?.name] | join(",")' <<<"$art")"
  # 4단계부터 main 빌드는 게시 단계가 배포 태그(<env>-<branch>-<시각>)를 더한다 (ADR 0013)
  local other
  other="$(tr ',' '\n' <<<"$tags" | grep -vx "$IMAGE_TAG" | grep -vEx '[a-z0-9-]+-[a-z0-9.-]+-[0-9]{14}' || true)"
  if [[ ",$tags," == *",$IMAGE_TAG,"* && -z "$other" ]]; then
    pass "태그는 빌드 태그와 배포 태그뿐 (latest·이동 태그 없음): $tags"
  else
    fail "태그 '$tags'"
  fi
  child="$(yq -p json -r '.references[0].child_digest' <<<"$art")"
  revision="$(artifact_json "$child" | yq -p json -r '.extra_attrs.config.Labels["org.opencontainers.image.revision"]' 2>/dev/null || true)"
  if [[ "$revision" == "$SOURCE_SHA" ]]; then
    pass "이미지 라벨 org.opencontainers.image.revision = 소스 SHA"
  else
    fail "이미지 revision 라벨 '${revision:-없음}'"
  fi
}

# ---------------------------------------------------------------- 3. 실패 빌드
verify_failure_build() {
  log "== 3. 실패 빌드: 테스트 실패 시 게시 없음"
  local before after n result fail_count record
  before="$(artifacts_json | yq -p json -r '[.[] | .digest + "@" + .push_time] | sort | join(" ")' 2>/dev/null || true)"
  n="$(run_build true)"
  log "     team-sample/sample-app #$n (FORCE_TEST_FAILURE=true) 실행 중"
  result="$(build_result "$n")"
  if [[ "$result" == "FAILURE" ]]; then pass "실패 빌드 #$n FAILURE"; else fail "실패 빌드 #$n 결과 $result (기대 FAILURE)"; fi
  fail_count="$(job_json "$n/testReport/" | yq -p json -r '.failCount' 2>/dev/null || true)"
  if [[ "$fail_count" =~ ^[0-9]+$ ]] && (( fail_count >= 1 )); then
    pass "테스트 단계에서 실패 (JUnit 실패 ${fail_count}건)"
  else
    fail "JUnit 실패 건수 '${fail_count:-없음}' (테스트 단계 실패가 아님)"
  fi
  record="$(jcurl -o /dev/null -w '%{http_code}' "$JENKINS_URL/$JOB_PATH/$n/artifact/image.json" || true)"
  if [[ "$record" == "404" ]]; then pass "실패 빌드에 빌드 기록(image.json) 없음"; else fail "실패 빌드 image.json 응답 $record"; fi
  after="$(artifacts_json | yq -p json -r '[.[] | .digest + "@" + .push_time] | sort | join(" ")' 2>/dev/null || true)"
  if [[ -n "$before" && "$before" == "$after" ]]; then
    pass "Harbor $TENANT/$APP 산출물 변화 없음"
  else
    fail "실패 빌드 전후 Harbor 산출물이 다름"
  fi
}

# ---------------------------------------------------------------- 4. robot 권한
# Harbor 토큰 서비스가 요청한 범위 중 허락한 동작만 토큰에 넣는다. 토큰 payload 의 access 를 본다
granted() { # curl설정 저장소 → 허락된 동작 (예: pull,push)
  local token payload
  token="$(curl -s -K "$workdir/$1" "https://$REGISTRY/service/token?service=harbor-registry&scope=repository:$2:pull,push" | yq -p json -r '.token' 2>/dev/null || true)"
  [[ -n "$token" && "$token" != "null" ]] || { echo "인증실패"; return; }
  payload="$(cut -d. -f2 <<<"$token" | tr '_-' '/+')"
  while (( ${#payload} % 4 )); do payload="${payload}="; done
  base64 -d <<<"$payload" 2>/dev/null | yq -p json -r '[.access[]?.actions[]] | sort | join(",")' 2>/dev/null || echo "해석실패"
}
# 빌드 태그는 지울 수 없다. 대조군: 규칙 밖 태그(- 없음)는 붙이고 지울 수 있다
verify_immutable() {
  [[ -n "$IMAGE_TAG" && -n "$DIGEST" ]] || { fail "빌드 태그가 없어 불변 시험을 건너뜀"; return; }
  local base="$HARBOR_API/projects/$TENANT/repositories/$APP/artifacts/$DIGEST/tags" probe code
  probe="verifyprobe$(date +%s)"
  code="$(hcurl -X POST -H 'Content-Type: application/json' -d "{\"name\":\"$probe\"}" -o /dev/null -w '%{http_code}' "$base" || true)"
  if [[ "$code" == "201" ]] && [[ "$(hcurl -X DELETE -o /dev/null -w '%{http_code}' "$base/$probe" || true)" == "200" ]]; then
    pass "규칙 밖 태그는 추가·삭제 가능 (대조군)"
  else
    fail "대조군 태그 추가·삭제 실패 (추가 $code)"
  fi
  code="$(hcurl -X DELETE -o /dev/null -w '%{http_code}' "$base/$IMAGE_TAG" || true)"
  if [[ "$code" == "412" || "$code" == "403" ]]; then
    pass "빌드 태그 삭제 거부 (HTTP $code, 태그 불변)"
  else
    fail "빌드 태그 삭제 응답 $code (불변 규칙 없음)"
  fi
}
verify_robots() {
  log "== 4. 테넌트 robot 권한"
  local got
  got="$(granted push.conf "$TENANT/$APP")"
  if [[ "$got" == "pull,push" ]]; then pass "ci-push robot: $TENANT/$APP pull,push 허용 (대조군)"; else fail "ci-push robot 권한 '$got'"; fi
  got="$(granted pull.conf "$TENANT/$APP")"
  if [[ "$got" == "pull" ]]; then pass "pull robot: $TENANT/$APP pull 만 허용 (push 거부)"; else fail "pull robot 권한 '$got' (기대 pull)"; fi
  got="$(granted pull.conf "$OTHER_TENANT/$APP")"
  if [[ -z "$got" ]]; then pass "pull robot: 다른 테넌트($OTHER_TENANT) 프로젝트 권한 없음"; else fail "pull robot 이 $OTHER_TENANT 에 '$got' 권한"; fi
  verify_immutable
  got="$(hcurl "$HARBOR_API/projects/$TENANT" | yq -p json -r '.metadata.public' 2>/dev/null || true)"
  if [[ "$got" == "false" ]]; then pass "Harbor 프로젝트 $TENANT 비공개"; else fail "Harbor 프로젝트 $TENANT public=$got"; fi
}

# ---------------------------------------------------------------- 5. Alpha pull
pod_state() { # 이름 → 대기 사유 또는 Running
  kctl "$TELOS_CTX_ALPHA" -n "$NS_VERIFY" get pod "$1" \
    -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}{.status.containerStatuses[0].state.running.startedAt}' 2>/dev/null || true
}
apply_pod() { # 이름 pull-secret(없으면 빈 값)
  local secrets=""
  [[ -n "$2" ]] && secrets="  imagePullSecrets: [{ name: $2 }]"
  kctl "$TELOS_CTX_ALPHA" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: { name: $1, namespace: $NS_VERIFY }
spec:
$secrets
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: { runAsNonRoot: true, seccompProfile: { type: RuntimeDefault } }
  containers:
    - name: app
      image: $REGISTRY/$TENANT/$APP@$DIGEST
      imagePullPolicy: Always    # 노드 캐시가 아니라 매번 레지스트리 인증을 거치게 한다
      securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: [ALL] } }
      resources: { requests: { cpu: 50m, memory: 256Mi }, limits: { memory: 512Mi } }
EOF
}
wait_pod() { # 이름 기대(Running|Denied)
  local deadline=$((SECONDS + POD_WAIT_SEC)) s
  while (( SECONDS < deadline )); do
    s="$(pod_state "$1")"
    case "$s" in
      ErrImagePull|ImagePullBackOff) [[ "$2" == "Denied" ]] && { echo "$s"; return; } ;;
      ""|ContainerCreating) ;;
      *) [[ "$s" =~ ^[0-9]{4}- ]] && { echo "Running"; return; } ;;
    esac
    sleep 3
  done
  echo "${s:-없음}"
}
verify_alpha_pull() {
  log "== 5. Alpha 에서 테넌트 pull robot 으로 digest pull"
  [[ -n "$DIGEST" ]] || { fail "정상 빌드 digest 가 없어 건너뜀"; return; }
  if kctl "$TELOS_CTX_ALPHA" get namespace "$NS_VERIFY" >/dev/null 2>&1; then
    kctl "$TELOS_CTX_ALPHA" delete namespace "$NS_VERIFY" --wait=true >/dev/null
  fi
  kctl "$TELOS_CTX_ALPHA" create namespace "$NS_VERIFY" >/dev/null
  local user secret auth state
  user="$(robot_field pull username)"; secret="$(robot_field pull secret)"
  auth="$(printf '%s:%s' "$user" "$secret" | base64 | tr -d '\n')"
  (umask 077; printf '{"auths":{"%s":{"auth":"%s"}}}' "$REGISTRY" "$auth" > "$workdir/dockerconfig.json")
  kctl "$TELOS_CTX_ALPHA" -n "$NS_VERIFY" create secret generic telos-registry-pull \
    --type=kubernetes.io/dockerconfigjson --from-file=.dockerconfigjson="$workdir/dockerconfig.json" >/dev/null

  # 자격 증명 없는 Pod 를 먼저 띄운다. 노드에 레지스트리 자격 증명이 있으면 여기서 pull 이 된다
  apply_pod pull-without-secret ""
  state="$(wait_pod pull-without-secret Denied)"
  if [[ "$state" == "ErrImagePull" || "$state" == "ImagePullBackOff" ]]; then
    pass "imagePullSecret 없이는 pull 거부 ($state, 노드에 자격 증명 없음)"
  else
    fail "imagePullSecret 없이 상태 $state (노드 단위 자격 증명이 있을 수 있음)"
  fi
  apply_pod pull-with-secret telos-registry-pull
  state="$(wait_pod pull-with-secret Running)"
  if [[ "$state" == "Running" ]]; then
    pass "테넌트 pull robot imagePullSecret 으로 digest pull, 컨테이너 실행"
  else
    fail "imagePullSecret 으로 pull 실패: $state"
  fi
  local image_id
  image_id="$(kctl "$TELOS_CTX_ALPHA" -n "$NS_VERIFY" get pod pull-with-secret -o jsonpath='{.status.containerStatuses[0].imageID}' 2>/dev/null || true)"
  if [[ "$image_id" == *"@$DIGEST" ]]; then pass "실행 이미지 digest 가 빌드 기록과 같음"; else fail "실행 이미지 '${image_id:-없음}'"; fi
}

# ---------------------------------------------------------------- 6. 메모리
report_memory() {
  log "== 6. 노드별 메모리 사용량 (기록용, 판정 없음)"
  local line cluster
  if [[ "$TELOS_PROFILE" == "local" ]]; then
    docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' 2>/dev/null \
      | grep -E '^(k3d-|telos-local-edge)' | sort | while read -r line; do log "     $line"; done
    return 0
  fi
  for cluster in "${TELOS_CLUSTERS[@]}"; do
    kctl "$(ctx_of "$cluster")" top nodes --no-headers 2>/dev/null | while read -r line; do log "     $line"; done || true
  done
}

verify_exposure
prepare_jenkins
verify_success_build
verify_failure_build
verify_robots
verify_alpha_pull
report_memory

log "== 결과: PASS $passed, FAIL $failed"
(( failed == 0 )) || die "3단계 검증 실패 ${failed}건"
log "3단계 검증 통과"
