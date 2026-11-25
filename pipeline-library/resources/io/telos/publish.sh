#!/usr/bin/env bash
# Telos 게시 단계 (design.md §4.2-3·4, §4.4, §4.4.1, ADR 0012·0013).
# 테넌트 GitOps 저장소의 apps/<app>/envs/<env>/values-image.yaml 에 이번 빌드의 digest 를 커밋한다.
# - app.yaml 의 autoDeploy 가 true 일 때만 쓴다. 아니면 생략(exit 0).
# - 순서 역전 검사: 현재 배포된 trace.sourceSha 가 이번 SOURCE_SHA 의 조상이 아니면 생략(exit 0).
# - 같은 digest 에 배포 태그 <env>-<branch>-<UTC YYYYMMDDHHmmss> 를 더한다(oci-tag.sh).
# - push 가 거부되면 원격을 다시 읽고 검사부터 반복한다(최대 3회).
# 비밀값(SSH 키, 레지스트리 자격 증명)은 화면·인자에 남기지 않는다.
#
# 입력 (환경변수)
#   GITOPS_REPO    테넌트 GitOps 저장소. ssh URL. file:// 또는 / 로 시작하면 SSH 설정 없이 쓴다(로컬 시험용)
#   GITOPS_BRANCH  기본 main
#   DEPLOY_ENV     배포 대상 CLUSTER_ID (로컬 프로필: alpha)
#   APP            앱 이름 (apps/<APP>)
#   IMAGE          이미지 저장소 <host>/<project>/<app>
#   IMAGE_TAG      빌드 태그 <branch>-<YYYYMMDDHHmmss>-<sha7>
#   BRANCH_SLUG    정규화한 브랜치 (빌드 태그와 같은 규칙)
#   DIGEST         index digest sha256:<64자>
#   SOURCE_SHA     이번 빌드 커밋 40자
#   BUILD_ID_TEXT  CI 빌드 ID (Jenkins BUILD_TAG)
#   SOURCE_DIR     소스 작업 사본 (기본: 현재 디렉토리). 순서 검사에 이력이 필요하다
#   DEPLOY_JSON    결과 파일 (기본: ./deploy.json). 실제로 커밋했을 때만 쓴다
#   GITOPS_SSH_KEY, GITOPS_KNOWN_HOSTS  기본 /home/jenkins/.telos/gitops/{id,known_hosts}
#   TELOS_OCI_TAG_CMD  태그 추가 명령 (기본: 이 스크립트 옆 oci-tag.sh). 인자: <IMAGE> <DIGEST> <TAG>
set -euo pipefail

readonly BOT_NAME="telos-ci-bot"
readonly BOT_EMAIL="ci-bot@telos.invalid"
readonly MAX_ATTEMPTS=3
readonly CLONE_DEPTH=50

log() { printf '[telos-publish] %s\n' "$*"; }
die() { printf '[telos-publish] 오류: %s\n' "$*" >&2; exit 2; }

require() {
  local name="$1" pattern="$2" value
  value="${!name:-}"
  [ -n "$value" ] || die "$name 가 비어 있다"
  printf '%s' "$value" | grep -Eqx "$pattern" || die "$name 형식이 올바르지 않다"
}

GITOPS_BRANCH="${GITOPS_BRANCH:-main}"
SOURCE_DIR="${SOURCE_DIR:-$PWD}"
DEPLOY_JSON="${DEPLOY_JSON:-$PWD/deploy.json}"
GITOPS_SSH_KEY="${GITOPS_SSH_KEY:-/home/jenkins/.telos/gitops/id}"
GITOPS_KNOWN_HOSTS="${GITOPS_KNOWN_HOSTS:-/home/jenkins/.telos/gitops/known_hosts}"
TELOS_OCI_TAG_CMD="${TELOS_OCI_TAG_CMD:-$(cd "$(dirname "$0")" && pwd)/oci-tag.sh}"

