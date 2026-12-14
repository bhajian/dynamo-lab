#!/usr/bin/env bash
# Run ON A GPU NODE to join it to the cluster as a k3s agent.
# Usage: SERVER_URL=https://<server-ip>:6443 TOKEN=<node-token> ./k3s/join-agent.sh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"

: "${SERVER_URL:?Set SERVER_URL=https://<server-ip>:6443}"
: "${TOKEN:?Set TOKEN (from k3s/print-join-cmd.sh on the server)}"
AGENT_ARGS="${AGENT_ARGS:-}"

if command -v nvidia-smi >/dev/null && nvidia-smi -L >/dev/null 2>&1; then
  ok "NVIDIA driver present: $(nvidia-smi -L | wc -l) GPU(s)"
else
  warn "nvidia-smi failed. Either install the driver or set GPU_DRIVER_ENABLED=true on the server."
fi

log "Joining $SERVER_URL as k3s agent ($K3S_VERSION)"
# shellcheck disable=SC2086
curl -sfL https://get.k3s.io | \
  $SUDO env INSTALL_K3S_VERSION="$K3S_VERSION" K3S_URL="$SERVER_URL" K3S_TOKEN="$TOKEN" \
  sh -s - agent $AGENT_ARGS
ok "Agent installed. Check from the server: kubectl get nodes"
