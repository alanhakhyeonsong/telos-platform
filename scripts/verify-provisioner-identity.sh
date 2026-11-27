#!/usr/bin/env bash
# 프로비저너 머신 신원 권한 대조군 (5-4 P2, ADR 0022, design.md §3.14.1). 허용돼야 할 것과 거부돼야 할 것을 같이 본다.
# 프로비저너 신원 그대로 쓴다: OpenBao AppRole telos-provisioner → KV 의 도구 계정 → 각 도구, 클러스터는 SA 토큰 kubeconfig.
# 부작용을 남기지 않는다: OpenBao 는 sys/capabilities-self, Kubernetes 는 서버 dry-run(apply, 있는 리소스는 UPDATE 로 정책을 거친다), Harbor·Keycloak 은 조회와 거부되는 요청만.
# 먼저: scripts/provisioner-login.sh (secret_id 래핑 파일과 프로비저너 kubeconfig 를 만든다. secret_id 는 이 스크립트가 쓴다)
# 클러스터 안 신원 (ADR 0033, 포털이 켜진 프로필): Management SA app-platform-portal-provisioner/portal-provisioner 를 운영자 kubeconfig 의
# 가장(--as)으로 대조하고(SA 가 아직 없어도 된다), SA 가 있으면 TokenRequest 토큰으로 OpenBao JWT 로그인까지 본다.
# 대상 클러스터 kubeconfig(KV platform/provisioner/clusters/<id>)는 내용만 본다(사설 API 주소라 Mac 에서 닿지 않을 수 있다)
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd jq "brew install jq"
require_cmd yq "brew install yq"
guard_kubeconfig

readonly PROV_DIR="$TELOS_STATE_DIR/provisioner"
readonly WRAP_FILE="$PROV_DIR/openbao-secret-id.wrap"
readonly PROV_KUBECONFIG="$PROV_DIR/kubeconfig"
readonly TENANT="team-sample"
CTX_TARGET="$(ctx_of "$TELOS_TARGET_ID")"
readonly CTX_TARGET
readonly APP_NS="app-$TENANT-sample-app"
readonly BUILD_NS="telos-build-$TENANT"
readonly T="$TELOS_TARGET_ID" M="$TELOS_MGMT_ID"
# 클러스터 안 프로비저너 (ADR 0033). 이름은 Ansible provisioner_kubernetes_identity·secrets_openbao_baseline 기본값과 같다
readonly IC_NS="app-platform-portal-provisioner" IC_SA="portal-provisioner" LEASE="telos-provisioner-apply"
readonly IC_USER="system:serviceaccount:$IC_NS:$IC_SA"
readonly LOCAL_USER="system:serviceaccount:telos-portal:telos-provisioner"
readonly BFF_USER="system:serviceaccount:app-platform-portal-api:portal-api"
PORTAL_ON="$(yq -r '.enabled // false' "$ROOT_DIR/profiles/$TELOS_PROFILE/portal.yaml" 2>/dev/null || true)"
readonly PORTAL_ON

[[ -s "$WRAP_FILE" ]] || die "$WRAP_FILE 이 없습니다. scripts/provisioner-login.sh 를 먼저 실행하세요"
[[ -s "$PROV_KUBECONFIG" ]] || die "$PROV_KUBECONFIG 가 없습니다. scripts/provisioner-login.sh 를 먼저 실행하세요"

passed=0
failed=0
pass() { log "PASS $*"; passed=$((passed + 1)); }
fail() { log "FAIL $*"; failed=$((failed + 1)); }
expect() { # 설명 기대 실제
  if [[ "$3" == "$2" ]]; then pass "$1 ($3)"; else fail "$1 (기대 $2, 실제 ${3:-없음})"; fi
}

WORK="$(mktemp -d "$PROV_DIR/verify.XXXXXX")"
OBH="$WORK/ob.hdr"; JWH="$WORK/jwt.hdr"; OUT="$WORK/out"
ob_token=""
cleanup() {
  if [[ -s "$OBH" ]]; then curl -s -o /dev/null -X POST -H @"$OBH" "$OB/v1/auth/token/revoke-self" || true; fi
  if [[ -s "$JWH" ]]; then curl -s -o /dev/null -X POST -H @"$JWH" "$OB/v1/auth/token/revoke-self" || true; fi
  rm -rf "$WORK"; pf_close_all
}
trap cleanup EXIT

pf_open OB "$TELOS_CTX_MGMT" telos-openbao svc/openbao 8200
pf_open HB "$TELOS_CTX_MGMT" telos-harbor svc/harbor-core 80
pf_open KC "$TELOS_CTX_MGMT" telos-keycloak svc/keycloak-keycloakx-http 80

