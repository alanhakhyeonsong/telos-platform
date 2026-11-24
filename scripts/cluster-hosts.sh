#!/usr/bin/env bash
# 로컬 프로필: 노드·클러스터 DNS 의 운영 도구 이름(TELOS_HOST_ALIASES → 엣지 IP)을 맞추고,
# Docker 재시작 뒤 서버를 잘못 찾는 k3d 에이전트를 복구한다. 멱등이며 up.sh 가 매번 부른다.
#
# 왜 필요한가 (lessons-log 2026-11-17):
# - k3d --host-alias 는 생성 시점에 노드 /etc/hosts 와 CoreDNS NodeHosts 를 한 번 고쳐 쓴다.
#   Docker 가 컨테이너를 재시작하면 /etc/hosts 는 다시 만들어지고 NodeHosts 는 k3s 가 노드 목록으로 덮어써 사라진다.
# - 두 클러스터가 한 Docker 네트워크를 쓰므로 재시작 뒤 컨테이너 IP 가 바뀔 수 있다. k3s 에이전트는 서버 IP 를
#   k3s-agent-load-balancer.json 에 기억해 두고, 그 IP 를 받은 다른 클러스터 서버에 붙어 CA 불일치로 NotReady 가 된다.
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_profile local   # k3d·Docker 전용. nhncloud 클러스터는 Terraform 이 만든다

readonly LB_CACHE=/var/lib/rancher/k3s/agent/etc/k3s-agent-load-balancer.json

# 1. 노드 /etc/hosts (containerd 가 Harbor 에서 이미지를 받을 때 쓴다)
for cluster in "${TELOS_CLUSTERS[@]}"; do
  while IFS= read -r node; do
    [[ -n "$node" ]] || continue
    for h in $TELOS_HOST_ALIASES; do
      docker exec "$node" sh -c "grep -qE '[[:space:]]$h\$' /etc/hosts || echo '$TELOS_EDGE_IP $h' >> /etc/hosts"
    done
  done < <(docker ps --format '{{.Names}}' --filter "label=k3d.cluster=$cluster" --filter "label=k3d.role=server"; \
           docker ps --format '{{.Names}}' --filter "label=k3d.cluster=$cluster" --filter "label=k3d.role=agent")
done
log "노드 /etc/hosts: $TELOS_HOST_ALIASES → $TELOS_EDGE_IP"

# 2. 에이전트 서버 주소 캐시: 기억한 IP 가 지금 자기 클러스터 서버 IP 가 아니면 지우고 재시작한다
for cluster in "${TELOS_CLUSTERS[@]}"; do
  server_ips=" $(docker ps -q --filter "label=k3d.cluster=$cluster" --filter "label=k3d.role=server" \
    | xargs -r docker inspect -f "{{(index .NetworkSettings.Networks \"$TELOS_NETWORK\").IPAddress}}" | tr '\n' ' ')"
  while IFS= read -r agent; do
    [[ -n "$agent" ]] || continue
    cached="$(docker exec "$agent" sh -c "cat $LB_CACHE 2>/dev/null" | sed -nE 's/.*"([0-9.]+):6443".*/\1/p' | tr '\n' ' ' || true)"
    stale=""
    for ip in $cached; do [[ "$server_ips" == *" $ip "* ]] || stale="$ip"; done
    if [[ -n "$stale" ]]; then
      log "에이전트 $agent 가 다른 서버 IP($stale)를 기억함. 캐시를 지우고 재시작"
      docker exec "$agent" rm -f "$LB_CACHE"
      docker restart "$agent" >/dev/null
    fi
  done < <(docker ps --format '{{.Names}}' --filter "label=k3d.cluster=$cluster" --filter "label=k3d.role=agent")
done

# 3. 클러스터 DNS: k3s CoreDNS 가 읽는 coredns-custom 의 별도 server 블록 (재시작해도 유지된다)
hosts_block=""
for h in $TELOS_HOST_ALIASES; do hosts_block+="      $TELOS_EDGE_IP $h"$'\n'; done
for cluster in "${TELOS_CLUSTERS[@]}"; do
  kctl "$(ctx_of "$cluster")" -n kube-system apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: coredns-custom
  namespace: kube-system
  labels: { telos.io/managed-by: cluster-hosts }
data:
  telos.server: |
    ${TELOS_DOMAIN}:53 {
      errors
      hosts {
${hosts_block}        fallthrough
      }
      forward . /etc/resolv.conf
    }
EOF
done
log "CoreDNS coredns-custom: ${TELOS_DOMAIN} 영역 → $TELOS_EDGE_IP"
