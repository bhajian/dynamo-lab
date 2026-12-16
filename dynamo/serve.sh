#!/usr/bin/env bash
# Serve a model with Dynamo and expose its OpenAI-compatible API on a NodePort.
#
#   ./dynamo/serve.sh [profile]            deploy (default profile: SERVE_PROFILE in config.env)
#   ./dynamo/serve.sh up     [profile]     same as above
#   ./dynamo/serve.sh test   [profile]     list models and send a chat request through the NodePort
#   ./dynamo/serve.sh url    [profile]     print the URLs the model is reachable on
#   ./dynamo/serve.sh render [profile]     print the manifests without applying them
#   ./dynamo/serve.sh down   [profile]     delete the deployment and Service (the downloaded weights stay)
#   ./dynamo/serve.sh purge  [profile]     also delete this model's weights from the persistent model cache
#   ./dynamo/serve.sh list                 available profiles (dynamo/models/*.env)
#
# Profiles are small env files in dynamo/models/; the manifests are dynamo/manifests/serve.yaml.
# Weights live in a persistent node-local cache (MODEL_CACHE_DIR in config.env, dynamo/manifests/model-cache.yaml),
# so after the first download a restarted or redeployed worker loads straight from local disk.
# Override anything per run, e.g.  SERVE_REPLICAS=2 SERVE_NODE_PORT=31000 ./dynamo/serve.sh qwen3-30b-a3b
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"

MODELS_DIR="$ROOT/dynamo/models"
TEMPLATE="$ROOT/dynamo/manifests/serve.yaml"

usage() { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

load_profile() {
  PROFILE="${1:-$SERVE_PROFILE}"
  local f="$MODELS_DIR/$PROFILE.env"
  [[ -f "$f" && "$PROFILE" != _* ]] || die "Unknown profile '$PROFILE'. Run: ./dynamo/serve.sh list"
  set -a
  # shellcheck disable=SC1090
  source "$f"
  # shellcheck disable=SC1091
  source "$MODELS_DIR/_defaults.env"
  set +a
  [[ "$SERVE_NODE_PORT" =~ ^[0-9]+$ ]] && (( SERVE_NODE_PORT >= 30000 && SERVE_NODE_PORT <= 32767 )) \
    || die "SERVE_NODE_PORT=$SERVE_NODE_PORT must be in the NodePort range 30000-32767"
}

# Addresses this cluster's nodes answer on (any node forwards a NodePort to the frontend pod).
node_addresses() {
  kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .status.addresses[?(@.type=="ExternalIP")]}{.address}{" "}{end}{range .status.addresses[?(@.type=="InternalIP")]}{.address}{" "}{end}{"\n"}{end}'
}

print_urls() {
  echo
  echo "Model $SERVE_MODEL is served at:"
  echo "  inside any cluster node : http://localhost:$SERVE_NODE_PORT/v1"
  local name addrs a
  while read -r name addrs; do
    for a in $addrs; do echo "  via node $name : http://$a:$SERVE_NODE_PORT/v1"; done
  done < <(node_addresses)
  cat <<MSG

From outside the VM, open TCP $SERVE_NODE_PORT in its firewall / cloud security group (or use the VM's
Tailscale address in Tailscale mode). Example:
  curl http://<node-ip>:$SERVE_NODE_PORT/v1/chat/completions -H 'Content-Type: application/json' \\
    -d '{"model": "$SERVE_MODEL", "messages": [{"role": "user", "content": "Hello!"}], "max_tokens": 256}'
MSG
}

