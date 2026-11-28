#!/usr/bin/env bash
# 서명된 이미지를 다른 레지스트리로 digest 그대로 복사한다 (계획 infra-solver-backup-drift S, ADR 0025).
# 부트스트랩이 신뢰 레지스트리(Harbor)보다 먼저 받아야 하는 이미지(DNS-01 솔버)를 클러스터 밖 레지스트리에 둔다.
#
# 복사 대상: 이미지 digest(인덱스면 하위 매니페스트와 블롭 전부), cosign 서명 태그 sha256-<hex>.sig,
#            attestation 태그 sha256-<hex>.att, 빌드 태그.
# 매니페스트는 받은 바이트 그대로 올린다. 올린 뒤 대상이 돌려준 digest 가 원본과 다르면 실패한다(digest 를 바꾸지 않는다).
# OCI Distribution API 만 쓴다(레지스트리 제품 전용 API 를 쓰지 않는다). 이미 있는 블롭은 건너뛴다(멱등).
#
# 사용: oci-mirror.sh <원본 host/repository> <sha256:digest> <대상 host/repository> <태그>
# 환경변수
#   REGISTRY_AUTH_FILE        docker config.json 경로. 원본·대상 두 호스트의 auths 가 있어야 한다
#   SRC_CA_FILE               원본 사설 CA (선택)
#   DST_CA_FILE               대상 사설 CA (선택. 공인 레지스트리는 비운다)
#   MIRROR_REQUIRE_SIGNATURE  true(기본)면 원본에 .sig·.att 가 없을 때 실패한다
# 자격 증명과 토큰은 0600 curl 설정 파일(-K)로만 넘긴다. 화면·인자에 남기지 않는다.
set -euo pipefail

# shellcheck source=registry-common.sh
. "$(dirname "$0")/registry-common.sh"
LOG_TAG=telos-oci-mirror

[ "$#" -eq 4 ] || die "사용: oci-mirror.sh <원본 host/repository> <digest> <대상 host/repository> <tag>"
SRC_IMAGE="$1"; DIGEST="$2"; DST_IMAGE="$3"; TAG="$4"
printf '%s' "$DIGEST" | grep -Eqx 'sha256:[0-9a-f]{64}' || die "digest 형식 오류"
printf '%s' "$TAG" | grep -Eqx '[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}' || die "태그 형식 오류"
[ "$SRC_IMAGE" != "$DST_IMAGE" ] || die "원본과 대상이 같다"
REQUIRE_SIGNATURE="${MIRROR_REQUIRE_SIGNATURE:-true}"
case "$REQUIRE_SIGNATURE" in true | false) ;; *) die "MIRROR_REQUIRE_SIGNATURE 는 true 또는 false" ;; esac
readonly ACCEPT="application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"
readonly MAX_DEPTH=2   # 인덱스 → 매니페스트 (인덱스 안 인덱스 한 번까지)

# 1. 두 레지스트리 로그인. registry_login 은 전역 값(HOST, REPO, BASE, WORK, CURL_OPTS)을 쓰므로 원본 값을 옮겨 둔다.
#    두 번째 로그인 뒤 전역 값은 대상이다 (registry_put_blob 이 대상으로 올린다)
IMAGE="$SRC_IMAGE"; REGISTRY_CA_FILE="${SRC_CA_FILE:-}"
registry_login
S_WORK="$WORK"; S_BASE="$BASE"; S_OPTS=("${CURL_OPTS[@]}")
REGISTRY_CLEANUP_EXTRA="$S_WORK"   # 두 번째 로그인이 실패해도 원본 작업 디렉토리(자격 증명 파일)를 지운다
IMAGE="$DST_IMAGE"; REGISTRY_CA_FILE="${DST_CA_FILE:-}"
registry_login
D_WORK="$WORK"; D_BASE="$BASE"; D_OPTS=("${CURL_OPTS[@]}")
trap 'rm -rf "$S_WORK" "$D_WORK"' EXIT
[ "$S_BASE" != "$D_BASE" ] || die "원본과 대상이 같다"

s_curl() { curl "${S_OPTS[@]}" -K "$S_WORK/auth.cfg" "$@"; }
d_curl() { curl "${D_OPTS[@]}" -K "$D_WORK/auth.cfg" "$@"; }

# 매니페스트 안의 digest 목록 (인덱스는 하위 매니페스트, 매니페스트는 config·레이어). 순서 유지, 중복 제거.
# OCI 1.1 subject(가리키는 대상 매니페스트)는 블롭이 아니므로 뺀다
digests_in() {
  tr -d ' \t\r\n' < "$1" | sed 's/"subject":{[^{}]*}//' | grep -o '"digest":"sha256:[0-9a-f]\{64\}"' | sed 's/.*"\(sha256:[0-9a-f]*\)"$/\1/' | awk '!seen[$0]++' || true
}

# 원본 매니페스트를 받는다. 인자: 참조(digest 또는 태그), 저장 파일. 결과: M_CODE, M_TYPE
get_manifest() {
  M_CODE="$(s_curl -H "Accept: $ACCEPT" -D "$S_WORK/get.h" -o "$2" -w '%{http_code}' "$S_BASE/manifests/$1")" \
    || die "원본 매니페스트 조회 실패 ($1)"
  M_TYPE="$(header "$S_WORK/get.h" 'content-type')"
}

