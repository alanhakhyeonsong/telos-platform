#!/usr/bin/env bash
# 이미 있는 digest 에 태그를 더한다 (ADR 0013: 재빌드·재push 없이 같은 digest 에 배포 태그).
# OCI Distribution API 만 쓴다(레지스트리 제품 전용 API 를 쓰지 않는다). 같은 태그가 이미 같은 digest 면 성공(멱등).
#
# 사용: oci-tag.sh <host>/<repository> <sha256:digest> <tag>
# 환경변수
#   REGISTRY_AUTH_FILE  docker config.json 경로 (auths[host].auth = base64(user:pass))
#   REGISTRY_CA_FILE    사설 CA (선택). 있으면 --cacert 로 쓴다
# 자격 증명과 토큰은 0600 curl 설정 파일(-K)로만 넘긴다. 화면·인자에 남기지 않는다.
set -euo pipefail

# shellcheck source=registry-common.sh
. "$(dirname "$0")/registry-common.sh"
LOG_TAG=telos-oci-tag

[ "$#" -eq 3 ] || die "사용: oci-tag.sh <host>/<repository> <digest> <tag>"
IMAGE="$1"; DIGEST="$2"; TAG="$3"
printf '%s' "$DIGEST" | grep -Eqx 'sha256:[0-9a-f]{64}' || die "digest 형식 오류"
printf '%s' "$TAG" | grep -Eqx '[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}' || die "태그 형식 오류"
readonly ACCEPT="application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"

# 1·2. 자격 증명과 토큰 (registry-common.sh)
registry_login

# 3. digest 로 매니페스트를 받는다 (바이트 그대로 저장해야 digest 가 유지된다)
code="$(curl "${CURL_OPTS[@]}" -K "$WORK/auth.cfg" -H "Accept: $ACCEPT" \
  -D "$WORK/get.h" -o "$WORK/manifest" -w '%{http_code}' "$BASE/manifests/$DIGEST")" || die "매니페스트 조회 실패"
[ "$code" = "200" ] || die "매니페스트 $DIGEST 조회 HTTP $code"
ctype="$(header "$WORK/get.h" 'content-type')"
[ -n "$ctype" ] || die "Content-Type 이 없다"

# 4. 태그가 이미 같은 digest 면 끝 (멱등)
code="$(curl "${CURL_OPTS[@]}" -K "$WORK/auth.cfg" -H "Accept: $ACCEPT" --head \
  -D "$WORK/tag.h" -o /dev/null -w '%{http_code}' "$BASE/manifests/$TAG")" || die "태그 조회 실패"
if [ "$code" = "200" ] && [ "$(header "$WORK/tag.h" 'docker-content-digest')" = "$DIGEST" ]; then
  log "$TAG 는 이미 $DIGEST 를 가리킨다"
  exit 0
fi

# 5. 같은 바이트를 태그로 PUT 하고 응답 digest 를 확인한다
code="$(curl "${CURL_OPTS[@]}" -K "$WORK/auth.cfg" -X PUT -H "Content-Type: $ctype" \
  --data-binary "@$WORK/manifest" -D "$WORK/put.h" -o "$WORK/put.body" -w '%{http_code}' "$BASE/manifests/$TAG")" \
  || die "태그 PUT 실패"
case "$code" in
  200 | 201) ;;
  *) die "태그 PUT HTTP $code: $(head -c 300 "$WORK/put.body")" ;;
esac
got="$(header "$WORK/put.h" 'docker-content-digest')"
[ "$got" = "$DIGEST" ] || die "PUT 응답 digest 불일치 (기대 $DIGEST, 받음 ${got:-없음})"
log "$HOST/$REPO:$TAG -> $DIGEST"
