#!/usr/bin/env bash
# Print the one-liner to run on each GPU node so it joins this cluster as a k3s agent.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"

SERVER_IP="${SERVER_IP:-$(hostname -I | awk '{print $1}')}"
TOKEN="$($SUDO cat /var/lib/rancher/k3s/server/node-token)"

cat <<MSG
# Run on each GPU node (needs outbound access to get.k3s.io and to this server on 6443/tcp):
curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION='$K3S_VERSION' \\
  K3S_URL='https://$SERVER_IP:6443' K3S_TOKEN='$TOKEN' sh -s - agent

# Or, with this repo checked out on the GPU node:
#   SERVER_URL=https://$SERVER_IP:6443 TOKEN='$TOKEN' ./k3s/join-agent.sh
MSG