# ---------------------------------------------------------------- OpenBao: AppRole 로그인 (secret_id 1회용, 래핑 해제)
log "== OpenBao (AppRole telos-provisioner)"
(umask 077; printf 'X-Vault-Token: %s\n' "$(tr -d '\n' < "$WRAP_FILE")" > "$OBH")
rm -f "$WRAP_FILE"
secret_id="$(curl -s -X POST -H @"$OBH" "$OB/v1/sys/wrapping/unwrap" | jq -r '.data.secret_id // empty' || true)"
: > "$OBH"
[[ -n "$secret_id" ]] || die "secret_id 래핑 해제 실패 (만료 15분 또는 이미 사용됨). provisioner-login.sh 를 다시 실행하세요"
ob_token="$(jq -n --arg s "$secret_id" '{role_id: "telos-provisioner", secret_id: $s}' \
  | curl -s -X POST --data @- "$OB/v1/auth/approle/login" | jq -r '.auth.client_token // empty' || true)"
unset secret_id
[[ -n "$ob_token" ]] || die "AppRole 로그인 실패"
(umask 077; printf 'X-Vault-Token: %s\n' "$ob_token" > "$OBH"); unset ob_token
expect "AppRole 로그인 토큰 정책" '["default","telos-provisioner"]' \
  "$(curl -s -H @"$OBH" "$OB/v1/auth/token/lookup-self" | jq -c '.data.policies | sort')"

caps() { # 경로 → 쉼표로 이은 capability
  jq -n --arg p "$1" '{paths: [$p]}' | curl -s -X POST -H @"$OBH" --data @- "$OB/v1/sys/capabilities-self" \
    | jq -r --arg p "$1" '.[$p] // .capabilities // [] | sort | join(",")'
}
ob() { expect "OpenBao $1: $2" "$3" "$(caps "$2")"; }
ob "허용" "kv/data/platform/provisioner/container-registry" "read"
ob "허용" "kv/data/tenants/$TENANT/container-registry/ci-push" "create,read,update"
ob "허용 (테넌트 platform 도 테넌트)" "kv/data/tenants/platform/container-registry/pull" "create,read,update"
ob "허용" "transit/keys/cosign-$TENANT" "create,read,update"
ob "허용" "sys/policies/acl/eso-telos-$T-$TENANT" "create,read,update"
ob "허용" "auth/jwt-telos-$T/role/eso-$TENANT" "create,read,update"
ob "허용 (Argo CD 감시 네임스페이스 목록)" "kv/data/clusters/$T/argocd-namespaces" "create,read,update"
ob "거부 (Argo CD 클러스터 토큰)" "kv/data/clusters/$T/argocd" "deny"
ob "거부 (break-glass)" "kv/data/platform/ci-engine/break-glass" "deny"
ob "거부 (Management 플랫폼 소비자 정책)" "sys/policies/acl/eso-telos-$M-platform" "deny"
ob "거부 (Management ESO 역할)" "auth/jwt-telos-$M/role/eso-platform" "deny"
ob "거부 (대상 클러스터 Kyverno 정책)" "sys/policies/acl/eso-telos-$T-kyverno" "deny"
ob "거부 (대상 클러스터 Kyverno 역할)" "auth/jwt-telos-$T/role/eso-kyverno" "deny"
ob "거부 (대상 클러스터 관측 수집 정책)" "sys/policies/acl/eso-telos-$T-observability" "deny"
ob "거부 (대상 클러스터 관측 수집 역할)" "auth/jwt-telos-$T/role/eso-observability" "deny"
ob "거부 (관측 수집 자격 증명)" "kv/data/clusters/$T/observability/ingest" "deny"
ob "거부 (게시 정책)" "sys/policies/acl/jenkins-publish" "deny"
ob "거부 (자기 정책)" "sys/policies/acl/telos-provisioner" "deny"
ob "거부 (서명)" "transit/sign/cosign-$TENANT" "deny"
ob "거부 (키 내보내기)" "transit/export/signing-key/cosign-$TENANT" "deny"
ob "거부 (secret_id 발급)" "auth/approle/role/telos-provisioner/secret-id" "deny"
ob "거부 (자기 JWT 역할, ADR 0033)" "auth/jwt-telos-$M/role/telos-provisioner" "deny"
if [[ "$PORTAL_ON" == "true" ]]; then
  ob "허용 (클러스터 안 실행의 대상 클러스터 kubeconfig, ADR 0033)" "kv/data/platform/provisioner/clusters/$T" "read"
  ob "허용 (클러스터 안 실행의 빌드 CA 번들, ADR 0033)" "kv/data/platform/provisioner/ca-bundle" "read"
  # PEM 이 수백 KB 라 jq | grep -q 로 이으면 grep 이 먼저 끝나 jq 가 SIGPIPE 를 받고 pipefail 로 거짓 실패한다. 개수로 센다
  ca_certs="$(curl -s -H @"$OBH" "$OB/v1/kv/data/platform/provisioner/ca-bundle" | jq -r '.data.data.pem // ""' | grep -c -- '-----BEGIN CERTIFICATE-----' || true)"
  if [[ "${ca_certs:-0}" -gt 0 ]]; then pass "빌드 CA 번들 KV: PEM 인증서 ${ca_certs}개"
  else fail "빌드 CA 번들 KV: PEM 인증서가 없다 (make configure)"; fi
