#!/usr/bin/env bash
# cosign 서명을 레지스트리에 붙인다 (cosign 바이너리 없이, design.md §3.8, §3.13.10 E7).
# 서명 자체는 Jenkins Controller 가 OpenBao Transit 으로 만들고(개인키는 OpenBao 밖으로 나가지 않는다), 이 스크립트는
# cosign 의 서명 저장 형식(태그 sha256-<hex>.sig, simplesigning 레이어 + 서명 주석)으로 올리기만 한다.
#
# 사용: cosign-attach.sh <host>/<repository> <sha256:digest> <payload 파일> <서명 base64 파일>
#       cosign-attach.sh --attestation <predicateType> <host>/<repository> <sha256:digest> <DSSE 봉투 파일>
# 서명은 태그 sha256-<hex>.sig, attestation 은 sha256-<hex>.att 에 둔다.
# 같은 digest 를 다시 올리면 그 태그의 매니페스트를 새 것 하나로 바꾼다 (유효한 서명 하나면 검증된다)
set -euo pipefail
# shellcheck source=registry-common.sh
. "$(dirname "$0")/registry-common.sh"
LOG_TAG=telos-cosign-attach

MODE=signature
if [ "${1:-}" = "--attestation" ]; then
  MODE=attestation
  [ "$#" -eq 5 ] || die "사용: cosign-attach.sh --attestation <predicateType> <host>/<repository> <digest> <envelope>"
  PREDICATE="$2"; IMAGE="$3"; DIGEST="$4"; PAYLOAD="$5"
  printf '%s' "$PREDICATE" | grep -Eqx 'https://[A-Za-z0-9./_-]+' || die "predicateType 형식 오류"
else
  [ "$#" -eq 4 ] || die "사용: cosign-attach.sh <host>/<repository> <digest> <payload> <signature-b64>"
  IMAGE="$1"; DIGEST="$2"; PAYLOAD="$3"; SIGFILE="$4"
  SIG="$(tr -d ' \t\r\n' < "$SIGFILE")"
  printf '%s' "$SIG" | grep -Eqx '[A-Za-z0-9+/=]+' || die "서명 형식 오류 (base64)"
fi
printf '%s' "$DIGEST" | grep -Eqx 'sha256:[0-9a-f]{64}' || die "digest 형식 오류"
[ -s "$PAYLOAD" ] || die "payload 파일이 없다"

registry_login

# 페이로드가 이 digest 를 가리키는지 확인한다 (다른 이미지에 붙이지 않게)
if [ "$MODE" = signature ]; then
  grep -q "\"docker-manifest-digest\":\"$DIGEST\"" "$PAYLOAD" || die "payload 의 digest 가 $DIGEST 와 다르다"
  LAYER_TYPE=application/vnd.dev.cosign.simplesigning.v1+json
  ANNOTATIONS="$(printf '"dev.cosignproject.cosign/signature":"%s"' "$SIG")"
  TAG="sha256-${DIGEST#sha256:}.sig"
else
  # DSSE 봉투의 payload(base64)를 풀어 subject digest 를 확인한다
  sed -n 's/.*"payload":"\([A-Za-z0-9+\/=]*\)".*/\1/p' "$PAYLOAD" | base64 -d 2>/dev/null \
    | grep -q "\"sha256\":\"${DIGEST#sha256:}\"" || die "attestation subject 가 $DIGEST 와 다르다"
  LAYER_TYPE=application/vnd.dsse.envelope.v1+json
  ANNOTATIONS="$(printf '"dev.cosignproject.cosign/signature":"","predicateType":"%s"' "$PREDICATE")"
  TAG="sha256-${DIGEST#sha256:}.att"
fi

# 1. 페이로드 블롭
payload_digest="$(sha256_of "$PAYLOAD")"; payload_size="$(size_of "$PAYLOAD")"
registry_put_blob "$PAYLOAD" "$payload_digest"

# 2. config 블롭 (cosign 이 쓰는 최소 config)
printf '{"architecture":"","created":"0001-01-01T00:00:00Z","history":[{"created":"0001-01-01T00:00:00Z"}],"os":"","rootfs":{"type":"layers","diff_ids":["%s"]},"config":{}}' \
  "$payload_digest" > "$WORK/config.json"
config_digest="$(sha256_of "$WORK/config.json")"; config_size="$(size_of "$WORK/config.json")"
registry_put_blob "$WORK/config.json" "$config_digest"

# 3. 매니페스트를 태그(.sig 또는 .att)로 올린다
printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"mediaType":"application/vnd.oci.image.config.v1+json","size":%s,"digest":"%s"},"layers":[{"mediaType":"%s","size":%s,"digest":"%s","annotations":{%s}}]}' \
  "$config_size" "$config_digest" "$LAYER_TYPE" "$payload_size" "$payload_digest" "$ANNOTATIONS" > "$WORK/sig-manifest.json"
code="$(curl "${CURL_OPTS[@]}" -K "$WORK/auth.cfg" -X PUT -H 'Content-Type: application/vnd.oci.image.manifest.v1+json' \
  --data-binary "@$WORK/sig-manifest.json" -o "$WORK/put.body" -w '%{http_code}' "$BASE/manifests/$TAG")" || die "서명 매니페스트 PUT 실패"
case "$code" in
  200 | 201) ;;
  *) die "서명 매니페스트 PUT HTTP $code: $(head -c 300 "$WORK/put.body")" ;;
esac
log "$HOST/$REPO:$TAG ($MODE, 대상 $DIGEST)"
