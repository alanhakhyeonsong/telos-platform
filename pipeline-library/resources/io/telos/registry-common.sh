#!/usr/bin/env bash
# OCI Distribution API 공통 함수 (oci-tag.sh, cosign-attach.sh 가 source 한다).
# 자격 증명과 토큰은 0600 curl 설정 파일(-K)로만 넘긴다. 화면·인자에 남기지 않는다.
#
# 호출 전에 정해야 하는 변수: LOG_TAG, IMAGE(<host>/<repository>)
# 환경변수: REGISTRY_AUTH_FILE (docker config.json, auths[host].auth = base64(user:pass)), REGISTRY_CA_FILE (선택)
# registry_login 뒤에 쓸 수 있는 값: HOST, REPO, BASE, WORK, CURL_OPTS, $WORK/auth.cfg

die() { printf '[%s] 오류: %s\n' "$LOG_TAG" "$*" >&2; exit 2; }
log() { printf '[%s] %s\n' "$LOG_TAG" "$*"; }

# 응답 헤더에서 값 하나 (대소문자 무시, 마지막 응답 블록 기준)
header() { tr -d '\r' < "$1" | grep -i "^$2:" | tail -n 1 | sed 's/^[^:]*:[[:space:]]*//' || true; }

# curl 설정 파일 값은 큰따옴표 안에서 \ 와 " 를 이스케이프한다
cfg_quote() { printf '%s' "$1" | sed 's/[\\"]/\\&/g'; }

registry_login() {
  printf '%s' "$IMAGE" | grep -Eqx '[a-z0-9.:-]+(/[a-z0-9._-]+)+' || die "이미지 형식 오류"
  if [ -z "${REGISTRY_AUTH_FILE:-}" ] || [ ! -r "$REGISTRY_AUTH_FILE" ]; then
    die "REGISTRY_AUTH_FILE 을 읽을 수 없다"
  fi
  HOST="${IMAGE%%/*}"
  REPO="${IMAGE#*/}"
  BASE="https://$HOST/v2/$REPO"

  WORK="$(mktemp -d)"
  # REGISTRY_CLEANUP_EXTRA: 앞서 만든 다른 작업 디렉토리 (oci-mirror.sh 처럼 두 번 로그인할 때 앞 디렉토리도 지운다)
  trap 'rm -rf "$WORK" ${REGISTRY_CLEANUP_EXTRA:+"$REGISTRY_CLEANUP_EXTRA"}' EXIT
  umask 077

  # -q 는 첫 인자여야 한다: 작업 공간·HOME 의 .curlrc 를 읽지 않는다 (사용자가 trace 옵션으로 인증 헤더를 남기지 못하게)
  CURL_OPTS=(-q --silent --show-error --max-time 60)
  if [ -n "${REGISTRY_CA_FILE:-}" ] && [ -r "$REGISTRY_CA_FILE" ]; then
    CURL_OPTS+=(--cacert "$REGISTRY_CA_FILE")
  fi

  # config.json 에서 auths[host].auth 를 꺼낸다 (jq·python 없이). 공백·줄바꿈을 지운 뒤 host 항목의 { } 안만 본다
  local host_re flat entry auth_b64 userpass code challenge realm service token
  host_re="$(printf '%s' "$HOST" | sed 's/[][\.*^$/]/\\&/g')"
  flat="$(tr -d ' \t\r\n' < "$REGISTRY_AUTH_FILE")"
  entry="$(printf '%s' "$flat" | sed -n "s/.*\"\(https:\/\/\)\{0,1\}${host_re}\/\{0,1\}\":{\([^}]*\)}.*/\2/p" | head -n 1 || true)"
  auth_b64="$(printf '%s' "$entry" | sed -n 's/.*"auth":"\([A-Za-z0-9+\/=]*\)".*/\1/p' || true)"
  [ -n "$auth_b64" ] || die "$REGISTRY_AUTH_FILE 에 $HOST 자격 증명이 없다"
  userpass="$(printf '%s' "$auth_b64" | base64 -d 2>/dev/null || true)"
  case "$userpass" in *:*) ;; *) die "자격 증명 형식 오류 (user:pass)" ;; esac
  printf 'user = "%s"\n' "$(cfg_quote "$userpass")" > "$WORK/basic.cfg"
  unset flat entry auth_b64 userpass

  # 인증 방식 확인: /v2/ 의 WWW-Authenticate 를 본다
  code="$(curl "${CURL_OPTS[@]}" -o /dev/null -D "$WORK/ping.h" -w '%{http_code}' "https://$HOST/v2/")" || die "레지스트리에 연결하지 못했다"
  challenge="$(header "$WORK/ping.h" 'www-authenticate')"
  case "$code:$challenge" in
    401:[Bb]earer*)
      realm="$(printf '%s' "$challenge" | sed -n 's/.*realm="\([^"]*\)".*/\1/p')"
      service="$(printf '%s' "$challenge" | sed -n 's/.*service="\([^"]*\)".*/\1/p')"
      [ -n "$realm" ] || die "토큰 realm 을 읽지 못했다"
      local token_args=(--get --data-urlencode "scope=repository:$REPO:pull,push")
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
}

# 블롭 하나를 올린다 (이미 있으면 건너뜀). 인자: 파일 경로, sha256:digest
registry_put_blob() {
  local file="$1" digest="$2" code location sep
  code="$(curl "${CURL_OPTS[@]}" -K "$WORK/auth.cfg" --head -o /dev/null -w '%{http_code}' "$BASE/blobs/$digest")" || die "블롭 조회 실패"
  [ "$code" = "200" ] && return 0
  code="$(curl "${CURL_OPTS[@]}" -K "$WORK/auth.cfg" -X POST -D "$WORK/upload.h" -o /dev/null -w '%{http_code}' "$BASE/blobs/uploads/")" \
    || die "블롭 업로드 시작 실패"
  [ "$code" = "202" ] || die "블롭 업로드 시작 HTTP $code"
  location="$(header "$WORK/upload.h" 'location')"
  [ -n "$location" ] || die "업로드 위치(Location)가 없다"
  case "$location" in /*) location="https://$HOST$location" ;; esac
  case "$location" in *\?*) sep='&' ;; *) sep='?' ;; esac
  # -T 는 파일을 메모리에 올리지 않고 흘려 보낸다. 큰 레이어는 기본 60초를 넘을 수 있어 블롭만 REGISTRY_BLOB_MAX_TIME (기본 600초)
  code="$(curl "${CURL_OPTS[@]}" --max-time "${REGISTRY_BLOB_MAX_TIME:-600}" -K "$WORK/auth.cfg" -X PUT -H 'Content-Type: application/octet-stream' \
    -T "$file" -o "$WORK/blob.body" -w '%{http_code}' "${location}${sep}digest=${digest}")" || die "블롭 PUT 실패"
  [ "$code" = "201" ] || die "블롭 PUT HTTP $code: $(head -c 300 "$WORK/blob.body")"
}

sha256_of() { printf 'sha256:%s' "$(sha256sum "$1" | cut -d' ' -f1)"; }
size_of() { wc -c < "$1" | tr -d ' '; }
