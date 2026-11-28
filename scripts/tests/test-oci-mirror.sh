#!/usr/bin/env bash
# pipeline-library oci-mirror.sh 시험 (계획 infra-solver-backup-drift S). 클러스터·자격 증명 없이 로컬 Docker 로 돈다.
#   TLS 를 켠 registry 두 개(원본, 대상)를 임시로 띄우고, 원본에 두 아키텍처 인덱스와 cosign 형식 서명·attestation 을
#   cosign-attach.sh 로 만든 뒤 oci-mirror.sh 로 복사한다.
# 확인: 인덱스·하위 매니페스트·블롭·.sig·.att·태그가 같은 digest 로 대상에 있다, 두 번째 실행이 성공한다(멱등),
#       서명 없는 digest 는 거부하고 MIRROR_REQUIRE_SIGNATURE=false 면 복사한다(대조군), 원본과 대상이 같으면 거부한다.
#       Basic 인증 원본에서 복사된다, 대상 자격 증명이 틀리면 실패하고 작업 디렉토리(자격 증명 파일)를 남기지 않는다,
#       subject 가 있는 매니페스트(OCI 1.1 referrer)를 블롭으로 취급하지 않는다.
# 사용: scripts/tests/test-oci-mirror.sh   (Docker 가 없으면 건너뛴다)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="$ROOT/pipeline-library/resources/io/telos"
readonly REGISTRY_IMAGE="registry:3.0.0@sha256:6c5666b861f3505b116bb9aa9b25175e71210414bd010d92035ff64018f9457e"
readonly NAME_PREFIX="telos-test-oci-mirror"
PASS=0
FAIL=0
pass() { printf '[PASS] %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf '[FAIL] %s\n' "$1"; FAIL=$((FAIL + 1)); }

if ! docker info >/dev/null 2>&1; then
  echo "[test-oci-mirror] Docker 가 없어 건너뜀"
  exit 0
fi
command -v openssl >/dev/null || { echo "openssl 이 필요하다"; exit 2; }
command -v jq >/dev/null || { echo "jq 가 필요하다"; exit 2; }

T="$(mktemp -d)"
cleanup() {
  docker rm -f "$NAME_PREFIX-src" "$NAME_PREFIX-dst" "$NAME_PREFIX-auth" >/dev/null 2>&1 || true
  rm -rf "$T"
}
trap cleanup EXIT

# 1. 자체 서명 인증서 (127.0.0.1) 와 registry 두 개. 포트는 Docker 가 고른다
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=127.0.0.1" \
  -addext "subjectAltName=IP:127.0.0.1" -keyout "$T/tls.key" -out "$T/tls.crt" >/dev/null 2>&1
chmod 0644 "$T/tls.key" "$T/tls.crt"
for side in src dst; do
  docker run -d --name "$NAME_PREFIX-$side" -p 127.0.0.1::5000 -v "$T:/certs:ro" \
    -e REGISTRY_HTTP_TLS_CERTIFICATE=/certs/tls.crt -e REGISTRY_HTTP_TLS_KEY=/certs/tls.key \
    "$REGISTRY_IMAGE" >/dev/null
done
SRC_HOST="127.0.0.1:$(docker port "$NAME_PREFIX-src" 5000/tcp | head -1 | sed 's/.*://')"
DST_HOST="127.0.0.1:$(docker port "$NAME_PREFIX-dst" 5000/tcp | head -1 | sed 's/.*://')"
for h in "$SRC_HOST" "$DST_HOST"; do
  for _ in $(seq 1 30); do curl -s --cacert "$T/tls.crt" -o /dev/null "https://$h/v2/" && break; sleep 1; done
done

# 인증 없는 registry 지만 registry-common.sh 는 호스트 항목을 요구한다
dummy="$(printf 'test:test' | base64)"
printf '{"auths":{"%s":{"auth":"%s"},"%s":{"auth":"%s"}}}' "$SRC_HOST" "$dummy" "$DST_HOST" "$dummy" > "$T/config.json"
export REGISTRY_AUTH_FILE="$T/config.json"
SRC="$SRC_HOST/platform/cert-manager-webhook-dnsplus"
DST="$DST_HOST/owner/telos-cert-manager-webhook-dnsplus"
C=(-s --cacert "$T/tls.crt")

# 2. 원본 픽스처: 아키텍처 두 개의 매니페스트 + 인덱스 (블롭·매니페스트는 OCI API 로 직접 올린다)
put_blob() { # 파일 → digest
  local d loc
  d="sha256:$(shasum -a 256 "$1" | cut -d' ' -f1)"
  loc="$(curl "${C[@]}" -X POST -D - -o /dev/null "https://$SRC_HOST/v2/platform/cert-manager-webhook-dnsplus/blobs/uploads/" \
    | tr -d '\r' | awk 'tolower($1)=="location:"{print $2}')"
  case "$loc" in /*) loc="https://$SRC_HOST$loc" ;; esac
  case "$loc" in *\?*) loc="$loc&digest=$d" ;; *) loc="$loc?digest=$d" ;; esac
  curl "${C[@]}" -X PUT -H 'Content-Type: application/octet-stream' --data-binary "@$1" -o /dev/null "$loc"
  printf '%s' "$d"
}
put_manifest() { # 파일 Content-Type 참조 → digest
  curl "${C[@]}" -X PUT -H "Content-Type: $2" --data-binary "@$1" -D - -o /dev/null \
    "https://$SRC_HOST/v2/platform/cert-manager-webhook-dnsplus/manifests/$3" | tr -d '\r' | awk 'tolower($1)=="docker-content-digest:"{print $2}'
}
size() { wc -c < "$1" | tr -d ' '; }
children=""
for arch in amd64 arm64; do
  head -c 4096 /dev/urandom > "$T/layer-$arch"
  printf '{"architecture":"%s","os":"linux","rootfs":{"type":"layers","diff_ids":[]},"config":{}}' "$arch" > "$T/config-$arch"
  ld="$(put_blob "$T/layer-$arch")"; cd_="$(put_blob "$T/config-$arch")"
  printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"mediaType":"application/vnd.oci.image.config.v1+json","size":%s,"digest":"%s"},"layers":[{"mediaType":"application/vnd.oci.image.layer.v1.tar","size":%s,"digest":"%s"}]}' \
    "$(size "$T/config-$arch")" "$cd_" "$(size "$T/layer-$arch")" "$ld" > "$T/manifest-$arch"
  md="$(put_manifest "$T/manifest-$arch" application/vnd.oci.image.manifest.v1+json "sha256:$(shasum -a 256 "$T/manifest-$arch" | cut -d' ' -f1)")"
  children="$children${children:+,}$(printf '{"mediaType":"application/vnd.oci.image.manifest.v1+json","size":%s,"digest":"%s","platform":{"architecture":"%s","os":"linux"}}' "$(size "$T/manifest-$arch")" "$md" "$arch")"
done
printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[%s]}' "$children" > "$T/index"
DIGEST="sha256:$(shasum -a 256 "$T/index" | cut -d' ' -f1)"
put_manifest "$T/index" application/vnd.oci.image.index.v1+json "$DIGEST" >/dev/null

# 서명 없는 두 번째 이미지 (대조군)
printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[%s]}' "${children%%\},*}}" > "$T/index-unsigned"
UNSIGNED="sha256:$(shasum -a 256 "$T/index-unsigned" | cut -d' ' -f1)"
put_manifest "$T/index-unsigned" application/vnd.oci.image.index.v1+json "$UNSIGNED" >/dev/null

# 서명·attestation (실제 서명 값은 시험과 무관하다. 저장 형식만 cosign-attach.sh 로 만든다)
printf '{"critical":{"identity":{"docker-reference":"%s"},"image":{"docker-manifest-digest":"%s"},"type":"cosign container image signature"},"optional":null}' \
  "$SRC" "$DIGEST" > "$T/payload.json"
printf 'c2lnbmF0dXJl' > "$T/sig.b64"
statement="$(printf '{"_type":"https://in-toto.io/Statement/v0.1","subject":[{"name":"%s","digest":{"sha256":"%s"}}]}' "$SRC" "${DIGEST#sha256:}" | base64 | tr -d '\n')"
printf '{"payloadType":"application/vnd.in-toto+json","payload":"%s","signatures":[{"keyid":"","sig":"c2ln"}]}' "$statement" > "$T/envelope.json"
export REGISTRY_CA_FILE="$T/tls.crt"
bash "$LIB/cosign-attach.sh" "$SRC" "$DIGEST" "$T/payload.json" "$T/sig.b64" >/dev/null
bash "$LIB/cosign-attach.sh" --attestation https://cyclonedx.org/bom "$SRC" "$DIGEST" "$T/envelope.json" >/dev/null
unset REGISTRY_CA_FILE

# 3. 미러
export SRC_CA_FILE="$T/tls.crt" DST_CA_FILE="$T/tls.crt"
digest_of() { # host/repo 참조 → Docker-Content-Digest
  local host="${1%%/*}" repo="${1#*/}"
  curl "${C[@]}" --head -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json' \
    -D - -o /dev/null "https://$host/v2/$repo/manifests/$2" | tr -d '\r' | awk 'tolower($1)=="docker-content-digest:"{print $2}'
}
if out="$(bash "$LIB/oci-mirror.sh" "$SRC" "$DIGEST" "$DST" main-20261128000000-abcdef0 2>&1)" \
  && printf '%s\n' "$out" | grep -qx "TELOS_MIRROR $DST@$DIGEST"; then
  pass "미러 성공 (TELOS_MIRROR 줄)"
