#!/usr/bin/env bash
# Snapshot demo: wait until the operator has checkpointed a warmed-up worker (SnapshotJob -> PodSnapshot), then start
# one more worker, which the agent restores from the checkpoint, and compare its time to Ready with a cold start.
#   ./lab.sh test snapshot [auto|scale|delete]
#     scale   add one worker replica (needs a free nvidia.com/gpu, e.g. time-slicing on); scaled back at the end
#     delete  delete the newest worker pod; its ReplicaSet creates a replacement (works on one whole GPU)
#     auto    scale when an nvidia.com/gpu is free, else delete (default)
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
source "$ROOT/lib/common.sh"; source "$ROOT/lib/labtest.sh"
MODE="${1:-auto}"
DGD="$FEATURE_DGD"
REL=dynamo-platform-snapshot                     # chart fullname for helm release dynamo-platform
DGD_SEL="nvidia.com/dynamo-graph-deployment-name=$DGD"
WSEL="$DGD_SEL,nvidia.com/dynamo-component-type=worker,!nvidia.com/snapshot-job"   # serving workers, not the capture pod
AGENT_SEL="app.kubernetes.io/name=snapshot,app.kubernetes.io/component=snapshot-agent"
PREREQ_BAD=0

ver_ge() { [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" == "$2" ]]; }      # ver_ge HAVE MIN
need_ver() {                                                                           # need_ver WHAT HAVE MIN
  if [[ -z "$2" ]]; then warn "$1: could not read it (need >= $3)"
  elif ver_ge "$2" "$3"; then printf '  %-24s %-22s ok (>= %s)\n' "$1" "$2" "$3"
  else warn "$1 is $2, Snapshot needs >= $3"; PREREQ_BAD=1; fi
}
node_label() { kubectl get node "$NODE" -o jsonpath="{.metadata.labels.${1//./\\.}}" 2>/dev/null || true; }

# worker_rows: one line per serving worker pod: NAME READY_S RESTORED_S RESTORE_FROM RESTORED_REASON
# (seconds from pod creation to Ready / to the agent's nvidia.com/Restored=True condition; "-" = not yet / never).
worker_rows() {
  kubectl get pods -n "$NS" -l "$WSEL" -o json | "$PY" -I -c '
import json, sys
from datetime import datetime
t = lambda s: datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ")
for p in json.load(sys.stdin)["items"]:
    c = {x["type"]: x for x in p["status"].get("conditions", [])}
    born = t(p["metadata"]["creationTimestamp"])
    since = lambda x: int((t(x["lastTransitionTime"]) - born).total_seconds()) if x and x["status"] == "True" and x.get("lastTransitionTime") else "-"
    rs = c.get("nvidia.com/Restored")
    print(p["metadata"]["name"], since(c.get("Ready")), since(rs),
          (p["metadata"].get("annotations") or {}).get("nvidia.com/restore-from", "-"), (rs or {}).get("reason") or "-")'
}
show_workers() { printf '  %-46s %-8s %-10s %-34s %s\n' POD READY_S RESTORED_S RESTORE_FROM RESTORED; worker_rows | awk '{printf "  %-46s %-8s %-10s %-34s %s\n", $1, $2, $3, $4, $5}'; }

gpu_free() {   # allocatable nvidia.com/gpu on GPU nodes minus what running pods hold
  local alloc used
  alloc=$(kubectl get nodes -l "$GPU_NODE_LABEL=true" -o jsonpath='{range .items[*]}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}' | awk '{s+=$1} END {print s+0}')
  used=$(kubectl get pods -A --field-selector=status.phase!=Succeeded,status.phase!=Failed \
    -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.resources.limits.nvidia\.com/gpu}{"\n"}{end}{end}' | awk '{s+=$1} END {print s+0}')
  echo $(( alloc - used ))
}

agent_log() {   # agent_log NODE REGEX: matching lines of the Snapshot agent on NODE (last 2h)
  local a
  a="$(kubectl get pods -n "$NS" -l "$AGENT_SEL" --field-selector "spec.nodeName=$1" -o name | head -1)"
  [[ -n "$a" ]] || { warn "no Snapshot agent pod on $1"; return 0; }
  kubectl logs -n "$NS" "$a" -c agent --since=2h 2>/dev/null | grep -E "$2" || true
}

section "Frontend $FRONTEND_URL (worker startupPolicy $CHECKPOINT_STARTUP_POLICY, replicas $WORKER_REPLICAS)"
frontend_wait 600
echo "model: $(chat 'Reply with one word: ready?' 8 | head -1)"

section "Prerequisites (Snapshot 0.2.0; read-only)"
NODE="$(kubectl get nodes -l "$GPU_NODE_LABEL=true" -o jsonpath='{.items[0].metadata.name}')"
[[ -n "$NODE" ]] || die "No GPU node (label $GPU_NODE_LABEL=true)"
k8s="$(kubectl version -o json 2>/dev/null | "$PY" -I -c 'import json,sys; print(json.load(sys.stdin)["serverVersion"]["gitVersion"])' || true)"
kernel="$(kubectl get node "$NODE" -o jsonpath='{.status.nodeInfo.kernelVersion}')"
driver="$(node_label nvidia.com/cuda.driver-version.full)"
command -v nvidia-smi >/dev/null 2>&1 && [[ -z "$driver" ]] && driver="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1 || true)"
gpuop="$(kubectl get deploy gpu-operator -n "$GPU_OPERATOR_NAMESPACE" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
cuda="$(node_label nvidia.com/cuda.runtime-version.full)"
echo "  GPU node $NODE: $(node_label nvidia.com/gpu.product) x $(node_label nvidia.com/gpu.count), $(kubectl get node "$NODE" -o jsonpath='{.status.nodeInfo.containerRuntimeVersion}')"
k8s="${k8s#v}"; need_ver "Kubernetes" "${k8s%%+*}" 1.32
need_ver "Kernel" "${kernel%%-*}" 5.13
need_ver "NVIDIA driver" "$driver" 580
gpuop="${gpuop##*:}"; need_ver "GPU Operator" "${gpuop#v}" 26.3
mig="$(node_label nvidia.com/mig.config)"
command -v nvidia-smi >/dev/null 2>&1 && mig="$mig / nvidia-smi: $(nvidia-smi --query-gpu=mig.mode.current --format=csv,noheader 2>/dev/null | sort -u | tr '\n' ' ' || true)"
if [[ "$mig" == *nabled* && "$mig" != *all-disabled* ]] || [[ "$mig" == *": Enabled"* ]]; then
  warn "MIG must be off: $mig"; PREREQ_BAD=1
else printf '  %-24s %s\n' "MIG" "${mig:-no mig label} (must be off)"; fi
kubectl get runtimeclass nvidia >/dev/null 2>&1 && printf '  %-24s %s\n' "RuntimeClass nvidia" present \
  || { warn "RuntimeClass nvidia missing (worker and agent pods use it)"; PREREQ_BAD=1; }
if [[ -n "$cuda" ]] && ver_ge "$cuda" 13.4; then
  printf '  %-24s %s\n' "GPU payload path" "CUDA $cuda >= 13.4: CustomStorage (GPU memory straight to the PVC)"
else
  printf '  %-24s %s\n' "GPU payload path" "CUDA ${cuda:-?} < 13.4: driver-managed (GPU memory staged through the agent's RAM)"
fi
share="$(node_label nvidia.com/gpu.sharing-strategy)"
echo "  GPU sharing: ${share:-none} (nvidia.com/gpu allocatable $(kubectl get node "$NODE" -o jsonpath='{.status.allocatable.nvidia\.com/gpu}'), replicas per GPU $(node_label nvidia.com/gpu.replicas))"
if [[ "$share" == time-slicing ]]; then
  echo "  Time-slicing: the kubelet's device IDs are GPU-<uuid>::<slot>, but the agent takes the GPU UUID from the"
  echo "  container (NVIDIA_VISIBLE_DEVICES, or nvidia-smi inside it: CDI sets NVIDIA_VISIBLE_DEVICES=void), so a pod"
  echo "  restored onto another slot of the same GPU maps 1:1. If the agent logs 'no physical device minor for GPU"
  echo "  GPU-...::N', turn it off (./gpu-operator/time-slicing.sh off) and keep WORKER_REPLICAS=1 (delete mode)."
  w="$(kubectl get pods -n "$NS" -l "$WSEL" -o name 2>/dev/null | head -1 || true)"
  [[ -z "$w" ]] || echo "  $w: NVIDIA_VISIBLE_DEVICES=$(kubectl exec -n "$NS" "$w" -c main -- printenv NVIDIA_VISIBLE_DEVICES 2>/dev/null || echo '?')"
fi
(( PREREQ_BAD == 0 )) || warn "Some prerequisites are not met; capture or restore will probably fail."

section "Snapshot platform (namespace $NS)"
kubectl get crd snapshotjobs.nvidia.com podsnapshots.nvidia.com podsnapshotcontents.nvidia.com >/dev/null 2>&1 \
  || die "Snapshot CRDs missing: ./lab.sh up snapshot installs the 'snapshot' platform overlay"
kubectl get deploy/"$REL"-operator ds/"$REL"-agent pvc/snapshot-pvc -n "$NS" \
  || die "Snapshot operator/agent/PVC missing: ./lab.sh up snapshot"
agent_log "$NODE" 'Starting snapshot agent|PodSnapshot node controller started' | tail -2 | cut -c1-220

section "Checkpoint: waiting for the capture (timeout ${CHECKPOINT_TIMEOUT_S}s)"
start=$(date +%s); last=""
while :; do
  [[ "$(kubectl get dgd "$DGD" -n "$NS" -o jsonpath='{.status.checkpoints.worker.ready}' 2>/dev/null)" == true ]] && break
  sj="$(kubectl get snapshotjobs.nvidia.com -n "$NS" -l "$DGD_SEL" -o jsonpath='{range .items[*]}{.metadata.name} running={.status.conditions[?(@.type=="Running")].status} captured={.status.conditions[?(@.type=="Captured")].status} completed={.status.conditions[?(@.type=="Completed")].status} failed={.status.conditions[?(@.type=="Failed")].status} {.status.conditions[?(@.type=="Failed")].reason}{"\n"}{end}' 2>/dev/null || true)"
  [[ "$sj" != "$last" ]] && { printf '  [%5ss] %s\n' $(( $(date +%s) - start )) "${sj:-no SnapshotJob yet}"; last="$sj"; }
  if grep -q 'failed=True' <<<"$sj"; then
    kubectl get snapshotjobs.nvidia.com -n "$NS" -l "$DGD_SEL" -o jsonpath='{range .items[*]}{range .status.conditions[*]}  {.type}={.status} {.reason}: {.message}{"\n"}{end}{end}'
    kubectl logs -n "$NS" -l nvidia.com/snapshot-job -c main --tail=15 2>/dev/null | cut -c1-240 || true
    agent_log "$NODE" '[Ee]rror|[Ff]ail' | tail -8 | cut -c1-300
    die "The capture failed and is not retried (backoffLimit 0). Fix the cause, then: ./lab.sh down snapshot && ./lab.sh up snapshot"
  fi
  (( $(date +%s) - start > CHECKPOINT_TIMEOUT_S )) && die "No checkpoint after ${CHECKPOINT_TIMEOUT_S}s: ./lab.sh status snapshot"
  sleep 5
done
SNAP="$(kubectl get dgd "$DGD" -n "$NS" -o jsonpath='{.status.checkpoints.worker.checkpointName}')"
SJ="$(kubectl get snapshotjobs.nvidia.com -n "$NS" -l "$DGD_SEL" -o jsonpath="{.items[?(@.status.podSnapshotName==\"$SNAP\")].metadata.name}" 2>/dev/null || true)"
SJ="${SJ%% *}"; [[ -n "$SJ" ]] || die "No SnapshotJob produced PodSnapshot $SNAP"
echo "DGD .status.checkpoints.worker: $(kubectl get dgd "$DGD" -n "$NS" -o jsonpath='{.status.checkpoints.worker}')"
kubectl get snapshotjobs.nvidia.com,podsnapshots.nvidia.com -n "$NS" -l "$DGD_SEL"
kubectl get podsnapshotcontents.nvidia.com 2>/dev/null | head -5 || true
kubectl get job "$SJ" -n "$NS" 2>/dev/null || true
kubectl get pods -n "$NS" -l "nvidia.com/snapshot-job=$SJ" -o wide 2>/dev/null || true
# SnapshotJob timestamps: created -> startedAt (capture pod Ready = engine warmed up and paused) -> Captured.
read -r COLD_JOB DUMP_S < <(kubectl get snapshotjobs.nvidia.com "$SJ" -n "$NS" -o json | "$PY" -I -c '
import json, sys
from datetime import datetime
t = lambda s: datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ")
j = json.load(sys.stdin); st = j.get("status", {})
cap = [c for c in st.get("conditions", []) if c["type"] == "Captured" and c["status"] == "True"]
cold = int((t(st["startedAt"]) - t(j["metadata"]["creationTimestamp"])).total_seconds()) if st.get("startedAt") else "-"
dump = int((t(cap[0]["lastTransitionTime"]) - t(st["startedAt"])).total_seconds()) if cap and st.get("startedAt") else "-"
print(cold, dump)') || true
echo "capture pod: created -> warmed up and paused (ready-for-snapshot): ${COLD_JOB}s; checkpoint dump: ${DUMP_S}s"
echo "capture pod log:"
kubectl logs -n "$NS" -l "nvidia.com/snapshot-job=$SJ" -c main --tail=-1 2>/dev/null \
  | grep -E 'Snapshot mode enabled|Pausing model|Ready for snapshot|snapshot captured' | tail -4 | cut -c1-220 || true
echo "agent log:"
agent_log "$NODE" '=== Starting checkpoint operation ===|Checkpoint timing summary' | tail -2 | cut -c1-400

section "Worker pods before the restore test"
show_workers
COLD_POD="$(worker_rows | awk '$4 == "-" && $2 != "-" {print $2; exit}')"   # an Immediate-policy cold worker, if any

# ---- start one more worker ------------------------------------------------------------------------------------
mapfile -t BEFORE < <(kubectl get pods -n "$NS" -l "$WSEL" -o name | sed 's|^pod/||')
FREE="$(gpu_free)"
[[ "$MODE" == auto ]] && { (( FREE >= WORKER_GPUS )) && MODE=scale || MODE=delete; }
ORIG_REPLICAS="$WORKER_REPLICAS"
scale_back() { export WORKER_REPLICAS="$ORIG_REPLICAS"; rerender_apply; log "worker replicas back to $ORIG_REPLICAS"; }
case "$MODE" in
  scale)
    section "Scale out: worker replicas $ORIG_REPLICAS -> $((ORIG_REPLICAS + 1)) (free nvidia.com/gpu: $FREE)"
    export WORKER_REPLICAS=$((ORIG_REPLICAS + 1)); rerender_apply; trap scale_back EXIT ;;
  delete)
    victim="$(kubectl get pods -n "$NS" -l "$WSEL" --sort-by=.metadata.creationTimestamp -o name | tail -1 | sed 's|^pod/||')"
    [[ -n "$victim" ]] || die "No worker pod to replace"
    section "Replace a worker: deleting $victim (free nvidia.com/gpu: $FREE); its ReplicaSet creates a new pod"
    kubectl delete pod -n "$NS" "$victim" --wait=false ;;
  *) die "Usage: ./lab.sh test snapshot [auto|scale|delete]" ;;
esac
t0=$(date +%s); NEW=""
while [[ -z "$NEW" ]]; do
  for p in $(kubectl get pods -n "$NS" -l "$WSEL" -o name | sed 's|^pod/||'); do
    [[ " ${BEFORE[*]} " == *" $p "* ]] || NEW="$p"
  done
  (( $(date +%s) - t0 > 180 )) && die "No new worker pod after 180s (kubectl get pods -n $NS -l '$WSEL')"
  [[ -n "$NEW" ]] || sleep 2
done
echo "new worker pod: $NEW  restore-from=$(kubectl get pod "$NEW" -n "$NS" -o jsonpath='{.metadata.annotations.nvidia\.com/restore-from}')"
last=""
while :; do
  st="$(kubectl get pod "$NEW" -n "$NS" -o jsonpath='phase={.status.phase} scheduled={.status.conditions[?(@.type=="PodScheduled")].status} restored={.status.conditions[?(@.type=="nvidia.com/Restored")].reason} ready={.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  [[ "$st" != "$last" ]] && { printf '  [%5ss] %s\n' $(( $(date +%s) - t0 )) "$st"; last="$st"; }
  [[ "$st" == *"ready=True"* ]] && break
  if [[ "$st" =~ restored=Restore(Failed|Incompatible|PartiallySucceeded) ]]; then
    kubectl get pod "$NEW" -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="nvidia.com/Restored")].message}'; echo
    agent_log "$NODE" '[Ee]rror|[Ff]ail|[Ii]ncompatib' | tail -8 | cut -c1-300
    die "Restore of $NEW failed (see the condition message and agent log above)"
  fi
  if [[ "$st" == *"scheduled=False"* ]] && (( $(date +%s) - t0 > 120 )); then
    die "$NEW cannot be scheduled (no free nvidia.com/gpu?). Use: ./lab.sh test snapshot delete, or ./gpu-operator/time-slicing.sh on 4"
  fi
  (( $(date +%s) - t0 > 1800 )) && die "$NEW not Ready after 1800s"
  sleep 2