# 대상에 매니페스트를 올리고 digest 를 확인한다. 인자: 파일, Content-Type, 참조(digest 또는 태그), 기대 digest
put_manifest() {
  local code got
  code="$(d_curl -X PUT -H "Content-Type: $2" --data-binary "@$1" -D "$D_WORK/put.h" -o "$D_WORK/put.body" \
    -w '%{http_code}' "$D_BASE/manifests/$3")" || die "대상 매니페스트 PUT 실패 ($3)"
  case "$code" in
    200 | 201) ;;
    *) die "대상 매니페스트 $3 PUT HTTP $code: $(head -c 300 "$D_WORK/put.body")" ;;
  esac
  got="$(header "$D_WORK/put.h" 'docker-content-digest')"
  [ -n "$got" ] || got="$(sha256_of "$1")"
  [ "$got" = "$4" ] || die "대상 digest 불일치 ($3: 기대 $4, 받음 $got)"
}

# 블롭 하나를 복사한다 (대상에 있으면 받지 않는다). 받은 내용의 digest 를 확인한 뒤 올린다
copy_blob() {
  local d="$1" code
  code="$(d_curl --head -o /dev/null -w '%{http_code}' "$D_BASE/blobs/$d")" || die "대상 블롭 조회 실패 ($d)"
  [ "$code" = "200" ] && return 0
  # 리다이렉트(저장소 백엔드)는 https 로만, 3번까지. 호스트가 바뀌면 curl 이 인증 헤더를 보내지 않는다. 내용은 아래 sha256 으로 확인한다
  code="$(s_curl --max-time "${REGISTRY_BLOB_MAX_TIME:-600}" -L --proto-redir =https --max-redirs 3 \
    -o "$S_WORK/blob" -w '%{http_code}' "$S_BASE/blobs/$d")" || die "원본 블롭 받기 실패 ($d)"
  [ "$code" = "200" ] || die "원본 블롭 $d HTTP $code"
  [ "$(sha256_of "$S_WORK/blob")" = "$d" ] || die "원본 블롭 digest 불일치 ($d)"
  registry_put_blob "$S_WORK/blob" "$d"
  rm -f "$S_WORK/blob"
}

# 매니페스트(또는 인덱스)를 digest 로 복사한다. 하위 것을 먼저 올린다 (레지스트리는 참조 대상이 없는 매니페스트를 거부한다)
copy_manifest() {
  local d="$1" depth="$2" f type child
  [ "$depth" -le "$MAX_DEPTH" ] || die "인덱스 중첩이 너무 깊다 ($d)"
  f="$S_WORK/manifest-${d#sha256:}"
  get_manifest "$d" "$f"
  [ "$M_CODE" = "200" ] || die "원본 매니페스트 $d HTTP $M_CODE"
  type="$M_TYPE"
  [ "$(sha256_of "$f")" = "$d" ] || die "원본 매니페스트 digest 불일치 ($d)"
  case "$type" in
    application/vnd.oci.image.index.v1+json* | application/vnd.docker.distribution.manifest.list.v2+json*)
      for child in $(digests_in "$f"); do copy_manifest "$child" $((depth + 1)); done ;;
    application/vnd.oci.image.manifest.v1+json* | application/vnd.docker.distribution.manifest.v2+json*)
      for child in $(digests_in "$f"); do copy_blob "$child"; done ;;
    *) die "알 수 없는 매니페스트 형식 ($d: ${type:-없음})" ;;
  esac
  put_manifest "$f" "$type" "$d" "$d"
}

# 2. 이미지 (digest 그대로)
copy_manifest "$DIGEST" 0
log "이미지 $DST_IMAGE@$DIGEST"

# 3. 빌드 태그 (같은 바이트를 태그로)
get_manifest "$DIGEST" "$S_WORK/top"
put_manifest "$S_WORK/top" "$M_TYPE" "$TAG" "$DIGEST"
log "태그 $DST_IMAGE:$TAG"

# 4. 서명·attestation (cosign 저장 형식 태그). 매니페스트 바이트를 그대로 옮기므로 검증 결과가 원본과 같다
for kind in sig att; do
  ref="sha256-${DIGEST#sha256:}.$kind"
  get_manifest "$ref" "$S_WORK/$kind.json"
  case "$M_CODE" in
    200)
      for child in $(digests_in "$S_WORK/$kind.json"); do copy_blob "$child"; done
      put_manifest "$S_WORK/$kind.json" "$M_TYPE" "$ref" "$(sha256_of "$S_WORK/$kind.json")"
      log "$kind $DST_IMAGE:$ref"
      ;;
    404)
      if [ "$REQUIRE_SIGNATURE" = "true" ]; then die "원본에 $ref 가 없다 (서명·SBOM 없는 이미지는 미러하지 않는다)"; fi
      log "원본에 $ref 가 없다. 건너뜀"
      ;;
    *) die "원본 $ref 조회 HTTP $M_CODE" ;;
  esac
done

# 5. 최종 확인: 대상의 digest 참조와 태그가 모두 같은 digest 다
for ref in "$DIGEST" "$TAG"; do
  code="$(d_curl -H "Accept: $ACCEPT" --head -D "$D_WORK/head.h" -o /dev/null -w '%{http_code}' "$D_BASE/manifests/$ref")" \
    || die "대상 확인 조회 실패 ($ref)"
  [ "$code" = "200" ] || die "대상 확인 $ref HTTP $code"
  got="$(header "$D_WORK/head.h" 'docker-content-digest')"
  [ "$got" = "$DIGEST" ] || die "대상 확인 digest 불일치 ($ref: 기대 $DIGEST, 받음 ${got:-없음})"
done
printf 'TELOS_MIRROR %s@%s\n' "$DST_IMAGE" "$DIGEST"