# 경로·YAML 에 들어가는 값은 화이트리스트로 검사한다 (경로 이탈, YAML 주입 방지)
readonly NAME_RE='[a-z0-9]([a-z0-9-]*[a-z0-9])?'
require GITOPS_REPO '[^[:space:]]+'
require GITOPS_BRANCH '[A-Za-z0-9._/-]+'
require DEPLOY_ENV "$NAME_RE"
require APP "$NAME_RE"
require IMAGE '[a-z0-9.:-]+(/[a-z0-9._-]+)+'
require IMAGE_TAG '[a-z0-9][a-z0-9.-]*-[0-9]{14}-[0-9a-f]{7}'
require BRANCH_SLUG '[a-z0-9]([a-z0-9.-]*[a-z0-9])?'
require DIGEST 'sha256:[0-9a-f]{64}'
require SOURCE_SHA '[0-9a-f]{40}'
require BUILD_ID_TEXT '[A-Za-z0-9._+-]+'
git -C "$SOURCE_DIR" cat-file -e "${SOURCE_SHA}^{commit}" 2>/dev/null || die "SOURCE_DIR 에 SOURCE_SHA 커밋이 없다"

APP_FILE="apps/$APP/app.yaml"
IMAGE_FILE="apps/$APP/envs/$DEPLOY_ENV/values-image.yaml"

WORK="$(mktemp -d)"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
REPO_DIR="$WORK/gitops"

# 1. SSH 설정. 키는 현재 사용자 소유 0600 사본으로 쓴다 (마운트 파일은 root 소유라 ssh 권한 검사와 맞지 않을 수 있다)
case "$GITOPS_REPO" in
  file://* | /*)
    log "로컬 저장소 모드: SSH 설정을 건너뛴다"
    ;;
  *)
    [ -s "$GITOPS_SSH_KEY" ] || die "GitOps 쓰기 키가 없다 (OpenBao kv/tenants/<tenant>/gitops-repository/ci, 라이브러리가 GITOPS_SSH_KEY 로 넘긴다)"
    [ -s "$GITOPS_KNOWN_HOSTS" ] || die "known_hosts 가 없다 (ConfigMap telos-build-sources, key ssh_known_hosts)"
    # 끝 줄바꿈이 없는 키는 OpenSSH 가 읽지 못한다(Secret 을 만든 도구에 따라 빠진다). 사본에 줄바꿈을 보장한다
    ( umask 077 && cp "$GITOPS_SSH_KEY" "$WORK/id" && { [ -z "$(tail -c 1 "$WORK/id")" ] || echo >> "$WORK/id"; } )
    export GIT_SSH_COMMAND="ssh -i $WORK/id -o IdentitiesOnly=yes -o UserKnownHostsFile=$GITOPS_KNOWN_HOSTS -o StrictHostKeyChecking=yes -o BatchMode=yes"
    ;;
esac

git clone --quiet --depth "$CLONE_DEPTH" --single-branch --branch "$GITOPS_BRANCH" "$GITOPS_REPO" "$REPO_DIR" \
  || die "GitOps 저장소를 받지 못했다"

gitops() { git -C "$REPO_DIR" "$@"; }

# 2. autoDeploy 확인. true 가 아니면 0 으로 끝낸다
check_auto_deploy() {
  if [ ! -f "$REPO_DIR/$APP_FILE" ]; then
    log "$APP_FILE 이 없다, 게시 생략"
    exit 0
  fi
  if ! grep -Eq '^autoDeploy:[[:space:]]*true[[:space:]]*(#.*)?$' "$REPO_DIR/$APP_FILE"; then
    log "autoDeploy=false, 게시 생략"
    exit 0
  fi
}