done

section "Restored worker"
show_workers
read -r _ RESTORE_READY RESTORED_S RESTORE_FROM REASON < <(worker_rows | awk -v p="$NEW" '$1 == p') || true
echo "Restored condition: $(kubectl get pod "$NEW" -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="nvidia.com/Restored")]}')"
echo "agent log (restore):"
agent_log "$(kubectl get pod "$NEW" -n "$NS" -o jsonpath='{.spec.nodeName}')" \
  'Restore target detected|=== Starting external restore ===|Restore timing summary|=== External restore completed ===' | tail -4 | cut -c1-400
echo "restored pod log (the restored process may log elsewhere; empty is not an error):"
logs_grep "$NEW" 'restore context|Restore sentinel|snapshot restore|Refreshed snapshot' 1h | tail -4 | cut -c1-220
echo "requests through the frontend (round-robin over all workers):"
for i in 1 2 3 4; do printf '  ttft/total s: %s\n' "$(ttft "Request $i: name a color." 8)"; done

section "Verdict"
COLD="${COLD_POD:-$COLD_JOB}"
src="$([[ -n "$COLD_POD" ]] && echo 'cold worker pod: created -> Ready' || echo 'capture pod: created -> warmed up')"
printf '  %-40s %ss\n' "cold start ($src)" "$COLD" "restored pod: created -> Restored" "$RESTORED_S" "restored pod: created -> Ready" "$RESTORE_READY"
[[ "$RESTORE_FROM" != "-" && "$REASON" == RestoreSucceeded ]] \
  || die "$NEW was not restored from the checkpoint (restore-from=$RESTORE_FROM, Restored=$REASON): it cold-started"
[[ "$RESTORE_FROM" == "$SNAP" ]] || warn "restore-from=$RESTORE_FROM differs from the DGD's checkpoint $SNAP"
if [[ "$COLD" =~ ^[0-9]+$ && "$RESTORE_READY" =~ ^[0-9]+$ ]] && (( RESTORE_READY < COLD )); then
  ok "Restored from PodSnapshot $RESTORE_FROM: Ready in ${RESTORE_READY}s vs ${COLD}s cold ($(awk -v c="$COLD" -v r="$RESTORE_READY" 'BEGIN {printf "%.1f", c / (r > 0 ? r : 1)}')x faster)"
else
  warn "Restored from $RESTORE_FROM, but not faster than the cold start (${RESTORE_READY}s vs ${COLD}s): a small model's cold start is short; try a larger MODEL_NAME"
fi
