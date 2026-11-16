#!/usr/bin/env bash
# 표준 앱 차트를 OCI 로 게시한다 (design.md §3.5.1, ADR 0014).
#   사용: scripts/chart-publish.sh [차트 이름, 기본 telos-app]
# 게시한 버전은 바꾸지 않는다(telos-charts 프로젝트 태그 불변). 같은 버전이 이미 있으면 내용이 같을 때만 통과한다.
# telos-gitops 작업 사본이 깨끗하고 원격 main 과 같을 때만 게시한다 (게시한 차트가 커밋 하나에 대응하게).
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_cmd helm "mise install"

readonly CHART="${1:-telos-app}"
readonly GITOPS_DIR="${TELOS_GITOPS_DIR:-$ROOT_DIR/../telos-gitops}"
readonly CHART_DIR="$GITOPS_DIR/charts/$CHART"
readonly REGISTRY="harbor.${TELOS_DOMAIN}"
readonly PROJECT="telos-charts"
readonly CA_FILE="$TELOS_STATE_DIR/pki/ca.crt"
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
helm package "$CHART_DIR" -d "$workdir" >/dev/null
pkg="$(ls "$workdir"/"$CHART"-*.tgz)"
version="$(basename "$pkg" .tgz)"; version="${version#"$CHART"-}"

# 비밀번호는 표준 입력으로 넘긴다 (프로세스 인자에 남기지 않는다)
yq -p json -r '.secret' < "$ROBOT_FILE" | \
  helm registry login "$REGISTRY" --username "$(yq -p json -r '.username' < "$ROBOT_FILE")" --password-stdin --ca-file "$CA_FILE" >/dev/null

if helm show chart "oci://$REGISTRY/$PROJECT/$CHART" --version "$version" --ca-file "$CA_FILE" > "$workdir/remote.yaml" 2>/dev/null; then
  mkdir -p "$workdir/remote"   # helm pull -d 는 디렉토리를 만들지 않는다
  helm pull "oci://$REGISTRY/$PROJECT/$CHART" --version "$version" --ca-file "$CA_FILE" -d "$workdir/remote" >/dev/null 2>&1 || true
  # 패키지(gzip)는 만들 때마다 바이트가 달라지므로 풀어낸 파일 내용의 해시로 비교한다
  local_sum="$(tar -xOzf "$pkg" | shasum | cut -d' ' -f1)"
  remote_sum="$(tar -xOzf "$workdir/remote/$CHART-$version.tgz" 2>/dev/null | shasum | cut -d' ' -f1)"
  if [[ "$local_sum" == "$remote_sum" ]]; then
    log "$CHART $version 은 이미 같은 내용으로 게시되어 있습니다"
    exit 0
  fi
  die "$CHART $version 이 이미 다른 내용으로 게시되어 있습니다. Chart.yaml 버전을 올리세요 (semver, ADR 0014)"
fi

helm push "$pkg" "oci://$REGISTRY/$PROJECT" --ca-file "$CA_FILE" 2>&1 | sed 's/^/[helm] /' >&2
log "게시: oci://$REGISTRY/$PROJECT/$CHART:$version (telos-gitops $(git -C "$GITOPS_DIR" rev-parse --short HEAD))"
