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

die() { printf '[telos-oci-tag] 오류: %s\n' "$*" >&2; exit 2; }
log() { printf '[telos-oci-tag] %s\n' "$*"; }

[ "$#" -eq 3 ] || die "사용: oci-tag.sh <host>/<repository> <digest> <tag>"
IMAGE="$1"; DIGEST="$2"; TAG="$3"
printf '%s' "$IMAGE" | grep -Eqx '[a-z0-9.:-]+(/[a-z0-9._-]+)+' || die "이미지 형식 오류"
printf '%s' "$DIGEST" | grep -Eqx 'sha256:[0-9a-f]{64}' || die "digest 형식 오류"
printf '%s' "$TAG" | grep -Eqx '[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}' || die "태그 형식 오류"
if [ -z "${REGISTRY_AUTH_FILE:-}" ] || [ ! -r "$REGISTRY_AUTH_FILE" ]; then
  die "REGISTRY_AUTH_FILE 을 읽을 수 없다"
fi

HOST="${IMAGE%%/*}"
REPO="${IMAGE#*/}"
BASE="https://$HOST/v2/$REPO"
readonly ACCEPT="application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
umask 077

CURL_OPTS=(--silent --show-error --max-time 60)
if [ -n "${REGISTRY_CA_FILE:-}" ] && [ -r "$REGISTRY_CA_FILE" ]; then
  CURL_OPTS+=(--cacert "$REGISTRY_CA_FILE")
fi

# 1. config.json 에서 auths[host].auth 를 꺼낸다 (jq·python 없이). 공백·줄바꿈을 지운 뒤 host 항목의 { } 안만 본다
host_re="$(printf '%s' "$HOST" | sed 's/[][\.*^$/]/\\&/g')"
flat="$(tr -d ' \t\r\n' < "$REGISTRY_AUTH_FILE")"
entry="$(printf '%s' "$flat" | sed -n "s/.*\"\(https:\/\/\)\{0,1\}${host_re}\/\{0,1\}\":{\([^}]*\)}.*/\2/p" | head -n 1 || true)"
auth_b64="$(printf '%s' "$entry" | sed -n 's/.*"auth":"\([A-Za-z0-9+\/=]*\)".*/\1/p' || true)"
[ -n "$auth_b64" ] || die "$REGISTRY_AUTH_FILE 에 $HOST 자격 증명이 없다"
userpass="$(printf '%s' "$auth_b64" | base64 -d 2>/dev/null || true)"
case "$userpass" in *:*) ;; *) die "자격 증명 형식 오류 (user:pass)" ;; esac
unset flat entry auth_b64

# curl 설정 파일 값은 큰따옴표 안에서 \ 와 " 를 이스케이프한다
cfg_quote() { printf '%s' "$1" | sed 's/[\\"]/\\&/g'; }
printf 'user = "%s"\n' "$(cfg_quote "$userpass")" > "$WORK/basic.cfg"
unset userpass

# 응답 헤더에서 값 하나 (대소문자 무시, 마지막 응답 블록 기준)
header() { tr -d '\r' < "$1" | grep -i "^$2:" | tail -n 1 | sed 's/^[^:]*:[[:space:]]*//' || true; }

# 2. 인증 방식 확인: /v2/ 의 WWW-Authenticate 를 본다
code="$(curl "${CURL_OPTS[@]}" -o /dev/null -D "$WORK/ping.h" -w '%{http_code}' "https://$HOST/v2/")" || die "레지스트리에 연결하지 못했다"
challenge="$(header "$WORK/ping.h" 'www-authenticate')"
case "$code:$challenge" in
  401:[Bb]earer*)
    realm="$(printf '%s' "$challenge" | sed -n 's/.*realm="\([^"]*\)".*/\1/p')"
    service="$(printf '%s' "$challenge" | sed -n 's/.*service="\([^"]*\)".*/\1/p')"
    [ -n "$realm" ] || die "토큰 realm 을 읽지 못했다"
    token_args=(--get --data-urlencode "scope=repository:$REPO:pull,push")
    if [ -n "$service" ]; then token_args+=(--data-urlencode "service=$service"); fi
    curl "${CURL_OPTS[@]}" --fail -K "$WORK/basic.cfg" "${token_args[@]}" -o "$WORK/token.json" "$realm" \
      || die "토큰 발급 실패"
    token="$(tr -d ' \t\r\n' < "$WORK/token.json" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"
    [ -n "$token" ] || token="$(tr -d ' \t\r\n' < "$WORK/token.json" | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')"
    printf '%s' "$token" | grep -Eqx '[A-Za-z0-9._~+/=-]+' || die "토큰 형식 오류"
    printf 'header = "Authorization: Bearer %s"\n' "$token" > "$WORK/auth.cfg"
    unset token
    ;;
  401:[Bb]asic*) cp "$WORK/basic.cfg" "$WORK/auth.cfg" ;;
  200:*) : > "$WORK/auth.cfg" ;;
  *) die "/v2/ 응답이 예상과 다르다 (HTTP $code)" ;;
esac
rm -f "$WORK/token.json"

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
