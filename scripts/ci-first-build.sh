#!/usr/bin/env bash
# 이미지가 레지스트리에 없는 앱의 첫 CI 빌드를 건다 (재검증 작업 2, 2026-11-25).
# make provision DRY_RUN=false 가 성공한 뒤 provision.sh 가 부른다. 따로 실행해도 된다 (멱등).
#
# 앱마다 판정한다 (프로비저너가 만든 Jenkins 앱 조각 ConfigMap 의 라벨 telos.io/tenant, telos.io/app 이 대상 목록이다):
#   1. 테넌트 GitOps 저장소의 apps/<app>/envs/<첫 배포 환경>/values-image.yaml 의 digest 를 읽는다 (gh api, 운영자 인증)
#      첫 배포 환경 = app.yaml environments 중 이 프로필 인벤토리에 있는 첫 clusterId (CI 자동 배포 대상과 같다)
#   2. 그 digest 가 레지스트리에 있으면 건너뛴다. 파일이 없거나 digest 가 없으면(레지스트리를 새로 만든 재구축) 빌드한다
#   3. main 빌드가 큐에 있거나 진행 중이면 건너뛴다
# 빌드 실행: 멀티브랜치 Job 의 /build 는 브랜치 스캔만 한다. 브랜치 Job <t>/<a>/main 에 건다.
#   파라미터가 아직 없으면 /build, Jenkinsfile 이 파라미터를 등록한 뒤에는 /build 가 400 이라 buildWithParameters (2026-11-25 실측)
# 자격 증명: 포털 도구 계정을 쓴다 (ADR 0017). 레지스트리 조회 robot$telos-portal-read, Jenkins 실행 telos-portal-ci-run.
#   비밀값은 0600 파일(-K, --data @파일)로만 넘기고 화면에 내지 않는다
# 사용: ci-first-build.sh [드라이런 true|false, 기본 false]  드라이런은 판정만 보고 스캔·빌드를 걸지 않는다
# 환경 변수: TELOS_FIRST_BUILD_WAIT_SECONDS (브랜치 Job 이 생기기를 기다리는 시간, 기본 300)
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd jq "brew install jq"
require_cmd gh "brew install gh"
guard_kubeconfig

readonly GITOPS_DIR="${TELOS_GITOPS_DIR:-$ROOT_DIR/../telos-gitops}"
readonly DRY_RUN="${1:-false}"
[[ "$DRY_RUN" == "true" || "$DRY_RUN" == "false" ]] || die "드라이런은 true 또는 false 입니다 (입력: $DRY_RUN)"
readonly WAIT_SECONDS="${TELOS_FIRST_BUILD_WAIT_SECONDS:-300}"
readonly ROBOT_FILE="$TELOS_STATE_DIR/secrets/harbor-robot-telos-portal-read"
readonly CI_RUN_FILE="$TELOS_STATE_DIR/secrets/keycloak-client-telos-portal-ci-run"
readonly KC_TOKEN_URL="https://sso.$TELOS_DOMAIN/realms/telos/protocol/openid-connect/token"
CA_FILE="$(trust_ca_file)"; readonly CA_FILE
readonly CI_NS="telos-jenkins"

[[ -s "$ROBOT_FILE" ]] || die "레지스트리 조회 robot 비밀값이 없습니다: $ROBOT_FILE (make bootstrap)"
[[ -s "$CI_RUN_FILE" ]] || die "Jenkins 실행 계정 비밀값이 없습니다: $CI_RUN_FILE (make bootstrap)"
gh auth status --hostname github.com >/dev/null 2>&1 || die "github.com gh 로그인이 필요합니다 (gh auth login). 테넌트 GitOps 저장소를 읽는다"

(umask 077; mkdir -p "$TELOS_STATE_DIR/provisioner")
WORK="$(mktemp -d "$TELOS_STATE_DIR/provisioner/first-build.XXXXXX")"
chmod 700 "$WORK"
umask 077
cleanup() { rm -rf "$WORK"; pf_close_all; }
trap cleanup EXIT

# 대상 앱 (프로비저너가 만든 앱 조각)
apps="$(kctl "$TELOS_CTX_MGMT" -n "$CI_NS" get configmap -l 'telos.io/managed-by=telos-provisioner,telos.io/app' \
  -o jsonpath='{range .items[*]}{.metadata.labels.telos\.io/tenant}{" "}{.metadata.labels.telos\.io/app}{"\n"}{end}' || true)"
[[ -n "$apps" ]] || { log "프로비저너가 만든 앱 Job 이 없습니다. 첫 빌드를 건너뜁니다"; exit 0; }

pf_open HB "$TELOS_CTX_MGMT" telos-harbor svc/harbor-core 80
pf_open JK "$TELOS_CTX_MGMT" "$CI_NS" svc/jenkins 8080
printf 'user = "%s:%s"\n' "robot\$telos-portal-read" "$(tr -d '\n' < "$ROBOT_FILE")" > "$WORK/hb.cfg"
printf 'grant_type=client_credentials&client_id=telos-portal-ci-run&client_secret=%s' "$(tr -d '\n' < "$CI_RUN_FILE")" > "$WORK/kc.form"
curl -s --cacert "$CA_FILE" --data @"$WORK/kc.form" "$KC_TOKEN_URL" > "$WORK/kc.json" || true
token="$(jq -r '.access_token // empty' "$WORK/kc.json")"
[[ -n "$token" ]] || die "Jenkins 실행 계정 토큰을 받지 못했습니다 ($KC_TOKEN_URL)"
printf 'header = "Authorization: Bearer %s"\n' "$token" > "$WORK/jk.cfg"
unset token
rm -f "$WORK/kc.json" "$WORK/kc.form"

