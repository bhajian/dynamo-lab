# Shared helpers. Source after setting ROOT.
set -euo pipefail
# shellcheck source=../config.env
source "$ROOT/config.env"

export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"

log()  { printf '\033[1;34m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "'$1' not found. $2"; }

SUDO=""
if [[ $EUID -ne 0 ]]; then SUDO="sudo"; fi

ensure_helm() {
  if command -v helm >/dev/null 2>&1; then return; fi
  log "Installing helm"
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | $SUDO bash
}

require_cluster() {
  need kubectl "Run k3s/install-server.sh first."
  kubectl get nodes >/dev/null 2>&1 || die "Cannot reach the cluster with KUBECONFIG=$KUBECONFIG"
}
