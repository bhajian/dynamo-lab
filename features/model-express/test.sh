#!/usr/bin/env bash
# Model Express demo: with one worker running (the weight source), scale to 2 and then 4 replicas, time each
# new pod to Ready, and read its log to show where its weights came from: a peer over NIXL ("rdma" strategy)
# or disk (instant_tensor / default).
#   ./lab.sh test model-express ["2 4"]          replica counts to step through (default MX_TEST_STEPS)
#   MX_TEST_SCALE_BACK=false ./lab.sh test model-express   keep the scaled-out replicas afterwards
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
source "$ROOT/lib/common.sh"; source "$ROOT/lib/labtest.sh"
STEPS="${1:-$MX_TEST_STEPS}"
BASE="$WORKER_REPLICAS"                       # what we start from and scale back to
MXMETA=modelmetadatas.modelexpress.nvidia.com

# The MX lines worth showing (strings from modelexpress 0.8.0 and vLLM 0.33 sources).
MX_LINES='MxModelLoader|Eligible loaders|Trying strategy|Strategy .* (failed|raised)|No RDMA source available|Source attempt|Trying source worker|Transfer complete|Total receive time|NIXL UCX_TLS override|removed UCX_TLS|Source published successfully|Giving up on source publish|No MX server configured|memory is detected as host|No loading strategy succeeded|artifact install complete|Model loading took'

# worker_pods: names of the worker pods that are not being deleted.
worker_pods() {
  kubectl get pods -n "$NS" --no-headers -o custom-columns='NAME:.metadata.name,DELETING:.metadata.deletionTimestamp' \
    -l "nvidia.com/dynamo-graph-deployment-name=$FEATURE_DGD,nvidia.com/dynamo-component-type=worker" 2>/dev/null \
    | awk '$2 == "<none>" {print $1}' | sort
}

# scale_to N: re-render the feature with WORKER_REPLICAS=N and apply it (same as ./lab.sh scale model-express N).
scale_to() { export WORKER_REPLICAS="$1"; rerender_apply; }

# wait_gone N: wait until only N worker pods exist (after a scale-down).
wait_gone() {
  local start; start=$(date +%s)
  until (( $(pods worker | wc -l) <= $1 )); do
    (( $(date +%s) - start > 300 )) && { warn "worker pods still terminating after 300s"; return 1; }
    sleep 3
  done
}

# sources_ready: weight sources the MX server lists as Ready (one ModelMetadata CR per published worker rank).
sources_ready() {
  kubectl get "$MXMETA" -n "$NS" -o json 2>/dev/null | "$PY" -I -c '
import json, sys
try:
    items = json.load(sys.stdin)["items"]
except Exception:
    items = []
print(sum(1 for i in items if i["spec"].get("sourceType") == "weights"
          and ((i.get("status") or {}).get("worker") or {}).get("status") == "Ready"))'
}

# wait_sources N [TIMEOUT_S]: wait until N weight sources are Ready. A source is published only after the
# worker's /health (9090) is 200; a replica that starts before that finds no peer and loads from disk.
wait_sources() {
  local want="$1" timeout="${2:-300}" start; start=$(date +%s)
  until (( $(sources_ready) >= want )); do
    (( $(date +%s) - start > timeout )) && { warn "only $(sources_ready)/$want weight sources Ready after ${timeout}s"; return 1; }
    sleep 3
  done
}

show_sources() {
  kubectl get "$MXMETA" -n "$NS" \
    -o custom-columns='NAME:.metadata.name,TYPE:.spec.sourceType,STATUS:.status.worker.status,TENSORS:.status.worker.tensorCount,POD:.metadata.ownerReferences[0].name' \
    2>/dev/null || warn "no $MXMETA (CRDs missing?)"
}