# 3. 순서 역전 검사 (design.md §4.2-4)
check_order() {
  local current=""
  if [ -f "$REPO_DIR/$IMAGE_FILE" ]; then
    current="$(sed -n 's/^[[:space:]][[:space:]]*sourceSha:[[:space:]]*"\{0,1\}\([0-9a-f]\{40\}\)"\{0,1\}[[:space:]]*$/\1/p' "$REPO_DIR/$IMAGE_FILE" | head -n 1 || true)"
  fi
  if [ -z "$current" ]; then
    log "현재 배포 기록 없음, 첫 게시"
    return 0
  fi
  if [ "$current" = "$SOURCE_SHA" ]; then
    # 같은 소스를 다시 빌드해 digest 가 바뀌었으면(레지스트리를 새로 만든 재구축 등) 새 digest 로 게시한다 (2026-11-25)
    local current_digest
    current_digest="$(sed -n 's/^[[:space:]][[:space:]]*digest:[[:space:]]*"\{0,1\}\(sha256:[0-9a-f]\{64\}\)"\{0,1\}[[:space:]]*$/\1/p' "$REPO_DIR/$IMAGE_FILE" | head -n 1 || true)"
    if [ "$current_digest" = "$DIGEST" ]; then
      log "이미 $SOURCE_SHA ($DIGEST) 가 배포 기록에 있다, 할 일 없음"
      exit 0
    fi
    log "같은 소스 $SOURCE_SHA 의 새 digest, 다시 게시한다"
    return 0
  fi
  if ! git -C "$SOURCE_DIR" cat-file -e "${current}^{commit}" 2>/dev/null; then
    die "현재 배포 SHA $current 가 소스 이력에 없다 (얕은 체크아웃이거나 이력이 다시 쓰였다). 운영자 확인 필요"
  fi
  if ! git -C "$SOURCE_DIR" merge-base --is-ancestor "$current" "$SOURCE_SHA"; then
    log "순서 역전: 더 새 SHA 가 이미 배포됨, 게시 생략 (배포 $current, 이번 $SOURCE_SHA)"
    exit 0
  fi
  log "순서 검사 통과: $current 는 $SOURCE_SHA 의 조상"
}

# 5. values-image.yaml 전체를 봇이 쓴다
write_image_file() {
  mkdir -p "$REPO_DIR/$(dirname "$IMAGE_FILE")"
  cat > "$REPO_DIR/$IMAGE_FILE" <<EOF
# 게시·승격 단계만 쓴다 (design.md §4.4.1, ADR 0013). 사람이 고치지 않는다.
image:
  repository: $IMAGE
  tag: $DEPLOY_TAG
  digest: $DIGEST
trace:
  sourceSha: $SOURCE_SHA
  buildTag: $IMAGE_TAG
  buildId: "$BUILD_ID_TEXT"
EOF
}

# 6. 변경이 그 파일 하나뿐인지 확인한다
verify_only_image_file() {
  local changes path
  changes="$(gitops status --porcelain --untracked-files=all)"
  [ -n "$changes" ] || die "변경이 없다 (예상하지 못한 상태)"
  while IFS= read -r line; do
    path="${line:3}"
    [ "$path" = "$IMAGE_FILE" ] || die "예상 밖 변경: $line"
  done <<EOF
$changes
EOF
}

# 4. 배포 태그는 배포 요청 시각으로 한 번만 정한다
DEPLOY_TAG="${DEPLOY_ENV}-${BRANCH_SLUG}-$(date -u +%Y%m%d%H%M%S)"
tagged=0
attempt=1
while :; do
  if [ "$attempt" -gt 1 ]; then
    log "push 거부, 원격을 다시 읽는다 ($attempt/$MAX_ATTEMPTS)"
    gitops fetch --quiet --depth "$CLONE_DEPTH" origin "$GITOPS_BRANCH" || die "fetch 실패"
    gitops reset --quiet --hard FETCH_HEAD
  fi
  check_auto_deploy
  check_order
  if [ "$tagged" -eq 0 ]; then
    log "배포 태그 $DEPLOY_TAG 를 $DIGEST 에 추가"
    "$TELOS_OCI_TAG_CMD" "$IMAGE" "$DIGEST" "$DEPLOY_TAG" || die "배포 태그 추가 실패"
    tagged=1
  fi
  write_image_file
  verify_only_image_file
  gitops add -- "$IMAGE_FILE"
  gitops -c user.name="$BOT_NAME" -c user.email="$BOT_EMAIL" commit --quiet \
    -m "deploy($APP): $DEPLOY_ENV $DEPLOY_TAG (${SOURCE_SHA:0:7})"
  if gitops push --quiet origin "HEAD:refs/heads/$GITOPS_BRANCH"; then
    break
  fi
  if [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
    die "push 가 $MAX_ATTEMPTS 회 실패했다"
  fi
  attempt=$((attempt + 1))
done

# 7. 결과 기록
GITOPS_COMMIT="$(gitops rev-parse HEAD)"
cat > "$DEPLOY_JSON" <<EOF
{
  "env": "$DEPLOY_ENV",
  "deployTag": "$DEPLOY_TAG",
  "digest": "$DIGEST",
  "gitopsCommit": "$GITOPS_COMMIT"
}
EOF
log "게시 완료: $IMAGE_FILE @ $GITOPS_COMMIT"
