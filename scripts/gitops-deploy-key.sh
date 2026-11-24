#!/usr/bin/env bash
# Argo CD 가 비공개 telos-gitops 를 읽기 위한 읽기 전용 deploy key.
# 개인키는 프로필 상태 디렉토리(0600)에만 두고, 공개키만 GitHub 에 읽기 전용으로 등록한다. 멱등.
# 프로필마다 키를 따로 둔다 (한 프로필의 키만 회수할 수 있게). 클러스터를 다루지 않으므로 lib.sh(local 전용)를 쓰지 않는다.
# 사용: make gitops-deploy-key PROFILE=<프로필>   (Makefile 이 profiles/<프로필>/env.sh 를 source 한다)
set -euo pipefail

log() { printf '[telos] %s\n' "$*" >&2; }
die() { printf '[telos] ERROR: %s\n' "$*" >&2; exit 1; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || die "'$1' 명령이 없습니다. ${2:-}"; }

[[ -n "${TELOS_PROFILE:-}" ]] || die "source profiles/<프로필>/env.sh 를 먼저 실행하세요"
[[ "${TELOS_STATE_DIR:-}" == "$HOME/.telos/$TELOS_PROFILE" ]] || die "TELOS_STATE_DIR 가 프로필 경로가 아닙니다: ${TELOS_STATE_DIR:-<비어 있음>}"

readonly REPO="alanhakhyeonsong/telos-gitops"
readonly KEY="$TELOS_STATE_DIR/gitops-deploy-key"
readonly TITLE="telos-${TELOS_PROFILE}-argocd (read-only)"

require_cmd gh "brew install gh"
require_cmd ssh-keygen ""

if [[ ! -f "$KEY" ]]; then
  log "deploy key 생성: $KEY"
  (umask 077; ssh-keygen -q -t ed25519 -N '' -C "$TITLE" -f "$KEY")
fi

pub="$(awk '{print $2}' "$KEY.pub")"
if gh repo deploy-key list -R "$REPO" | grep -qF "$pub"; then
  log "GitHub 에 이미 등록됨: $REPO"
else
  log "GitHub 에 읽기 전용으로 등록: $REPO"
  gh repo deploy-key add "$KEY.pub" -R "$REPO" -t "$TITLE"   # --allow-write 를 쓰지 않는다
fi