# row STEP POD: one table line from a pod's log. Sets STRAT for the verdict.
declare -A STRAT=()
printf -v HDR '%-5s %-44s %-8s %-16s %-11s %-10s %s' step pod ready_s strategy weights_from load_s transfer
row() {
  local step="$1" pod="$2" log strat from load xfer
  log="$(logs_grep "$pod" "$MX_LINES")"
  strat="$(grep -oE 'Trying strategy: [A-Za-z_-]+' <<<"$log" | tail -1 | awk '{print $NF}' || true)"
  case "$strat" in
    rdma) from="peer/NIXL" ;;
    "")   from="?"; strat="(no MX log)" ;;
    *)    from="disk" ;;
  esac
  [[ "$MX_LOAD_FORMAT" != modelexpress ]] && { strat="($MX_LOAD_FORMAT)"; from="disk"; }
  load="$(grep -oE 'Model loading took [0-9.]+ GiB memory and [0-9.]+ seconds' <<<"$log" | tail -1 | awk '{printf "%.1f", $(NF-1)}' || true)"
  xfer="$(grep -oE 'Transfer complete: [0-9]+ tensors, [0-9.]+ GB in [0-9.]+s \([0-9.]+ Gbps\)' <<<"$log" | tail -1 | sed 's/Transfer complete: //' || true)"
  STRAT["$pod"]="$strat"
  printf '%-5s %-44s %-8s %-16s %-11s %-10s %s\n' "$step" "$pod" "$(pod_start_seconds "$pod")" "$strat" "$from" "${load:--}" "${xfer:--}"
}

section "Frontend $FRONTEND_URL (load format: $MX_LOAD_FORMAT, NIXL profile: $NIXL_PROFILE)"
frontend_wait
echo "reply: $(chat 'Say hello in five words.' 16)"

section "Model Express server"
kubectl get deploy,svc -n "$NS" -l app.kubernetes.io/name=modelexpress
kubectl exec -n "$NS" "deploy/$MX_SERVER_NAME" -c modelexpress -- \
  /app/modelexpress-cli --endpoint "http://localhost:$MX_SERVER_PORT" health 2>&1 | sed 's/^/  /' \
  || warn "modelexpress-cli health failed (kubectl logs -n $NS deploy/$MX_SERVER_NAME)"

