#!/usr/bin/env bash
# 표준 앱 차트를 OCI 로 게시한다 (design.md §3.5.1, ADR 0014).
#   사용: scripts/chart-publish.sh [차트 이름, 기본 telos-app] [--all]
# 게시한 버전은 바꾸지 않는다(telos-charts 프로젝트 태그 불변). 같은 버전이 이미 있으면 내용이 같을 때만 통과한다.
# --all: telos-gitops 이력에 있었던 모든 버전을 게시한다. 버전마다 그 버전의 마지막 커밋(버전을 올린 커밋의 부모, 현재 버전은 HEAD)
#   내용을 쓴다. 테넌트 values 는 이전 버전을 계속 쓸 수 있어 레지스트리를 새로 만든 뒤(재구축)에는 모두 있어야 한다.
#   이전 버전이 이미 다른 내용으로 있으면 경고만 하고 넘어간다(이미 게시된 것이 원본이다). 현재 버전은 기존처럼 멈춘다.
# telos-gitops 작업 사본이 깨끗하고 원격 main 과 같을 때만 게시한다 (게시한 차트가 커밋 하나에 대응하게).
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd helm "mise install"

readonly CHART="${1:-telos-app}"
readonly ALL="${2:-}"
[[ -z "$ALL" || "$ALL" == "--all" ]] || die "알 수 없는 인자: $ALL (--all 만 받는다)"
readonly GITOPS_DIR="${TELOS_GITOPS_DIR:-$ROOT_DIR/../telos-gitops}"
readonly CHART_DIR="$GITOPS_DIR/charts/$CHART"
readonly REGISTRY="harbor.${TELOS_DOMAIN}"
readonly PROJECT="telos-charts"
CA_FILE="$(trust_ca_file)"; readonly CA_FILE
readonly ROBOT_FILE="$TELOS_STATE_DIR/secrets/harbor-robot-${PROJECT}-publish.json"

[[ -d "$CHART_DIR" ]] || die "차트가 없습니다: $CHART_DIR"
[[ -f "$ROBOT_FILE" ]] || die "게시 robot 비밀값이 없습니다: $ROBOT_FILE (make configure)"

git -C "$GITOPS_DIR" fetch -q origin main
if [[ -n "$(git -C "$GITOPS_DIR" status --porcelain)" ]] || \
   [[ "$(git -C "$GITOPS_DIR" rev-parse HEAD)" != "$(git -C "$GITOPS_DIR" rev-parse origin/main)" ]]; then
  die "telos-gitops 를 커밋·push 한 뒤 게시하세요 (게시한 차트는 커밋 하나에 대응해야 한다)"
fi

workdir="$(mktemp -d "$TELOS_STATE_DIR/chart.XXXXXX")"
cleanup() { helm registry logout "$REGISTRY" >/dev/null 2>&1 || true; rm -rf "$workdir"; }
trap cleanup EXIT

helm lint "$CHART_DIR" -f "$CHART_DIR/ci/service-values.yaml" >/dev/null 2>&1 || die "helm lint 실패: $CHART_DIR"

# 비밀번호는 표준 입력으로 넘긴다 (프로세스 인자에 남기지 않는다)
yq -p json -r '.secret' < "$ROBOT_FILE" | \
  helm registry login "$REGISTRY" --username "$(yq -p json -r '.username' < "$ROBOT_FILE")" --password-stdin --ca-file "$CA_FILE" >/dev/null

# 커밋 하나의 차트를 게시한다. 인자: 커밋, 이전 버전 여부(true 면 다른 내용이 있어도 경고만)
publish() {
  local commit="$1" previous="$2" dir pkg version local_sum remote_sum
  dir="$workdir/$commit"; mkdir -p "$dir/src" "$dir/remote"
  git -C "$GITOPS_DIR" archive "$commit" "charts/$CHART" | tar -x -C "$dir/src"
  helm package "$dir/src/charts/$CHART" -d "$dir" >/dev/null
  pkg="$(ls "$dir"/"$CHART"-*.tgz)"
  version="$(basename "$pkg" .tgz)"; version="${version#"$CHART"-}"
  if helm show chart "oci://$REGISTRY/$PROJECT/$CHART" --version "$version" --ca-file "$CA_FILE" > "$dir/remote.yaml" 2>/dev/null; then
    # helm pull -d 는 디렉토리를 만들지 않는다 (위에서 만들었다)
    helm pull "oci://$REGISTRY/$PROJECT/$CHART" --version "$version" --ca-file "$CA_FILE" -d "$dir/remote" >/dev/null 2>&1 || true
    # 패키지(gzip)는 만들 때마다 바이트가 달라지므로 풀어낸 파일 내용의 해시로 비교한다
    local_sum="$(tar -xOzf "$pkg" | shasum | cut -d' ' -f1)"
    remote_sum="$(tar -xOzf "$dir/remote/$CHART-$version.tgz" 2>/dev/null | shasum | cut -d' ' -f1)"
    if [[ "$local_sum" == "$remote_sum" ]]; then
      log "$CHART $version 은 이미 같은 내용으로 게시되어 있습니다"
    elif [[ "$previous" == "true" ]]; then
      warn "$CHART $version 은 이미 다른 내용으로 게시되어 있습니다 (이전 버전, 게시된 것을 그대로 둔다. telos-gitops $commit)"
    else
      die "$CHART $version 이 이미 다른 내용으로 게시되어 있습니다. Chart.yaml 버전을 올리세요 (semver, ADR 0014)"
    fi
    return 0
  fi
  helm push "$pkg" "oci://$REGISTRY/$PROJECT" --ca-file "$CA_FILE" 2>&1 | sed 's/^/[helm] /' >&2
  log "게시: oci://$REGISTRY/$PROJECT/$CHART:$version (telos-gitops $commit)"
}

# 버전을 바꾼 커밋의 부모가 이전 버전의 마지막 커밋이다 (Chart.yaml 을 고친 커밋만 보면 된다)
if [[ "$ALL" == "--all" ]]; then
  chart_yaml="charts/$CHART/Chart.yaml"
  # 첫 커밋의 부모처럼 없는 리비전이면 빈 값 (set -e·pipefail 아래에서 스크립트를 끝내지 않게)
  chart_version() { { git -C "$GITOPS_DIR" show "$1:$chart_yaml" 2>/dev/null || true; } | yq -r '.version // ""'; }
  seen=" $(chart_version HEAD) "
  for c in $(git -C "$GITOPS_DIR" log --format=%h -- "$chart_yaml"); do
    old="$(chart_version "$c~1")"
    if [[ -n "$old" && "$old" != "$(chart_version "$c")" && "$seen" != *" $old "* ]]; then
      seen="$seen$old "
      publish "$(git -C "$GITOPS_DIR" rev-parse --short "$c~1")" true
    fi
  done
fi
publish "$(git -C "$GITOPS_DIR" rev-parse --short HEAD)" false
