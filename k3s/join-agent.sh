#!/usr/bin/env bash
# Run ON A WORKER (GPU) NODE that has this repo checked out, to join it as a k3s agent.
# Usage:
#   SERVER_URL=https://<server-ip>:6443 TOKEN=<node-token> ./k3s/join-agent.sh
#   ... plus TS_AUTHKEY=tskey-auth-...  (and optional TS_CONTROL_URL) for tailscale mode
# Simpler: copy the commands printed by k3s/print-join-cmd.sh on the server.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
source "$ROOT/lib/network.sh"

: "${SERVER_URL:?Set SERVER_URL=https://<server-ip>:6443}"
: "${TOKEN:?Set TOKEN (from k3s/print-join-cmd.sh on the server)}"
AGENT_ARGS="${AGENT_ARGS:-}"

if command -v nvidia-smi >/dev/null && nvidia-smi -L >/dev/null 2>&1; then
  ok "NVIDIA driver present: $(nvidia-smi -L | wc -l) GPU(s)"
else
  warn "nvidia-smi failed. Either install the driver or set GPU_DRIVER_ENABLED=true on the server."
fi

args=(agent)
if [[ -n "$TS_AUTHKEY" ]]; then
  ensure_tailscale
  v="name=tailscale,joinKey=$TS_AUTHKEY"; [[ -n "$TS_CONTROL_URL" ]] && v+=",controlServerURL=$TS_CONTROL_URL"
  $SUDO install -d -m 700 /etc/rancher/k3s
  printf '%s\n' "$v" | $SUDO tee /etc/rancher/k3s/vpn-auth >/dev/null
  $SUDO chmod 600 /etc/rancher/k3s/vpn-auth
  args+=(--vpn-auth-file /etc/rancher/k3s/vpn-auth)
fi
# shellcheck disable=SC2206
args+=($AGENT_ARGS)

log "Joining $SERVER_URL as k3s agent ($K3S_VERSION)"
curl -sfL https://get.k3s.io | \
  $SUDO env INSTALL_K3S_VERSION="$K3S_VERSION" K3S_URL="$SERVER_URL" K3S_TOKEN="$TOKEN" \
  sh -s - "${args[@]}"
ok "Agent installed. Check from the server: kubectl get nodes"