# Capacity: every replica needs WORKER_GPUS nvidia.com/gpu (time-slices on the single-GPU lab). Slices held by
# other features' pods are not available (and their GPU memory is not ours either: ./lab.sh down <feature>).
have=$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}' | awk '{s+=$1} END {print s+0}')
other=$(kubectl get pods -A -o json | "$PY" -I -c '
import json, sys
dgd = sys.argv[1]
n = 0
for p in json.load(sys.stdin)["items"]:
    if p["status"].get("phase") in ("Succeeded", "Failed"):
        continue
    if (p["metadata"].get("labels") or {}).get("nvidia.com/dynamo-graph-deployment-name") == dgd:
        continue
    for c in p["spec"]["containers"]:
        n += int(((c.get("resources") or {}).get("limits") or {}).get("nvidia.com/gpu", 0))
print(n)' "$FEATURE_DGD" || echo 0)
(( other > 0 )) && warn "$other nvidia.com/gpu held by other pods (another feature still up?); they also share the GPU memory"
max=$(( (have - other) / WORKER_GPUS ))
for n in $STEPS; do
  (( n <= max )) || { warn "step $n needs $((n * WORKER_GPUS)) nvidia.com/gpu, $((have - other)) of $have are free: ./gpu-operator/time-slicing.sh on $((n * WORKER_GPUS + other)) or ./lab.sh down <other feature>"; STEPS="$(tr ' ' '\n' <<<"$STEPS" | awk -v m="$max" '$1<=m' | xargs)"; break; }
done
[[ -n "$STEPS" ]] || die "No scale step fits on the $((have - other)) free nvidia.com/gpu"

section "Source: $BASE replica(s) running, weights published to the MX server?"
if [[ "$(worker_pods | wc -l)" -ne "$BASE" ]]; then
  log "Resetting to $BASE replica(s) first"
  scale_to "$BASE"; wait_gone "$BASE" || true; wait_replicas worker "$BASE" 1800 >/dev/null || die "workers not Ready"
fi
mapfile -t BEFORE < <(worker_pods)
if [[ "$MX_LOAD_FORMAT" == modelexpress ]]; then
  wait_sources "$BASE" 600 || warn "scaling anyway: new replicas will likely find no peer and load from disk"
  show_sources
fi
echo
echo "$HDR"
for p in "${BEFORE[@]}"; do row "src" "$p"; done

TOTAL_NEW=0 P2P_NEW=0
for n in $STEPS; do
  (( n > $(worker_pods | wc -l) )) || continue
  section "Scale to $n replicas"
  mapfile -t OLD < <(worker_pods)
  t0=$(date +%s)
  scale_to "$n"
  wait_replicas worker "$n" 1800 >/dev/null \
    || { kubectl get pods -n "$NS" -l "nvidia.com/dynamo-graph-deployment-name=$FEATURE_DGD" -o wide
         die "new replicas did not become Ready (kubectl describe pod / kubectl logs -c main)"; }
  echo "all $n replicas Ready $(( $(date +%s) - t0 ))s after the scale request"
  echo
  echo "$HDR"
  for p in $(comm -13 <(printf '%s\n' "${OLD[@]}") <(worker_pods)); do
    row "$n" "$p"
    TOTAL_NEW=$((TOTAL_NEW + 1)); [[ "${STRAT[$p]}" == rdma ]] && P2P_NEW=$((P2P_NEW + 1))
    LAST_NEW="$p"
  done
  # Every Ready replica becomes a source too; wait so the next step can pick among them.
  [[ "$MX_LOAD_FORMAT" == modelexpress ]] && { wait_sources "$n" 300 || true; }
done

if [[ -n "${LAST_NEW:-}" ]]; then
  section "MX log of the last new replica ($LAST_NEW)"
  logs_grep "$LAST_NEW" "$MX_LINES" | cut -c1-240 | tail -25
  section "MX client metrics of $LAST_NEW (port $MX_METRICS_PORT)"
  pod_metrics "$LAST_NEW" "$MX_METRICS_PORT" '^mx_(load_seconds_(sum|count)|p2p_transfer_seconds_(sum|count)|nixl_receive_total|p2p_source_attempts_total)' | head -12 || true
fi
if [[ "$MX_LOAD_FORMAT" == modelexpress ]]; then
  section "Weight sources known to the MX server"
  show_sources
  echo "server log (sources published / looked up):"
  kubectl logs -n "$NS" "deploy/$MX_SERVER_NAME" -c modelexpress --tail=5000 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' \
    | grep -E 'PublishMetadata:|GetMetadata |No metadata found' | tail -8 | cut -c1-200 | sed 's/^/  /' || true
fi

section "Every replica serves (round-robin over $(worker_pods | wc -l) workers)"
for i in 1 2 3 4; do printf '  %s\n' "$(chat "Reply with the number $i only." 8 | tr '\n' ' ' | cut -c1-80)"; done

section "Verdict"
echo "new replicas: $TOTAL_NEW, weights from a peer over NIXL: $P2P_NEW (transport: NIXL profile $NIXL_PROFILE)"
if [[ "$MX_LOAD_FORMAT" != modelexpress ]]; then
  ok "Baseline run (--load-format $MX_LOAD_FORMAT): every replica loaded from disk. Compare ready_s/load_s with an MX run."
elif (( TOTAL_NEW == 0 )); then
  warn "No new replicas were started (steps: $STEPS, already running: ${#BEFORE[@]})"
elif (( P2P_NEW == TOTAL_NEW )); then
  ok "Model Express: all $TOTAL_NEW new replicas pulled their weights from a running peer over NIXL instead of disk"
  [[ "$NIXL_PROFILE" == tcp ]] && echo "On this node NIXL runs over TCP with GPU<->host staging; with InfiniBand (./lab.sh nixl ib) the same pull runs at RDMA speed."
elif (( P2P_NEW > 0 )); then
  warn "$P2P_NEW/$TOTAL_NEW new replicas used P2P; the rest fell back to disk (look for 'Strategy rdma failed' above)"
else
  warn "No new replica used P2P. Look in the log above for: 'No RDMA source available' (source not published yet:"
  warn "  scale after 'Source published successfully'), 'memory is detected as host' (NIXL_UCX_TLS needs cuda_copy),"
  warn "  'No MX server configured', or no MX lines at all (the MX plugin did not load / its logs were dropped)."
fi

if [[ "$MX_TEST_SCALE_BACK" == true && "$(worker_pods | wc -l)" -ne "$BASE" ]]; then
  section "Scale back to $BASE replica(s)"
  scale_to "$BASE"; wait_gone "$BASE" || true
  worker_pods
fi
