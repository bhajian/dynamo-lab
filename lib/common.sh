# Shared helpers. Source after setting ROOT.
set -euo pipefail
# Every config value is exported (set -a) so the manifest renderer (lib/render.py) can read it.
set -a
# shellcheck source=../config.env
source "$ROOT/config.env"
set +a

export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"

# Python for the helpers: the repo's .venv (./setup-venv.sh) when present, else the system python3.
PY="python3"
if [[ -x "$ROOT/.venv/bin/python" ]] && "$ROOT/.venv/bin/python" -c 'import yaml' 2>/dev/null; then
  PY="$ROOT/.venv/bin/python"
fi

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

# render TEMPLATE... : fill __PLACEHOLDERS__ and #@if blocks from the environment (see lib/render.py).
render() { "$PY" -I "$ROOT/lib/render.py" "$@"; }

# render_checked TEMPLATE... : render, then make sure the result parses as YAML before anything is applied.
render_checked() {
  local out
  out="$(render "$@")" || die "Template rendering failed: $*"
  if "$PY" -I -c 'import yaml' 2>/dev/null; then
    printf '%s\n' "$out" | "$PY" -I -c 'import sys, yaml; list(yaml.safe_load_all(sys.stdin))' \
      || die "Rendered YAML does not parse: $*"
  fi
  printf '%s\n' "$out"
}

ensure_hf_secret() {
  kubectl create namespace "$DYNAMO_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl create secret generic hf-token-secret -n "$DYNAMO_NAMESPACE" \
    --from-literal=HF_TOKEN="$HF_TOKEN" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}
