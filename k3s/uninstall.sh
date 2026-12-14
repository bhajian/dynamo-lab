#!/usr/bin/env bash
# Remove k3s from THIS machine (server or agent). Destroys all cluster state on it.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"

if [[ -x /usr/local/bin/k3s-uninstall.sh ]]; then
  log "Uninstalling k3s server"; $SUDO /usr/local/bin/k3s-uninstall.sh
elif [[ -x /usr/local/bin/k3s-agent-uninstall.sh ]]; then
  log "Uninstalling k3s agent"; $SUDO /usr/local/bin/k3s-agent-uninstall.sh
else
  warn "k3s is not installed here"
fi
rm -f "$HOME/.kube/config"
ok "k3s removed"
