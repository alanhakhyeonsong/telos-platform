#!/usr/bin/env bash
# 가이드 사이트 원고 검사 (guide-site Phase 1). 빌드 전에 돈다 (npm run check, CI 같음).
#
# 1. em-dash 금지 (작성 규칙)
# 2. 금지 표현 ("박았다"류)
# 3. 공개 금지 항목: 사내 서술, 사설 IP 주소(네 마디, 버전 번호 10.18.0 은 통과), 로컬 Mac 경로, 상태 디렉토리 경로
# 4. Mermaid 노드·엣지 라벨 따옴표 (대괄호 라벨이 따옴표 없이 시작하면 실패)
#
# 대상은 사이트 원고(docs/)와 사이트 설정이다. 실패하면 줄 번호와 함께 모두 보여 주고 1 로 끝난다.
set -euo pipefail

cd "$(dirname "$0")/.."

targets=(docs docusaurus.config.ts sidebars.ts)
fail=0

check() {
  local title="$1" pattern="$2" hits
  hits="$(grep -rnIE "$pattern" "${targets[@]}" || true)"
  if [[ -n "$hits" ]]; then
    printf '[check-docs] %s\n%s\n' "$title" "$hits"
    fail=1
  fi
}

check "em-dash 를 쓰지 않는다" '—'
check "금지 표현" '박았|박아'
check "사내 환경 서술을 싣지 않는다" '사내|nks_|innogrid'
check "사설 IP 주소를 싣지 않는다" '(^|[^0-9.])(10\.[0-9]{1,3}\.[0-9]{1,3}|192\.168\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01])\.[0-9]{1,3})\.[0-9]{1,3}([^0-9.]|$)'
# shellcheck disable=SC2016 # 정규식 안의 $HOME 은 글자 그대로 찾는다
check "로컬 경로·상태 디렉토리를 싣지 않는다" '/Users/|\$HOME/\.telos|~/\.telos|\.kube/config'

# Mermaid 블록 안에서 따옴표 없는 대괄호 라벨: Node[label] 형태 (["..."] 와 [("...")] 는 통과)
mermaid_hits="$(find docs \( -name '*.md' -o -name '*.mdx' \) -exec awk '
  /^```mermaid/ { inblock = 1; next }
  /^```/ { inblock = 0; next }
  inblock && /[A-Za-z0-9_]\[[^"(\[]/ { print FILENAME ":" FNR ": " $0 }
' {} + || true)"
if [[ -n "$mermaid_hits" ]]; then
  printf '[check-docs] Mermaid 라벨은 큰따옴표로 감싼다\n%s\n' "$mermaid_hits"
  fail=1
fi

if [[ "$fail" -ne 0 ]]; then
  exit 1
fi
echo "[check-docs] 통과"