fi

kv() { curl -s -H @"$OBH" "$OB/v1/kv/data/platform/provisioner/$1" | jq -r ".data.data.$2 // empty"; }

# ---------------------------------------------------------------- Harbor: 프로비저너 robot
log "== Harbor (robot\$telos-provisioner)"
(umask 077; printf 'user = "%s:%s"\n' "$(kv container-registry username)" "$(kv container-registry password)" > "$WORK/hb.cfg")
hb() {
  local body=()
  [[ $# -ge 3 ]] && body=(-H 'Content-Type: application/json' -d "$3")
  curl -s -o "$OUT" -w '%{http_code}' -K "$WORK/hb.cfg" -X "$1" "$HB/api/v2.0$2" ${body[@]+"${body[@]}"}
}
expect "Harbor 허용: 테넌트 프로젝트 조회" 200 "$(hb GET "/projects/$TENANT")"
expect "Harbor 허용: 테넌트 프로젝트 멤버 조회" 200 "$(hb GET "/projects/$TENANT/members")"
expect "Harbor 거부: GC 일정 조회" 403 "$(hb GET /system/gc/schedule)"
expect "Harbor 거부: 시스템 robot 생성" 403 "$(hb POST /robots '{"name":"telos-verify-x","duration":1,"level":"system","permissions":[{"kind":"system","namespace":"/","access":[{"resource":"project","action":"create"}]}]}')"
rid="$(curl -s -K "$WORK/hb.cfg" "$HB/api/v2.0/projects/telos-charts/immutabletagrules" | jq -r '.[0].id // empty')"
expect "Harbor 거부: telos-charts 불변 규칙 삭제" 403 "$(hb DELETE "/projects/telos-charts/immutabletagrules/${rid:-0}")"

# ---------------------------------------------------------------- Keycloak: 프로비저너 client (FGAP v2)
log "== Keycloak (client telos-provisioner)"
(umask 077; printf 'client_secret=%s' "$(kv identity clientSecret | tr -d '\n' | jq -sRr @uri)" > "$WORK/kc.form")
kc_tok="$(curl -s "$KC/realms/telos/protocol/openid-connect/token" -d grant_type=client_credentials -d client_id=telos-provisioner \
  -d @"$WORK/kc.form" | jq -r '.access_token // empty' || true)"
[[ -n "$kc_tok" ]] || fail "Keycloak 서비스 계정 토큰"
(umask 077; printf 'Authorization: Bearer %s\nContent-Type: application/json\n' "$kc_tok" > "$WORK/kc.hdr"); unset kc_tok
KA="$KC/admin/realms/telos"
kc() {
  local body=()
  [[ $# -ge 3 ]] && body=(-d "$3")
  curl -s -o "$OUT" -w '%{http_code}' -H @"$WORK/kc.hdr" -X "$1" "$KA$2" ${body[@]+"${body[@]}"}
}
expect "Keycloak 허용: 그룹 목록" 200 "$(kc GET "/groups?briefRepresentation=true")"
if jq -e 'map(.name) | any(. == "telos-operators" or . == "telos-viewers")' "$OUT" >/dev/null; then
  fail "Keycloak: 시스템 그룹이 프로비저너 그룹 목록에 보인다"
else
  pass "Keycloak: 시스템 그룹은 프로비저너 그룹 목록에 없다"
fi
OPS_ID="$(curl -s -H @"$WORK/kc.hdr" "$KA/groups?search=telos-operators&exact=true" | jq -r '.[0].id // empty')"
expect "Keycloak 거부: telos-operators 조회 (보이지 않음)" "" "$OPS_ID"
expect "Keycloak 거부: client 목록" 403 "$(kc GET /clients)"
expect "Keycloak 거부: 사용자 생성" 403 "$(kc POST /users '{"username":"telos-verify-x","enabled":true}')"

# ---------------------------------------------------------------- Kubernetes: SA 토큰 + 서버 dry-run (승인 정책까지 거치고 저장하지 않는다)
log "== Kubernetes (SA telos-portal/telos-provisioner)"
# PK_AS 가 있으면 운영자 kubeconfig 로 그 주체를 가장한다 (클러스터 안 SA 대조, 승인 정책도 가장한 username 으로 평가된다)
PK_AS=""
pk() {
  local ctx="$1"; shift
  if [[ -n "$PK_AS" ]]; then kctl "$ctx" --as "$PK_AS" "$@"
  else kubectl --kubeconfig "$PROV_KUBECONFIG" --context "$ctx" "$@"; fi
}
dry() { # 설명 기대(allow|deny) 컨텍스트 YAML
  local r
  if r="$(printf '%s\n' "$4" | pk "$3" apply --dry-run=server -f - 2>&1)"; then
    if [[ "$2" == "allow" ]]; then pass "$1"; else fail "$1 (허용됨: $r)"; fi
  else
    # 거부는 권한·정책 거부만 인정한다. 종류 없음 같은 다른 오류는 거부의 증거가 아니다
    local why
    why="$(grep -oE 'denied request|forbidden|ValidatingAdmissionPolicy' <<<"$r" | head -1 || true)"
    if [[ "$2" == "deny" && -n "$why" ]]; then pass "$1 ($why)"
    elif [[ "$2" == "deny" ]]; then fail "$1 (권한·정책 거부가 아닌 오류: ${r:0:200})"
    else fail "$1 (거부됨: ${r:0:200})"; fi
  fi
}
can() { expect "$1" "$2" "$(pk "$3" auth can-i "${@:4}" 2>/dev/null || true)"; }
es() { # 네임스페이스 이름 스토어 키 [추가 dataFrom]
  printf 'apiVersion: external-secrets.io/v1\nkind: ExternalSecret\nmetadata: {name: %s, namespace: %s}\nspec:\n  secretStoreRef: {kind: ClusterSecretStore, name: %s}\n  target: {name: %s}\n  dataFrom: [{extract: {key: %s}}%s]\n' \
    "$2" "$1" "$3" "$2" "$4" "${5:-}"
}
MG="$TELOS_CTX_MGMT"; TG="$CTX_TARGET"
can "mgmt RBAC 거부: Secret 조회" no "$MG" get secrets -n telos-argocd
can "mgmt RBAC 거부: ConfigMap 삭제" no "$MG" delete configmaps -n "$BUILD_NS"
dry "mgmt 허용: $BUILD_NS/telos-build-sources" allow "$MG" "apiVersion: v1
kind: ConfigMap
metadata: {name: telos-build-sources, namespace: $BUILD_NS, labels: {telos.io/managed-by: telos-provisioner}}"
dry "mgmt 거부: telos-jenkins ConfigMap" deny "$MG" "apiVersion: v1
kind: ConfigMap
metadata: {name: telos-build-sources, namespace: telos-jenkins}"
dry "mgmt 허용: telos-argocd/repo-gitops-$TENANT (자기 테넌트 argocd-read)" allow "$MG" \
  "$(es telos-argocd "repo-gitops-$TENANT-x" openbao-platform "tenants/$TENANT-x/gitops-repository/argocd-read")"
dry "mgmt 거부: repo-gitops ES 가 break-glass 키" deny "$MG" \
  "$(es telos-argocd "repo-gitops-$TENANT-x" openbao-platform platform/ci-engine/break-glass)"
dry "mgmt 거부: repo-gitops ES 가 다른 테넌트 키" deny "$MG" \
  "$(es telos-argocd "repo-gitops-$TENANT-x" openbao-platform tenants/platform/gitops-repository/argocd-read)"
casc() { # 이름 테넌트라벨 데이터키 [sidecar 라벨 값]
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: %s, namespace: telos-jenkins, labels: {telos.io/tenant: %s, jenkins-jenkins-config: "%s"}}\ndata: {%s: "jobs: []"}\n' \
    "$1" "$2" "${4:-true}" "$3"
}
dry "mgmt 허용: telos-jenkins 앱 JCasC 조각" allow "$MG" "$(casc "jenkins-casc-$TENANT-app-verify" "$TENANT" "telos-$TENANT-10-app-verify.yaml")"
dry "mgmt 거부: 테넌트 조각 이름(jenkins-casc-<t>, 차트 소유)" deny "$MG" "$(casc "jenkins-casc-$TENANT" "$TENANT" "telos-$TENANT-10-app-verify.yaml")"
dry "mgmt 거부: 다른 테넌트 이름의 조각" deny "$MG" "$(casc "jenkins-casc-platform-app-verify" "$TENANT" "telos-$TENANT-10-app-verify.yaml")"
dry "mgmt 거부: 플랫폼 조각을 덮는 데이터 키" deny "$MG" "$(casc "jenkins-casc-$TENANT-app-verify" "$TENANT" "verify-jobs.yaml")"
dry "mgmt 거부: telos-jenkins ExternalSecret (scm-*, 키는 JCasC 조각이 OpenBao 에서 읽음)" deny "$MG" \
  "$(es telos-jenkins "scm-$TENANT-verify" openbao-platform "tenants/$TENANT/source-control/verify")"
dry "mgmt 거부: telos-openbao 네임스페이스 ES" deny "$MG" \
  "$(es telos-openbao "scm-$TENANT-verify" openbao-platform "tenants/$TENANT/source-control/verify")"
# 포털 검증 정책 공개키 (ADR 0027): 있는 telos-verify-portal 의 attestors(cosign key.data 하나)만 바꾼다
# 시험 정책은 지금 정책 전체(spec)에서 한 곳만 바꾼다. 일부 필드만 보내면 필수 필드(validations) 누락으로 스키마 오류가 나
# 정책 거부와 구분되지 않는다 (2026-11-26 실측)
PORTAL_IVP="$(pk "$MG" get imagevalidatingpolicy telos-verify-portal -o json 2>/dev/null \
  | jq -c '{apiVersion, kind, metadata: {name: .metadata.name, labels: .metadata.labels}, spec}' 2>/dev/null || true)"
ivp() { jq -c "$1" <<<"$PORTAL_IVP"; }
if [[ -n "$PORTAL_IVP" ]]; then
  can "mgmt RBAC 거부: 검증 정책 만들기" no "$MG" create imagevalidatingpolicies
  can "mgmt RBAC 거부: 다른 검증 정책 수정" no "$MG" patch imagevalidatingpolicies/telos-verify-other
  dry "mgmt 허용: telos-verify-portal 공개키(attestors)" allow "$MG" "$(ivp '.')"
  dry "mgmt 거부: telos-verify-portal failurePolicy 를 Ignore 로" deny "$MG" "$(ivp '.spec.failurePolicy = "Ignore"')"
  dry "mgmt 거부: telos-verify-portal 공개키를 keyless 로" deny "$MG" \
    "$(ivp '.spec.attestors[0].cosign = {keyless: {identities: [{issuer: "x", subject: "x"}]}}')"
else
  log "건너뜀: mgmt 에 telos-verify-portal 이 없다 (포털을 켜지 않은 프로필)"
fi
can "대상 RBAC 거부: Secret 조회" no "$TG" get secrets -n "$APP_NS"
can "대상 RBAC 거부: Namespace 삭제" no "$TG" delete namespaces
dry "대상 허용: app-$TENANT-verify Namespace" allow "$TG" "apiVersion: v1
kind: Namespace
metadata: {name: app-$TENANT-verify, labels: {telos.io/tenant: $TENANT, telos.io/purpose: app}}"
dry "대상 거부: 다른 이름 Namespace" deny "$TG" "apiVersion: v1
kind: Namespace
metadata: {name: telos-verify-x, labels: {telos.io/tenant: $TENANT, telos.io/purpose: app}}"
dry "대상 거부: 라벨 테넌트와 이름이 다른 Namespace" deny "$TG" "apiVersion: v1
kind: Namespace
metadata: {name: app-$TENANT-verify, labels: {telos.io/tenant: platform, telos.io/purpose: app}}"
dry "대상 허용: 앱 배포 RoleBinding" allow "$TG" "apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: telos-verify, namespace: $APP_NS}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: telos-argocd-app-deployer}
subjects: [{kind: ServiceAccount, name: argocd-deployer, namespace: telos-argocd}]"
dry "대상 거부: cluster-admin RoleBinding" deny "$TG" "apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: telos-verify, namespace: $APP_NS}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: cluster-admin}
subjects: [{kind: ServiceAccount, name: argocd-deployer, namespace: telos-argocd}]"
dry "대상 거부: kube-system NetworkPolicy" deny "$TG" "apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: telos-verify, namespace: kube-system}
spec: {podSelector: {}, policyTypes: [Ingress]}"
dry "대상 허용: 자기 테넌트 pull ES" allow "$TG" \
  "$(es "$APP_NS" telos-verify-pull "openbao-$TENANT" "tenants/$TENANT/container-registry/pull")"
dry "대상 거부: 다른 테넌트 스토어 ES" deny "$TG" \
  "$(es "$APP_NS" telos-verify-pull openbao-platform tenants/platform/container-registry/pull)"

# 대상 클러스터 테넌트 오브젝트 (5-4 P7 A안). 테넌트 이름 telos-verify-x 로 만들어 보고(dry-run) 저장하지 않는다
VT="telos-verify-x"
css() { # 이름 테넌트라벨 역할
  printf 'apiVersion: external-secrets.io/v1\nkind: ClusterSecretStore\nmetadata: {name: %s, labels: {telos.io/tenant: %s}}\nspec:\n  conditions: [{namespaceSelector: {matchLabels: {telos.io/tenant: %s, telos.io/purpose: app}}}]\n  provider: {vault: {server: "https://openbao.ops.%s", path: kv, version: v2, auth: {jwt: {path: jwt-telos-%s, role: %s, kubernetesServiceAccountToken: {serviceAccountRef: {name: external-secrets, namespace: telos-external-secrets}, audiences: [openbao]}}}}}\n' \
    "$1" "$2" "$2" "$TELOS_DOMAIN" "$T" "$3"
}
dry "대상 허용: ClusterSecretStore openbao-<t>" allow "$TG" "$(css "openbao-$VT" "$VT" "eso-$VT")"
dry "대상 거부: ClusterSecretStore 가 다른 테넌트 ESO 역할" deny "$TG" "$(css "openbao-$VT" "$VT" "eso-$TENANT")"
dry "대상 거부: 시스템 스토어 openbao-kyverno 덮기" deny "$TG" "$(css openbao-kyverno kyverno eso-kyverno)"
dry "대상 허용: telos-kyverno/registry-pull-<t>" allow "$TG" \
  "$(es telos-kyverno "registry-pull-$VT" openbao-kyverno "tenants/$VT/container-registry/pull")"
dry "대상 거부: registry-pull 이 다른 테넌트 키" deny "$TG" \
  "$(es telos-kyverno "registry-pull-$VT" openbao-kyverno "tenants/$TENANT/container-registry/pull")"
dry "대상 거부: Kyverno ClusterPolicy mutate 규칙" deny "$TG" "apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata: {name: telos-sbom-$VT, labels: {telos.io/tenant: $VT}}
spec:
  rules:
    - name: m
      match: {any: [{resources: {kinds: [Pod], namespaceSelector: {matchLabels: {telos.io/tenant: $VT}}}}]}
      mutate: {patchStrategicMerge: {metadata: {labels: {x: y}}}}"
# 테넌트 리스너 인증서: profile-ca 는 대상 cert-manager Certificate, 공개 CA(acme) 는 Management 가 발급해 OpenBao 로 넘긴 ExternalSecret (N6 계약 D2)
if [[ "$(trust_ca_file)" == */pki/ca.crt ]]; then
  dry "대상 허용: 인증서 public-<t>-tls" allow "$TG" "apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: public-$VT-tls, namespace: telos-gateway, labels: {telos.io/tenant: $VT}}
spec: {secretName: public-$VT-tls, issuerRef: {kind: ClusterIssuer, name: telos-ca}, dnsNames: ['*.$VT.apps.$TELOS_DOMAIN']}"
  dry "대상 거부: 인증서가 운영 도메인" deny "$TG" "apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: public-$VT-tls, namespace: telos-gateway, labels: {telos.io/tenant: $VT}}
spec: {secretName: public-$VT-tls, issuerRef: {kind: ClusterIssuer, name: telos-ca}, dnsNames: ['*.ops.$TELOS_DOMAIN']}"
else
  tls_es() { # 이름의 테넌트 KV 키의 테넌트
    printf 'apiVersion: external-secrets.io/v1\nkind: ExternalSecret\nmetadata: {name: public-%s-tls, namespace: telos-gateway, labels: {telos.io/tenant: %s, telos.io/managed-by: telos-provisioner}}\nspec:\n  secretStoreRef: {kind: ClusterSecretStore, name: openbao-gateway}\n  target: {name: public-%s-tls, template: {type: kubernetes.io/tls}}\n  data: [{secretKey: tls.crt, remoteRef: {key: clusters/%s/tls/public-%s, property: tls.crt}}, {secretKey: tls.key, remoteRef: {key: clusters/%s/tls/public-%s, property: tls.key}}]\n' \
      "$1" "$1" "$1" "$T" "$2" "$T" "$2"
  }
  dry "대상 허용: 인증서 ExternalSecret public-<t>-tls" allow "$TG" "$(tls_es "$VT" "$VT")"
  dry "대상 거부: 인증서 ExternalSecret 이 다른 테넌트 인증서 키" deny "$TG" "$(tls_es "$VT" "$TENANT")"
fi
listener() { # 리스너이름 호스트 선택테넌트
  printf 'apiVersion: gateway.networking.k8s.io/v1\nkind: Gateway\nmetadata: {name: public, namespace: telos-gateway}\nspec:\n  gatewayClassName: telos\n  listeners:\n    - name: %s\n      protocol: HTTPS\n      port: 443\n      hostname: "%s"\n      tls: {mode: Terminate, certificateRefs: [{name: public-%s-tls}]}\n      allowedRoutes: {kinds: [{kind: HTTPRoute}], namespaces: {from: Selector, selector: {matchLabels: {telos.io/tenant: %s, telos.io/purpose: app}}}}\n' \
    "$1" "$2" "${1#tenant-}" "$3"
}
dry "대상 허용: Gateway 리스너 tenant-<t>" allow "$TG" "$(listener "tenant-$VT" "*.$VT.apps.$TELOS_DOMAIN" "$VT")"
dry "대상 거부: 리스너가 다른 테넌트 라우트를 받음" deny "$TG" "$(listener "tenant-$VT" "*.$VT.apps.$TELOS_DOMAIN" "$TENANT")"
dry "대상 거부: 테넌트가 아닌 리스너 추가" deny "$TG" "$(listener "ops" "*.ops.$TELOS_DOMAIN" "$VT")"

# ---------------------------------------------------------------- 클러스터 안 신원 (ADR 0033, PI-D2~D5)
if [[ "$PORTAL_ON" == "true" ]]; then
  log "== 클러스터 안 신원 (SA $IC_NS/$IC_SA, 가장)"
  PK_AS="$IC_USER"
  # 쓰기 범위 정책 대상에 이 SA 가 없으면 정책이 걸리지 않는다(fail-open). 범위 밖 쓰기 거부가 그 대조군이다
  can "클러스터 안 RBAC 거부: Secret 조회" no "$MG" get secrets -n telos-argocd
  can "클러스터 안 RBAC 거부: ConfigMap 삭제" no "$MG" delete configmaps -n "$BUILD_NS"
  dry "클러스터 안 허용: $BUILD_NS/telos-build-sources" allow "$MG" "apiVersion: v1
kind: ConfigMap
metadata: {name: telos-build-sources, namespace: $BUILD_NS, labels: {telos.io/managed-by: telos-provisioner}}"
  dry "클러스터 안 거부 (쓰기 범위 정책): telos-jenkins ConfigMap" deny "$MG" "apiVersion: v1
kind: ConfigMap
metadata: {name: telos-build-sources, namespace: telos-jenkins}"
  dry "클러스터 안 거부 (쓰기 범위 정책): repo-gitops ES 가 break-glass 키" deny "$MG" \
    "$(es telos-argocd "repo-gitops-$TENANT-x" openbao-platform platform/ci-engine/break-glass)"
  can "클러스터 안 허용: tokenreviews create (내부 API 호출자 확인)" yes "$MG" create tokenreviews.authentication.k8s.io
  can "클러스터 안 거부: subjectaccessreviews create (auth-delegator 를 주지 않음)" no "$MG" \
    create subjectaccessreviews.authorization.k8s.io
  can "클러스터 안 거부: 대상 클러스터 권한 없음 (대상은 KV kubeconfig 로만)" no "$TG" create namespaces
  PK_AS="$BFF_USER"
  can "대조군 거부: portal-api SA 의 tokenreviews create" no "$MG" create tokenreviews.authentication.k8s.io
  can "대조군 거부: portal-api SA 의 빌드 ConfigMap 쓰기" no "$MG" create configmaps -n "$BUILD_NS"

  # Lease 권한 (두 주체). 네임스페이스와 Role·RoleBinding 은 GitOps 가 둔다(telos-gitops clusters/<mgmt>/portal).
  # 쓰기 범위 정책은 leases 를 대상으로 하지 않는다. 아래 can-i 는 RBAC 만 보므로 정책 쪽은 Lease 서버 dry-run 으로 함께 본다
  if kctl "$MG" get namespace "$IC_NS" >/dev/null 2>&1; then
    for who in "$LOCAL_USER" "$IC_USER"; do
      PK_AS="$who"; w="${who##*:}"
      can "Lease 허용 ($w): create" yes "$MG" create leases.coordination.k8s.io -n "$IC_NS"
      can "Lease 허용 ($w): update $LEASE" yes "$MG" update "leases.coordination.k8s.io/$LEASE" -n "$IC_NS"
      can "Lease 거부 ($w): 다른 이름 update" no "$MG" update leases.coordination.k8s.io/telos-verify-other -n "$IC_NS"
      can "Lease 거부 ($w): delete" no "$MG" delete "leases.coordination.k8s.io/$LEASE" -n "$IC_NS"
      can "Lease 거부 ($w): 다른 네임스페이스 create" no "$MG" create leases.coordination.k8s.io -n telos-portal
      # 만들기 서버 dry-run 은 승인 정책까지 거친다. create 는 이름 제한이 없어 시험 이름으로 본다 (잡혀 있는 Lease 를 건드리지 않는다)
      if r="$(printf 'apiVersion: coordination.k8s.io/v1\nkind: Lease\nmetadata: {name: telos-verify-lease, namespace: %s}\nspec: {holderIdentity: "local:telos-verify", leaseDurationSeconds: 60}\n' "$IC_NS" \
          | pk "$MG" create --dry-run=server -f - 2>&1)"; then pass "Lease 허용 ($w): 만들기 서버 dry-run (승인 정책 포함)"
      else fail "Lease 허용 ($w): 만들기 서버 dry-run (${r:0:200})"; fi
    done
  else
    log "건너뜀: Lease 네임스페이스 $IC_NS 가 아직 없다 (GitOps 포털 실행 바탕·portal-provisioner 앱 뒤 다시 본다)"
  fi
  PK_AS=""

  # 대상 클러스터 kubeconfig (PI-D3): 로컬 SA 토큰, 컨텍스트 이름, 남은 기한. 토큰 값은 화면에 내지 않는다
  (umask 077; curl -s -H @"$OBH" "$OB/v1/kv/data/platform/provisioner/clusters/$T" \
    | jq -r '.data.data.kubeconfig // empty' > "$WORK/kc-target" || true)
  claims="$(yq -r '.users[0].user.token // ""' "$WORK/kc-target" 2>/dev/null | python3 -c '
import base64, json, sys
t = sys.stdin.read().strip()
try:
    p = t.split(".")[1]
    c = json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))
    print(c.get("sub", ""), c.get("exp", 0))
except Exception:
    print("")' || true)"
  expect "대상 kubeconfig: 토큰 주체" "$LOCAL_USER" "${claims% *}"
  expect "대상 kubeconfig: 컨텍스트" "$CTX_TARGET" "$(yq -r '.contexts[0].name // ""' "$WORK/kc-target" 2>/dev/null || true)"
  exp="${claims##* }"; [[ "$exp" =~ ^[0-9]+$ ]] || exp=0
  left=$(( exp - $(date +%s) ))
  # 20일마다 회전하는 30일 토큰이라 남은 기한은 10일 이상이어야 한다 (configure 가 밀렸으면 FAIL)
  if [[ -n "$claims" && "$left" -ge $((10 * 86400)) ]]; then pass "대상 kubeconfig: 남은 기한 $((left / 86400))일"
  else fail "대상 kubeconfig: 남은 기한 부족 또는 읽기 실패 ($((left / 86400))일)"; fi
  rm -f "$WORK/kc-target"

  # OpenBao JWT 로그인 (PI-D2). SA 가 있어야 TokenRequest 를 받는다 (GitOps 앱 전에는 건너뛴다)
  jwt_login() { # SA네임스페이스 SA → 토큰 헤더 파일(JWH)을 채우면 0
    kctl "$MG" -n "$1" create token "$2" --audience openbao --duration 10m 2>/dev/null \
      | jq -R '{role: "telos-provisioner", jwt: .}' \
      | curl -s -X POST --data @- "$OB/v1/auth/jwt-telos-$M/login" \
      | jq -r '.auth.client_token // empty' | { read -r t || true; [[ -n "${t:-}" ]] && (umask 077; printf 'X-Vault-Token: %s\n' "$t" > "$JWH"); }
  }
  if kctl "$MG" -n "$IC_NS" get serviceaccount "$IC_SA" >/dev/null 2>&1; then
    log "== OpenBao JWT 로그인 (jwt-telos-$M, 역할 telos-provisioner)"
    : > "$JWH"
    jwt_login "$IC_NS" "$IC_SA" || true
    if [[ -s "$JWH" ]]; then
      pass "JWT 로그인 ($IC_SA)"
      expect "JWT 토큰 정책" '["default","telos-provisioner"]' \
        "$(curl -s -H @"$JWH" "$OB/v1/auth/token/lookup-self" | jq -c '.data.policies | sort')"
      ttl="$(curl -s -H @"$JWH" "$OB/v1/auth/token/lookup-self" | jq -r '.data.ttl // 0')"
      if [[ "$ttl" -gt 0 && "$ttl" -le 600 ]]; then pass "JWT 토큰 수명 ${ttl}초 (10분 이하)"; else fail "JWT 토큰 수명 (${ttl:-없음}초)"; fi
      jkv() { curl -s -o /dev/null -w '%{http_code}' -H @"$JWH" "$OB/v1/kv/data/$1"; }
      expect "JWT 허용: 대상 클러스터 kubeconfig KV 읽기" 200 "$(jkv "platform/provisioner/clusters/$T")"
      expect "JWT 허용: 도구 계정 KV 읽기" 200 "$(jkv platform/provisioner/container-registry)"
      expect "JWT 허용: 빌드 CA 번들 KV 읽기" 200 "$(jkv platform/provisioner/ca-bundle)"
      expect "JWT 거부: 포털 KV (범위 밖)" 403 "$(jkv platform/portal/database)"
      expect "JWT 거부: break-glass KV (범위 밖)" 403 "$(jkv platform/ci-engine/break-glass)"
      curl -s -o /dev/null -X POST -H @"$JWH" "$OB/v1/auth/token/revoke-self" || true
      : > "$JWH"
    else
      fail "JWT 로그인 ($IC_SA)"
    fi
    if kctl "$MG" -n app-platform-portal-api get serviceaccount portal-api >/dev/null 2>&1; then
      jwt_login app-platform-portal-api portal-api || true
      if [[ -s "$JWH" ]]; then fail "대조군: portal-api SA 가 telos-provisioner 역할로 로그인됨"
      else pass "대조군 거부: portal-api SA 의 telos-provisioner 역할 로그인 (bound_subject)"; fi
      : > "$JWH"
    fi
  else
    log "건너뜀: SA $IC_NS/$IC_SA 가 아직 없다 (GitOps portal-provisioner 앱 전). JWT 로그인은 그 뒤 다시 본다"
  fi
fi

log "== 결과: PASS $passed, FAIL $failed"
[[ "$failed" -eq 0 ]]