jk() { # 메서드 경로 → 상태 코드, 본문은 $WORK/jk.out
  curl -s -o "$WORK/jk.out" -w '%{http_code}' -K "$WORK/jk.cfg" -X "$1" "$JK$2" || true
}
gh_file() { # 저장소(owner/name) 경로 → 내용, 없으면 빈 값
  gh api -H 'Accept: application/vnd.github.raw' "repos/$1/contents/$2" 2>/dev/null || true
}

git -C "$GITOPS_DIR" fetch -q origin main
known=" ${TELOS_CLUSTERS[*]} "
started=0
skipped=0
while read -r t a <&3; do
  [[ -n "$t" && -n "$a" ]] || continue
  [[ "$t" =~ ^[a-z0-9-]+$ && "$a" =~ ^[a-z0-9-]+$ ]] || die "앱 조각 라벨 형식이 아닙니다: $t/$a"
  url="$(git -C "$GITOPS_DIR" show "origin/main:tenants/$t.yaml" 2>/dev/null | yq -r '.gitopsRepo // ""')"
  repo="$(sed -nE 's#^git@github\.com:([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)\.git$#\1#p' <<<"$url")"
  [[ -n "$repo" ]] || { warn "$t/$a: 테넌트 GitOps 저장소를 모릅니다 (tenants/$t.yaml gitopsRepo). 건너뜀"; continue; }
  env=""
  app_yaml="$(gh_file "$repo" "apps/$a/app.yaml")"
  [[ -n "$app_yaml" ]] || { warn "$t/$a: apps/$a/app.yaml 을 읽지 못했습니다 (gh 인증, 앱 이름). 건너뜀"; continue; }
  # 빌드 전용 앱(environments 가 키로 있고 빈 목록, 예: platform/cert-manager-webhook-dnsplus)은 배포가 없어 첫 빌드 대상이 아니다.
  # 이미지는 Mirror 단계가 레지스트리 밖에 두고 운영자가 필요할 때 빌드한다 (계획 infra-solver-backup-drift S)
  if [[ "$(yq -r '(.environments | tag == "!!seq") and (.environments | length == 0)' <<<"$app_yaml" 2>/dev/null || true)" == "true" ]]; then
    log "$t/$a: 빌드 전용 앱(environments 없음). 첫 빌드 대상이 아니다. 건너뜀"; skipped=$((skipped + 1)); continue
  fi
  for c in $(yq -r '.environments[].clusterId' <<<"$app_yaml" 2>/dev/null || true); do
    if [[ "$known" == *" $c "* ]]; then env="$c"; break; fi
  done
  [[ -n "$env" ]] || { warn "$t/$a: app.yaml 에 이 프로필 배포 환경이 없습니다. 건너뜀"; continue; }

  image="$(gh_file "$repo" "apps/$a/envs/$env/values-image.yaml")"
  digest="$(yq -r '.image.digest // ""' <<<"$image" 2>/dev/null || true)"
  if [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    code="$(curl -s -o /dev/null -w '%{http_code}' -K "$WORK/hb.cfg" \
      "$HB/api/v2.0/projects/$t/repositories/$(jq -rn --arg v "$a" '$v|@uri|@uri')/artifacts/$digest" || true)"
    if [[ "$code" == "200" ]]; then
      log "$t/$a: $env 이미지가 레지스트리에 있다. 건너뜀"; skipped=$((skipped + 1)); continue
    fi
    [[ "$code" == "404" ]] || die "$t/$a: 레지스트리 조회 실패 (HTTP ${code:-없음})"
    log "$t/$a: $env values-image 의 digest 가 레지스트리에 없다. 빌드한다"
  else
    log "$t/$a: $env values-image 가 없다. 빌드한다"
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    log "$t/$a: (드라이런) 빌드 요청을 건너뜀"; started=$((started + 1)); continue
  fi
  # 브랜치 Job 을 기다린다. 앱 Job 은 JCasC 다시 불러오기 뒤 생기고, 브랜치 Job 은 스캔 뒤 생긴다. 한 번만 스캔을 건다
  job="/job/$t/job/$a/job/main"
  scanned=""
  ready=""
  for _ in $(seq 1 $((WAIT_SECONDS / 5))); do
    if [[ "$(jk GET "$job/api/json?tree=name")" == "200" ]]; then ready=1; break; fi
    if [[ -z "$scanned" && "$(jk POST "/job/$t/job/$a/build?delay=0sec")" =~ ^(200|201|302)$ ]]; then scanned=1; fi
    sleep 5
  done
  [[ -n "$ready" ]] || die "$t/$a: ${WAIT_SECONDS}초 안에 브랜치 Job main 이 생기지 않았습니다"

  jk GET "$job/api/json?tree=inQueue,lastBuild%5Bnumber,building%5D" >/dev/null
  if [[ "$(jq -r '.inQueue or (.lastBuild.building // false)' "$WORK/jk.out")" == "true" ]]; then
    log "$t/$a: main 빌드가 이미 큐에 있거나 진행 중이다. 건너뜀"; skipped=$((skipped + 1)); continue
  fi
  code="$(jk POST "$job/build?delay=0sec")"
  [[ "$code" == "400" ]] && code="$(jk POST "$job/buildWithParameters?delay=0sec")"
  [[ "$code" =~ ^(200|201|302)$ ]] || die "$t/$a: 빌드 요청 실패 (HTTP ${code:-없음})"
  log "$t/$a: main 빌드 요청 (HTTP $code)"
  started=$((started + 1))
done 3<<<"$apps"

log "첫 빌드(드라이런 $DRY_RUN): 요청 $started, 건너뜀 $skipped. 빌드가 values-image.yaml 을 게시하면 Argo CD 가 배포한다"