else
  fail "미러 실패: $out"
fi
for ref in "$DIGEST" main-20261128000000-abcdef0; do
  if [[ "$(digest_of "$DST" "$ref")" == "$DIGEST" ]]; then pass "대상 $ref → 원본 digest"; else fail "대상 $ref digest 불일치"; fi
done
for m in $(jq -r '.manifests[].digest' "$T/index"); do
  if [[ "$(digest_of "$DST" "$m")" == "$m" ]]; then pass "하위 매니페스트 $m"; else fail "하위 매니페스트 $m 없음"; fi
done
for kind in sig att; do
  ref="sha256-${DIGEST#sha256:}.$kind"
  if [[ -n "$(digest_of "$SRC" "$ref")" && "$(digest_of "$SRC" "$ref")" == "$(digest_of "$DST" "$ref")" ]]; then
    pass "$kind 태그가 같은 매니페스트 digest"
  else
    fail "$kind 태그 불일치"
  fi
done
if bash "$LIB/oci-mirror.sh" "$SRC" "$DIGEST" "$DST" main-20261128000000-abcdef0 >/dev/null 2>&1; then
  pass "두 번째 실행 성공 (멱등)"
else
  fail "두 번째 실행 실패"
fi

# 4. 거부와 대조군
if out="$(bash "$LIB/oci-mirror.sh" "$SRC" "$UNSIGNED" "$DST" unsigned 2>&1)"; then
  fail "서명 없는 digest 를 복사했다"
