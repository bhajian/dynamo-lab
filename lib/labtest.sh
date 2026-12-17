# Helpers for features/*/test.sh. Source after lib/common.sh. Needs FEATURE_DGD (exported by lab.sh).
# All helpers talk to the cluster through kubectl only (port-forward and the API-server pod proxy),
# so the tests run from the control-plane machine without extra tools in the containers.

NS="$DYNAMO_NAMESPACE"
# Features publish their frontend on the NodePort $LAB_NODE_PORT (features/_shared/nodeport.yaml).
FRONTEND_URL="${FRONTEND_URL:-http://127.0.0.1:$LAB_NODE_PORT}"

section() { printf '\n\033[1;35m==== %s ====\033[0m\n' "$*"; }

# frontend_wait [TIMEOUT_S]: wait until the frontend answers /health and lists a model on /v1/models.
frontend_wait() {
  local timeout="${1:-300}" start; start=$(date +%s)
  until curl -sf "$FRONTEND_URL/v1/models" 2>/dev/null | grep -q '"id"'; do
    (( $(date +%s) - start > timeout )) && die "Frontend $FRONTEND_URL has no model after ${timeout}s (kubectl get pods -n $NS)"
    sleep 3
  done
}
frontend_forward() { frontend_wait "$@"; }   # older name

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
# Anchor counters on their _total series: a bare prefix also matches the *_created timestamps.
metric_sum() {
  pod_metrics "$1" "$2" "$3" | awk '{s+=$NF} END {printf "%.0f\n", s+0}'
}

# logs_grep POD REGEX [SINCE]: matching lines from the pod's main container log (colour codes removed).
logs_grep() {
  kubectl logs -n "$NS" "$1" -c main --since="${3:-24h}" 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | grep -E "$2" || true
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

# chat_json SYSTEM USER [MAX_TOKENS]: chat completion that also asks for the serving worker ids (nvext);
# prints one JSON line: {"worker": <decode worker id>, "prefill_worker": ..., "cached": <cached prompt tokens>,
# "prompt_tokens": ..., "ms": <latency>, "text": ...}.
chat_json() {
  "$PY" -I - "$FRONTEND_URL" "$MODEL_NAME" "$1" "$2" "${3:-16}" <<'PYEOF'
import json, sys, time, urllib.request
url, model, system, user, max_tokens = sys.argv[1:6]
body = {"model": model, "max_tokens": int(max_tokens), "temperature": 0,
        "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}],
        "nvext": {"extra_fields": ["worker_id"]}}
t = time.time()
req = urllib.request.Request(url + "/v1/chat/completions", data=json.dumps(body).encode(),
                             headers={"Content-Type": "application/json"})
r = json.load(urllib.request.urlopen(req, timeout=600))
ms = int((time.time() - t) * 1000)
wid = (r.get("nvext") or {}).get("worker_id") or {}
usage = r.get("usage") or {}
print(json.dumps({"worker": wid.get("decode_worker_id"), "prefill_worker": wid.get("prefill_worker_id"),
                  "cached": (usage.get("prompt_tokens_details") or {}).get("cached_tokens"),
                  "prompt_tokens": usage.get("prompt_tokens"), "ms": ms,
                  "text": (r["choices"][0]["message"].get("content") or "")[:80]}))
PYEOF
}

# rerender_apply: re-render this feature (with the current environment) and apply it; used by scale tests.
rerender_apply() {
  local files; mapfile -t files < <(find "$FDIR" -maxdepth 1 -name '*.yaml' ! -name '*.values.yaml' | sort)
  render_checked "${files[@]}" | kubectl apply -n "$NS" -f - >/dev/null
}
