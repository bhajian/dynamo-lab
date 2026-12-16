# Helpers for features/*/test.sh. Source after lib/common.sh. Needs FEATURE_DGD (exported by lab.sh).
# All helpers talk to the cluster through kubectl only (port-forward and the API-server pod proxy),
# so the tests run from the control-plane machine without extra tools in the containers.

NS="$DYNAMO_NAMESPACE"
FRONTEND_PORT="${FRONTEND_PORT:-8000}"
FRONTEND_URL="http://127.0.0.1:$FRONTEND_PORT"
_PF_PIDS=()

section() { printf '\n\033[1;35m==== %s ====\033[0m\n' "$*"; }

_cleanup_pf() { local p; for p in "${_PF_PIDS[@]:-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null || true; done; }
trap _cleanup_pf EXIT

# frontend_forward [dgd]: port-forward the DGD's frontend Service to localhost:$FRONTEND_PORT and wait for /health.
frontend_forward() {
  local dgd="${1:-$FEATURE_DGD}"
  kubectl port-forward -n "$NS" "service/${dgd}-frontend" "$FRONTEND_PORT:8000" >/dev/null 2>&1 &
  _PF_PIDS+=($!)
  local _
  for _ in $(seq 1 60); do curl -sf "$FRONTEND_URL/health" >/dev/null 2>&1 && return 0; sleep 2; done
  die "Frontend service/${dgd}-frontend not healthy on $FRONTEND_URL"
}

# chat PROMPT [MAX_TOKENS]: one non-streaming chat completion; prints the reply text.
chat() {
  local body
  body="$("$PY" -I -c 'import json,sys; print(json.dumps({"model": sys.argv[1], "messages":[{"role":"user","content":sys.argv[2]}], "max_tokens": int(sys.argv[3]), "stream": False}))' \
    "$MODEL_NAME" "$1" "${2:-64}")"
  curl -sS "$FRONTEND_URL/v1/chat/completions" -H 'Content-Type: application/json' -d "$body" \
    | "$PY" -I -c 'import json,sys; r=json.load(sys.stdin); print(r["choices"][0]["message"]["content"] if "choices" in r else r)'
}

# ttft PROMPT [MAX_TOKENS]: streaming request; prints "ttft_s total_s" (time to first streamed byte, total time).
ttft() {
  local body
  body="$("$PY" -I -c 'import json,sys; print(json.dumps({"model": sys.argv[1], "messages":[{"role":"user","content":sys.argv[2]}], "max_tokens": int(sys.argv[3]), "stream": True}))' \
    "$MODEL_NAME" "$1" "${2:-16}")"
  curl -sS -o /dev/null -w '%{time_starttransfer} %{time_total}\n' \
    "$FRONTEND_URL/v1/chat/completions" -H 'Content-Type: application/json' -d "$body"
}

# long_prompt SEED WORDS: a deterministic long prompt; the same SEED gives the same text (shared prefix).
long_prompt() {
  "$PY" -I -c '
import random, sys
r = random.Random(sys.argv[1])
words = ["alpha","bravo","charlie","delta","echo","foxtrot","golf","hotel","india","juliet","kilo","lima",
         "mike","november","oscar","papa","quebec","romeo","sierra","tango","uniform","victor","whiskey","xray"]
print(" ".join(r.choice(words) for _ in range(int(sys.argv[2]))))' "$1" "${2:-2000}"
}

# pods COMPONENT_TYPE [dgd]: names of the DGD's pods of a type (frontend|worker|prefill|decode).
pods() {
  kubectl get pods -n "$NS" -o name \
    -l "nvidia.com/dynamo-graph-deployment-name=${2:-$FEATURE_DGD},nvidia.com/dynamo-component-type=$1" \
    | sed 's|^pod/||'
}

# pod_metrics POD [PORT] [REGEX]: Prometheus text from a pod port via the API-server proxy, filtered by REGEX.
# Workers serve metrics on the system port 9090; the frontend on 8000.
pod_metrics() {
  local out
  out="$(kubectl get --raw "/api/v1/namespaces/$NS/pods/$1:${2:-9090}/proxy/metrics" 2>/dev/null)" || { warn "no metrics from $1:${2:-9090}"; return 0; }
  if [[ -n "${3:-}" ]]; then grep -E "${3}" <<<"$out" | grep -v '^#' || true; else printf '%s\n' "$out"; fi
}

# metric_sum POD PORT REGEX: sum of all samples whose line matches REGEX (0 if none).
metric_sum() {
  pod_metrics "$1" "$2" "$3" | awk '{s+=$NF} END {printf "%.0f\n", s+0}'
}

# logs_grep POD REGEX [SINCE]: matching lines from the pod's main container log.
logs_grep() {
  kubectl logs -n "$NS" "$1" -c main --since="${3:-24h}" 2>/dev/null | grep -E "$2" || true
}

# wait_replicas COMPONENT_TYPE N [TIMEOUT_S]: wait until N pods of the type are Ready; prints elapsed seconds.
wait_replicas() {
  local type="$1" want="$2" timeout="${3:-1800}" start ready
  start=$(date +%s)
  while :; do
    ready=$(kubectl get pods -n "$NS" \
      -l "nvidia.com/dynamo-graph-deployment-name=$FEATURE_DGD,nvidia.com/dynamo-component-type=$type" \
      -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -c True || true)
    (( ready >= want )) && { echo $(( $(date +%s) - start )); return 0; }
    (( $(date +%s) - start > timeout )) && { warn "only $ready/$want $type pods Ready after ${timeout}s"; return 1; }
    sleep 3
  done
}

# pod_start_seconds POD: seconds from pod creation to Ready (what a scale-out actually costs).
pod_start_seconds() {
  kubectl get pod -n "$NS" "$1" -o json | "$PY" -I -c '
import json, sys
from datetime import datetime
p = json.load(sys.stdin)
t = lambda s: datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ")
ready = [c for c in p["status"].get("conditions", []) if c["type"] == "Ready" and c["status"] == "True"]
print(int((t(ready[0]["lastTransitionTime"]) - t(p["metadata"]["creationTimestamp"])).total_seconds()) if ready else "not-ready")'
}

# rerender_apply: re-render this feature (with the current environment) and apply it; used by scale tests.
rerender_apply() {
  local files; mapfile -t files < <(find "$FDIR" -maxdepth 1 -name '*.yaml' ! -name '*.values.yaml' | sort)
  render_checked "${files[@]}" | kubectl apply -n "$NS" -f - >/dev/null
}
