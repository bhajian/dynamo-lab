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

# ensure_model_cache: create the node-local, persistent model cache (PV + PVC "$MODEL_CACHE_PVC") once.
# Pods mount the PVC as their Hugging Face cache; see dynamo/manifests/model-cache.yaml.
ensure_model_cache() {
  if kubectl get pvc "$MODEL_CACHE_PVC" -n "$DYNAMO_NAMESPACE" >/dev/null 2>&1; then
    MODEL_CACHE_NODE="$(kubectl get pv "$(kubectl get pvc "$MODEL_CACHE_PVC" -n "$DYNAMO_NAMESPACE" -o jsonpath='{.spec.volumeName}')" \
      -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}' 2>/dev/null || true)"
    export MODEL_CACHE_NODE
    return 0
  fi
  if [[ -z "$MODEL_CACHE_NODE" ]]; then
    MODEL_CACHE_NODE="$(kubectl get nodes -l "$GPU_NODE_LABEL=true" -o jsonpath='{.items[0].metadata.name}')"
    [[ -n "$MODEL_CACHE_NODE" ]] || die "No GPU node (label $GPU_NODE_LABEL=true) yet. Join one, or set MODEL_CACHE_NODE."
  fi
  export MODEL_CACHE_NODE MODEL_CACHE_PV="model-cache-$MODEL_CACHE_NODE"
  log "Creating the persistent model cache: $MODEL_CACHE_DIR on node $MODEL_CACHE_NODE (pvc/$MODEL_CACHE_PVC)"
  kubectl create namespace "$DYNAMO_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  render_checked "$ROOT/dynamo/manifests/model-cache.yaml" | kubectl apply -n "$DYNAMO_NAMESPACE" -f -
  log "Waiting for job/model-cache-init (the first run also pulls $RUNTIME_IMAGE onto the node)"
  kubectl wait --for=condition=complete job/model-cache-init -n "$DYNAMO_NAMESPACE" --timeout=45m \
    || die "model-cache-init did not finish: kubectl logs -n $DYNAMO_NAMESPACE job/model-cache-init"
  kubectl logs -n "$DYNAMO_NAMESPACE" job/model-cache-init 2>/dev/null | tail -2 || true
  ok "Model cache ready: $MODEL_CACHE_DIR on $MODEL_CACHE_NODE"
}

# ensure_model_prefetched MODEL: download MODEL into the model cache with a one-off Job (several replicas starting
# together would otherwise all download it and fail on each other's file locks). Fast when already cached.
ensure_model_prefetched() {
  local model="$1"
  export PREFETCH_MODEL="$model" PREFETCH_JOB="model-prefetch-$(printf '%s' "$model" | sha1sum | cut -c1-10)"
  log "Making sure $model is in the model cache (job/$PREFETCH_JOB)"
  render_checked "$ROOT/dynamo/manifests/model-prefetch.yaml" | kubectl apply -n "$DYNAMO_NAMESPACE" -f - >/dev/null
  kubectl wait --for=condition=complete "job/$PREFETCH_JOB" -n "$DYNAMO_NAMESPACE" --timeout=60m >/dev/null \
    || die "Model download failed: kubectl logs -n $DYNAMO_NAMESPACE job/$PREFETCH_JOB"
}
