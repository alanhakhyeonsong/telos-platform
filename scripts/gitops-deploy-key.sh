#!/usr/bin/env bash
# Argo CD 가 비공개 telos-gitops 를 읽기 위한 읽기 전용 deploy key.
# 개인키는 프로필 상태 디렉토리(0600)에만 두고, 공개키만 GitHub 에 읽기 전용으로 등록한다. 멱등.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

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
