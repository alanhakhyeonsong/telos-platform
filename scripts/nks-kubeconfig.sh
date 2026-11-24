#!/usr/bin/env bash
# NKS 클러스터 kubeconfig 를 받아 프로필 kubeconfig 에 넣는다 (design.md §3.9.3, ADR 0024).
# 사용: source profiles/nhncloud/env.sh && scripts/nks-kubeconfig.sh <CLUSTER_ID>    예: mgmt-kr1
#
# - 인벤토리(profiles/nhncloud/inventory.yaml)에 있는 id 만 받는다. NKS 이름은 인벤토리의 nks 필드로 찾는다.
# - NKS API `GET /v1/clusters/<uuid>/config` 의 kubeconfig 를 받아 cluster·context·user 이름을
#   telos-<프로필>-<CLUSTER_ID> 로 바꾸고, $KUBECONFIG(프로필 경로)에 합친다. current-context 는 비운다.
# - API LB 사설 주소와 TLS 서버 이름을 $HOME/.telos/nhncloud/api-private/<id>.json (0600)에 둔다.
#   Argo CD 는 대상 클러스터를 VPC 사설 주소로 등록한다 (ADR 0024). 저장소에는 적지 않는다.
# - ~/.kube/config 는 읽지도 쓰지도 않는다. 자격 증명과 kubeconfig 내용은 화면·로그·프로세스 인자에 남기지 않는다.
set -euo pipefail

die() { echo "[nks-kubeconfig] $*" >&2; exit 1; }
log() { echo "[nks-kubeconfig] $*"; }

id="${1:-}"
[[ -n "$id" ]] || die "사용: $0 <CLUSTER_ID>"
[[ "${TELOS_PROFILE:-}" == "nhncloud" ]] || die "source profiles/nhncloud/env.sh 를 먼저 실행하세요"
[[ "${KUBECONFIG:-}" == "$HOME/.telos/nhncloud/kubeconfig" ]] || die "KUBECONFIG 가 프로필 경로가 아닙니다: ${KUBECONFIG:-<비어 있음>}"
command -v yq >/dev/null 2>&1 || die "yq 가 필요합니다"
command -v kubectl >/dev/null 2>&1 || die "kubectl 이 필요합니다"
command -v openssl >/dev/null 2>&1 || die "openssl 이 필요합니다"

root_dir="$(cd "$(dirname "$0")/.." && pwd)"
inventory="$root_dir/profiles/nhncloud/inventory.yaml"
nks_name="$(ID="$id" yq -r '.clusters[] | select(.id == strenv(ID)) | .nks // ""' "$inventory")"
[[ -n "$nks_name" ]] || die "인벤토리에 없는 id 입니다: $id"
ctx="telos-nhncloud-$id"

state_dir="$HOME/.telos/nhncloud"
umask 077
tmp_dir="$(mktemp -d "$state_dir/.kubeconfig.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT
raw="$tmp_dir/raw.yaml"
private_dir="$state_dir/api-private"
mkdir -p "$private_dir"
chmod 700 "$private_dir"

# NKS·네트워크 API 호출. 자격 증명 파일은 파이썬이 직접 읽는다 (인자·환경 출력에 남기지 않는다)
NKS_NAME="$nks_name" OUT="$raw" PRIVATE_OUT="$private_dir/$id.json" python3 -I - <<'PY'
import json, os, pathlib, re, ssl, subprocess, sys, urllib.error, urllib.parse, urllib.request
h = pathlib.Path.home() / ".telos/nhncloud"
def load(name):
    p = h / name
    if p.stat().st_mode & 0o077:
        sys.exit(f"[nks-kubeconfig] {p} 권한이 600 이 아닙니다")
    return dict(l.split("=", 1) for l in p.read_text().splitlines() if "=" in l and not l.startswith("#"))
env = load("uak.env"); env.update(load("instance.env"))
body = {"auth": {"identity": {"methods": ["password"], "password": {"user": {"id": env["NHN_UAK_ID"], "password": env["NHN_UAK_SECRET"]}}},
                 "scope": {"project": {"id": env["NHN_INSTANCE_APPKEY"]}}}}
def is_private(ip):
    return ip.startswith(("10.", "192.168.")) or re.match(r"172\.(1[6-9]|2[0-9]|3[01])\.", ip) is not None
