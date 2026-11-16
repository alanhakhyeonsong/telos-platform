#!/usr/bin/env bash
# 로컬 프로필 엣지 프록시를 (다시) 띄운다. 클러스터 노드 이름을 시작 시점에 찾으므로 클러스터 생성 뒤에 실행한다.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

readonly EDGE_IMAGE="nginx:1.29-alpine@sha256:5616878291a2eed594aee8db4dade5878cf7edcb475e59193904b198d9b830de"

docker rm -f "$TELOS_EDGE_CONTAINER" >/dev/null 2>&1 || true
log "엣지 프록시 시작: $TELOS_EDGE_CONTAINER ($TELOS_EDGE_IP, 호스트 443)"
docker run -d --name "$TELOS_EDGE_CONTAINER" --restart unless-stopped \
  --network "$TELOS_NETWORK" --ip "$TELOS_EDGE_IP" \
  -p 127.0.0.1:443:443 \
  -v "$ROOT_DIR/profiles/local/edge/nginx.conf:/etc/nginx/nginx.conf:ro" \
  "$EDGE_IMAGE" >/dev/null
sleep 1
docker exec "$TELOS_EDGE_CONTAINER" nginx -t >/dev/null 2>&1 || die "엣지 nginx 설정 오류: $(docker logs "$TELOS_EDGE_CONTAINER" 2>&1 | tail -3)"
