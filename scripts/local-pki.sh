#!/usr/bin/env bash
# 로컬 프로필 사설 CA (design.md §6.1.1). 없을 때만 만든다 (멱등).
# 개인키는 $TELOS_STATE_DIR/pki (0700, 파일 0600) 에만 둔다. 부트스트랩이 cert-manager 발급자로 클러스터에 넣는다.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_profile local   # k3d·Docker 전용. nhncloud 클러스터는 Terraform 이 만든다
require_cmd openssl ""

readonly PKI="$TELOS_STATE_DIR/pki"
readonly CA_DAYS=3650

(umask 077; mkdir -p "$PKI")
if [[ -f "$PKI/ca.key" && -f "$PKI/ca.crt" ]]; then
  log "로컬 CA 있음: $PKI/ca.crt ($(openssl x509 -in "$PKI/ca.crt" -noout -enddate))"
  exit 0
fi
log "로컬 CA 생성: $PKI"
(umask 077; openssl genrsa -out "$PKI/ca.key" 4096 2>/dev/null)
openssl req -x509 -new -key "$PKI/ca.key" -sha256 -days "$CA_DAYS" -out "$PKI/ca.crt" \
  -subj "/O=Telos/OU=${TELOS_PROFILE} profile/CN=Telos ${TELOS_PROFILE} CA" \
  -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
  -addext "keyUsage=critical,keyCertSign,cRLSign"
chmod 600 "$PKI/ca.key"; chmod 644 "$PKI/ca.crt"
log "브라우저에서 쓰려면 이 CA 를 Mac 키체인에 신뢰로 등록한다 (README 참고): $PKI/ca.crt"