elif printf '%s\n' "$out" | grep -q "서명·SBOM 없는 이미지는 미러하지 않는다"; then
  pass "서명 없는 digest 거부"
else
  fail "서명 없는 digest 가 다른 이유로 실패: $out"
fi
if MIRROR_REQUIRE_SIGNATURE=false bash "$LIB/oci-mirror.sh" "$SRC" "$UNSIGNED" "$DST" unsigned >/dev/null 2>&1 \
  && [[ "$(digest_of "$DST" unsigned)" == "$UNSIGNED" ]]; then
  pass "대조군: MIRROR_REQUIRE_SIGNATURE=false 면 같은 digest 로 복사"
else
  fail "대조군 복사 실패"
fi
if bash "$LIB/oci-mirror.sh" "$SRC" "$DIGEST" "$SRC" same >/dev/null 2>&1; then
  fail "원본과 대상이 같은데 실행했다"
else
  pass "원본과 대상이 같으면 거부"
fi

# 5. subject 가 있는 매니페스트: subject 대상(이미지 인덱스)은 블롭이 아니다. 복사가 성공해야 한다
printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"mediaType":"application/vnd.oci.image.config.v1+json","size":%s,"digest":"%s"},"layers":[],"subject":{"mediaType":"application/vnd.oci.image.index.v1+json","size":%s,"digest":"%s"}}' \
  "$(size "$T/config-amd64")" "$(put_blob "$T/config-amd64")" "$(size "$T/index")" "$DIGEST" > "$T/referrer"
