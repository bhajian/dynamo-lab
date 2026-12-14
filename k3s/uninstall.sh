#!/usr/bin/env bash
# Remove k3s from THIS machine (server or agent). Destroys all cluster state on it.
# In tailscale mode also logs this machine out of Tailscale (removes it from your tailnet).
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
source "$ROOT/lib/network.sh"

if [[ -x /usr/local/bin/k3s-uninstall.sh ]]; then
  log "Uninstalling k3s server"; $SUDO /usr/local/bin/k3s-uninstall.sh
elif [[ -x /usr/local/bin/k3s-agent-uninstall.sh ]]; then
  log "Uninstalling k3s agent"; $SUDO /usr/local/bin/k3s-agent-uninstall.sh
else
  warn "k3s is not installed here"
fi

if [[ -f /etc/rancher/k3s/vpn-auth || "$(saved_network_mode)" == tailscale ]] && command -v tailscale >/dev/null; then
  log "Logging out of Tailscale"; $SUDO tailscale logout || true
fi
$SUDO rm -f /etc/rancher/k3s/vpn-auth
rm -f "$HOME/.kube/config" "$ROOT/.secrets/network-mode"
ok "k3s removed (token and Tailscale key kept in .secrets/ for the next ./up.sh)"
