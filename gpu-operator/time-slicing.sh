#!/usr/bin/env bash
# Share each GPU between several pods by time-slicing (for single-GPU test nodes).
#   ./gpu-operator/time-slicing.sh on [N]   advertise every GPU as N nvidia.com/gpu (default $GPU_SLICES)
#   ./gpu-operator/time-slicing.sh off      back to one pod per GPU
#   ./gpu-operator/time-slicing.sh status   allocatable GPUs per node
# Pods already running keep their GPU; the device plugin restarts and the node's capacity changes in ~1 min.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
require_cluster

status() {
  kubectl get nodes -l "$GPU_NODE_LABEL=true" \
    -o custom-columns='NODE:.metadata.name,GPU_ALLOCATABLE:.status.allocatable.nvidia\.com/gpu,SLICES:.metadata.labels.nvidia\.com/gpu\.replicas,PRODUCT:.metadata.labels.nvidia\.com/gpu\.product'
}

patch_policy() {
  kubectl patch clusterpolicies.nvidia.com cluster-policy --type merge \
    --patch "$(render_checked "$ROOT/gpu-operator/time-slicing-policy.yaml")"
}

wait_allocatable() {
  local want="$1" node have i
  node="$(kubectl get nodes -l "$GPU_NODE_LABEL=true" -o jsonpath='{.items[0].metadata.name}')"
  log "Waiting for $node to advertise $want nvidia.com/gpu"
  for i in $(seq 1 60); do
    have="$(kubectl get node "$node" -o jsonpath='{.status.allocatable.nvidia\.com/gpu}')"
    [[ "$have" == "$want" ]] && return 0
    sleep 5
  done
  warn "$node still advertises $have nvidia.com/gpu (want $want). Check: kubectl get pods -n $GPU_OPERATOR_NAMESPACE"
}

physical_gpus() {
  local node; node="$(kubectl get nodes -l "$GPU_NODE_LABEL=true" -o jsonpath='{.items[0].metadata.name}')"
  kubectl get node "$node" -o jsonpath='{.metadata.labels.nvidia\.com/gpu\.count}'
}

case "${1:-status}" in
  on)
    export GPU_SLICES="${2:-$GPU_SLICES}"
    [[ "$GPU_SLICES" =~ ^[0-9]+$ && "$GPU_SLICES" -ge 2 ]] || die "Usage: $0 on <slices >= 2>"
    log "Time-slicing on: every GPU becomes $GPU_SLICES nvidia.com/gpu"
    render_checked "$ROOT/gpu-operator/time-slicing.yaml" | kubectl apply -f -
    TS_CONFIG_NAME=time-slicing-config TS_CONFIG_DEFAULT=any patch_policy
    # The device plugin only re-reads its config when restarted when the ConfigMap content changes.
    kubectl rollout restart daemonset/nvidia-device-plugin-daemonset -n "$GPU_OPERATOR_NAMESPACE" >/dev/null 2>&1 || true
    wait_allocatable $(( $(physical_gpus) * GPU_SLICES ))
    status
    ok "GPUs are shared. Pods on one GPU are not memory-isolated: keep the sum of their memory fractions < 0.9." ;;
  off)
    log "Time-slicing off"
    TS_CONFIG_NAME="" TS_CONFIG_DEFAULT="" patch_policy
    kubectl delete configmap time-slicing-config -n "$GPU_OPERATOR_NAMESPACE" --ignore-not-found
    kubectl rollout restart daemonset/nvidia-device-plugin-daemonset -n "$GPU_OPERATOR_NAMESPACE" >/dev/null 2>&1 || true
    wait_allocatable "$(physical_gpus)"
    status ;;
  status) status ;;
  *) die "Usage: $0 on [N] | off | status" ;;
esac