try:
    req = urllib.request.Request("https://oauth.api.nhncloudservice.com/iaas-tokens/v3/auth/tokens",
                                 data=json.dumps(body).encode(), method="POST", headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=20) as r:
        tok = r.headers.get("X-Subject-Token")
        catalog = json.load(r)["token"]["catalog"]
    def get(url):
        with urllib.request.urlopen(urllib.request.Request(url, headers={"X-Auth-Token": tok}), timeout=30) as r:
            return json.load(r)
    nks = "https://kr1-api-kubernetes-infrastructure.nhncloudservice.com/v1"
    matches = [c for c in get(nks + "/clusters")["clusters"] if c["name"] == os.environ["NKS_NAME"]]
    if len(matches) != 1:
        sys.exit(f"[nks-kubeconfig] NKS 클러스터 {os.environ['NKS_NAME']} 를 하나로 찾지 못했습니다 ({len(matches)}개)")
    cfg = get(f"{nks}/clusters/{matches[0]['uuid']}/config")["config"]

    # API LB 사설 주소: API 서버 인증서 SAN 의 사설 IP 중 NHN LB 포트(device_owner neutron:LOADBALANCERV2)인 것 (2026-11-25 실측)
    server = next(l.split("server:", 1)[1].strip() for l in cfg.splitlines() if l.strip().startswith("server:"))
    host = urllib.parse.urlparse(server).hostname
    pem = ssl.get_server_certificate((host, 6443), timeout=20)
    san = subprocess.run(["openssl", "x509", "-noout", "-ext", "subjectAltName"],
                         input=pem, capture_output=True, text=True, check=True).stdout
    net = [e["url"] for c in catalog if c["type"] == "network" for e in c["endpoints"]
           if e.get("region", "").upper() == "KR1"][0].rstrip("/")
    vips = []
    for ip in [ip for ip in re.findall(r"IP Address:([0-9.]+)", san) if is_private(ip)]:
        ports = get(f"{net}/v2.0/ports?fixed_ips=ip_address%3D{ip}")["ports"]
        if any(p.get("device_owner") == "neutron:LOADBALANCERV2" for p in ports):
            vips.append(ip)
    if len(vips) != 1:
        sys.exit(f"[nks-kubeconfig] API LB 사설 주소를 하나로 찾지 못했습니다 ({len(vips)}개)")
except urllib.error.HTTPError as e:
    sys.exit(f"[nks-kubeconfig] NKS·네트워크 API 오류 HTTP {e.code}")
out = pathlib.Path(os.environ["OUT"])
out.write_text(cfg)
out.chmod(0o600)
priv = pathlib.Path(os.environ["PRIVATE_OUT"])
priv.write_text(json.dumps({"server": f"https://{vips[0]}:6443", "serverName": host}) + "\n")
priv.chmod(0o600)
PY

# 이름 바꾸기: 제공자가 붙인 이름을 쓰지 않는다 (design.md §3.9.3)
[[ "$(yq -r '.clusters | length' "$raw")" == "1" && "$(yq -r '.contexts | length' "$raw")" == "1" && "$(yq -r '.users | length' "$raw")" == "1" ]] \
  || die "받은 kubeconfig 의 cluster·context·user 가 하나씩이 아닙니다"
CTX="$ctx" yq -i '
  .clusters[0].name = strenv(CTX) |
  .users[0].name = strenv(CTX) |
  .contexts[0].name = strenv(CTX) |
  .contexts[0].context.cluster = strenv(CTX) |
  .contexts[0].context.user = strenv(CTX) |
  .["current-context"] = ""' "$raw"

# 프로필 kubeconfig 에 합친다. 같은 이름이 있으면 새 값이 이긴다 (앞에 둔 파일이 우선)
merged="$tmp_dir/merged.yaml"
if [[ -f "$KUBECONFIG" ]]; then
  KUBECONFIG="$raw:$KUBECONFIG" kubectl config view --flatten > "$merged"
else
  KUBECONFIG="$raw" kubectl config view --flatten > "$merged"
fi
yq -i '.["current-context"] = ""' "$merged"
chmod 600 "$merged"
mv "$merged" "$KUBECONFIG"
chmod 600 "$KUBECONFIG"

log "컨텍스트 $ctx 를 $KUBECONFIG 에 넣었습니다 (current-context 비움)"
log "API 사설 주소와 서버 이름을 $private_dir/$id.json 에 기록했습니다 (Argo CD 등록용)"