REFERRER="sha256:$(shasum -a 256 "$T/referrer" | cut -d' ' -f1)"
put_manifest "$T/referrer" application/vnd.oci.image.manifest.v1+json "$REFERRER" >/dev/null
if MIRROR_REQUIRE_SIGNATURE=false bash "$LIB/oci-mirror.sh" "$SRC" "$REFERRER" "$DST" referrer >/dev/null 2>&1 \
  && [[ "$(digest_of "$DST" referrer)" == "$REFERRER" ]]; then
  pass "subject 가 있는 매니페스트 복사 (subject 를 블롭으로 받지 않는다)"
else
  fail "subject 가 있는 매니페스트 복사 실패"
fi

# 6. Basic 인증 원본: 맞는 자격 증명이면 복사, 대상 자격 증명이 틀리면 실패하고 작업 디렉토리를 남기지 않는다
mkdir -p "$T/auth"
htpasswd -Bbn mirror-src 'src-pass' > "$T/auth/htpasswd" 2>/dev/null
docker run -d --name "$NAME_PREFIX-auth" -p 127.0.0.1::5000 -v "$T:/certs:ro" \
  -e REGISTRY_HTTP_TLS_CERTIFICATE=/certs/tls.crt -e REGISTRY_HTTP_TLS_KEY=/certs/tls.key \
  -e REGISTRY_AUTH=htpasswd -e REGISTRY_AUTH_HTPASSWD_REALM=telos-test -e REGISTRY_AUTH_HTPASSWD_PATH=/certs/auth/htpasswd \
  "$REGISTRY_IMAGE" >/dev/null
AUTH_HOST="127.0.0.1:$(docker port "$NAME_PREFIX-auth" 5000/tcp | head -1 | sed 's/.*://')"
for _ in $(seq 1 30); do curl -s --cacert "$T/tls.crt" -o /dev/null "https://$AUTH_HOST/v2/" && break; sleep 1; done
AUTH_SRC="$AUTH_HOST/platform/cert-manager-webhook-dnsplus"
good="$(printf 'mirror-src:src-pass' | base64)"
# 인증 registry 에 원본 이미지를 미러로 채운다 (인증 없는 원본 → 인증 원본)
printf '{"auths":{"%s":{"auth":"%s"},"%s":{"auth":"%s"}}}' "$SRC_HOST" "$dummy" "$AUTH_HOST" "$good" > "$T/config-fill.json"
if REGISTRY_AUTH_FILE="$T/config-fill.json" bash "$LIB/oci-mirror.sh" "$SRC" "$DIGEST" "$AUTH_SRC" main-20261128000000-abcdef0 >/dev/null 2>&1; then
  pass "Basic 인증 대상으로 복사"
else
  fail "Basic 인증 대상으로 복사 실패"
fi
printf '{"auths":{"%s":{"auth":"%s"},"%s":{"auth":"%s"}}}' "$AUTH_HOST" "$good" "$DST_HOST" "$dummy" > "$T/config-auth.json"
if REGISTRY_AUTH_FILE="$T/config-auth.json" SRC_CA_FILE="$T/tls.crt" bash "$LIB/oci-mirror.sh" "$AUTH_SRC" "$DIGEST" "$DST" from-auth >/dev/null 2>&1 \
  && [[ "$(digest_of "$DST" from-auth)" == "$DIGEST" ]]; then
  pass "Basic 인증 원본에서 복사"
else
  fail "Basic 인증 원본에서 복사 실패"
fi
bad="$(printf 'mirror-src:wrong' | base64)"
printf '{"auths":{"%s":{"auth":"%s"},"%s":{"auth":"%s"}}}' "$SRC_HOST" "$dummy" "$AUTH_HOST" "$bad" > "$T/config-bad.json"
mkdir -p "$T/tmp"
if TMPDIR="$T/tmp" REGISTRY_AUTH_FILE="$T/config-bad.json" bash "$LIB/oci-mirror.sh" "$SRC" "$DIGEST" "$AUTH_SRC" bad >/dev/null 2>&1; then
  fail "틀린 대상 자격 증명으로 성공했다"
elif [[ -z "$(ls -A "$T/tmp")" ]]; then
  pass "틀린 대상 자격 증명은 실패하고 작업 디렉토리를 남기지 않는다"
else
  fail "작업 디렉토리가 남았다: $(ls -A "$T/tmp")"
fi

printf 'PASS %d, FAIL %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