cmd_list() {
  local f
  for f in "$MODELS_DIR"/*.env; do
    [[ "$(basename "$f")" == _* ]] && continue
    printf '  %-26s %s\n' "$(basename "$f" .env)" \
      "$(bash -c 'set -a; RUNTIME_IMAGE=x; source "$1"; echo "$SERVE_DESC  [port $SERVE_NODE_PORT]"' _ "$f")"
  done
  echo "Default: SERVE_PROFILE=$SERVE_PROFILE"
}

cmd_render() { load_profile "${1:-}"; render_checked "$TEMPLATE"; }

cmd_up() {
  load_profile "${1:-}"; require_cluster
  ensure_hf_secret
  ensure_model_cache
  log "Serving $SERVE_MODEL as dgd/$SERVE_NAME (profile $PROFILE, $SERVE_REPLICAS x $SERVE_GPUS GPU, NodePort $SERVE_NODE_PORT)"
  render_checked "$TEMPLATE" | kubectl apply -n "$DYNAMO_NAMESPACE" -f -
  log "Waiting for dgd/$SERVE_NAME to be Ready. The first start downloads the model into $MODEL_CACHE_DIR on $MODEL_CACHE_NODE; follow it with:"
  echo "  kubectl logs -n $DYNAMO_NAMESPACE -f -l nvidia.com/dynamo-graph-deployment-name=$SERVE_NAME,nvidia.com/dynamo-component-type=worker -c main"
  if ! kubectl wait --for=condition=Ready "dgd/$SERVE_NAME" -n "$DYNAMO_NAMESPACE" --timeout="${SERVE_WAIT_TIMEOUT:-60m}"; then
    kubectl get pods -n "$DYNAMO_NAMESPACE" -l "nvidia.com/dynamo-graph-deployment-name=$SERVE_NAME" -o wide || true
    die "dgd/$SERVE_NAME is not Ready yet. Check: kubectl describe dgd/$SERVE_NAME -n $DYNAMO_NAMESPACE"
  fi
  kubectl get svc -n "$DYNAMO_NAMESPACE" -l "dynamo-lab/serve=$SERVE_NAME" 2>/dev/null || true
  kubectl get pods -n "$DYNAMO_NAMESPACE" -l "nvidia.com/dynamo-graph-deployment-name=$SERVE_NAME" -o wide
  ok "$SERVE_MODEL is up"
  print_urls
  echo; echo "Test it: ./dynamo/serve.sh test $PROFILE"
}

cmd_url() { load_profile "${1:-}"; require_cluster; print_urls; }

cmd_test() {
  load_profile "${1:-}"; require_cluster
  local base="http://localhost:$SERVE_NODE_PORT"
  local i
  # The DGD turns Ready a few seconds before the frontend has registered the worker; give it a moment.
  for i in $(seq 1 60); do curl -sf -m 5 "$base/health" >/dev/null && break; sleep 2; done
  curl -sf -m 10 "$base/health" >/dev/null || die "No healthy frontend on $base (is it deployed? ./dynamo/serve.sh up $PROFILE)"
  log "GET $base/v1/models"
  curl -sS -m 30 "$base/v1/models" | "$PY" -m json.tool
  # 1) direct answer (thinking off), 2) reasoning on, timed. enable_thinking is ignored by models without it.
  local think
  for think in false true; do
    log "POST $base/v1/chat/completions (enable_thinking=$think)"
    "$PY" -I - "$base" "$SERVE_MODEL" "$think" <<'PYEOF' || die "chat request failed"
import json, sys, time, urllib.request
base, model, think = sys.argv[1], sys.argv[2], sys.argv[3] == "true"
body = {"model": model, "max_tokens": 4096 if think else 200,
        "messages": [{"role": "user", "content": "What is NVIDIA Dynamo? Answer in two sentences."}],
        "chat_template_kwargs": {"enable_thinking": think}}
req = urllib.request.Request(base + "/v1/chat/completions", json.dumps(body).encode(), {"Content-Type": "application/json"})
t = time.time()
r = json.load(urllib.request.urlopen(req, timeout=300))
dt = time.time() - t
m = r["choices"][0]["message"]
if m.get("reasoning_content"):
    print("[reasoning]", " ".join(m["reasoning_content"].split())[:300], "...")
print("[answer]", (m.get("content") or "").strip() or "(empty: raise max_tokens)")
u = r.get("usage", {})
print(f"[usage] {u.get('prompt_tokens')} prompt + {u.get('completion_tokens')} completion tokens in {dt:.2f}s"
      f" = {u.get('completion_tokens', 0) / dt:.0f} tok/s (one request)")
PYEOF
  done
}

cmd_down() {
  load_profile "${1:-}"; require_cluster
  kubectl delete dgd "$SERVE_NAME" -n "$DYNAMO_NAMESPACE" --ignore-not-found
  kubectl delete service "$SERVE_NAME-nodeport" -n "$DYNAMO_NAMESPACE" --ignore-not-found
  ok "$SERVE_NAME removed. Its weights stay in the model cache ($MODEL_CACHE_DIR); ./dynamo/serve.sh purge $PROFILE deletes them."
}

cmd_purge() {
  cmd_down "${1:-}"
  kubectl get pvc "$MODEL_CACHE_PVC" -n "$DYNAMO_NAMESPACE" >/dev/null 2>&1 || { ok "No model cache to purge"; return 0; }
  ensure_model_cache
  export PURGE_DIR="models--${SERVE_MODEL//\//--}"
  export PURGE_ID; PURGE_ID="$(date +%s)"
  render_checked "$ROOT/dynamo/manifests/model-cache-purge.yaml" | kubectl apply -n "$DYNAMO_NAMESPACE" -f - >/dev/null
  kubectl wait --for=condition=complete "job/model-cache-purge-$PURGE_ID" -n "$DYNAMO_NAMESPACE" --timeout=10m \
    || die "purge job failed: kubectl logs -n $DYNAMO_NAMESPACE job/model-cache-purge-$PURGE_ID"
  kubectl logs -n "$DYNAMO_NAMESPACE" "job/model-cache-purge-$PURGE_ID"
  ok "Removed $SERVE_MODEL from the model cache"
}

case "${1:-}" in
  up|test|url|render|down|purge) c="$1"; shift; "cmd_$c" "${1:-}" ;;
  list) cmd_list ;;
  -h|--help|help) usage 0 ;;
  "") cmd_up "" ;;
  *) cmd_up "$1" ;;
esac
