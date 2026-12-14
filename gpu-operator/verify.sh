#!/usr/bin/env bash
# Show GPU capacity per node and run a CUDA vector-add test pod on a GPU node.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
require_cluster

kubectl get nodes -o custom-columns='NODE:.metadata.name,ARCH:.status.nodeInfo.architecture,GPUS:.status.allocatable.nvidia\.com/gpu,PRODUCT:.metadata.labels.nvidia\.com/gpu\.product'

total=$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}' | awk '{s+=$1} END {print s+0}')
[[ "$total" -gt 0 ]] || die "No allocatable GPUs yet. Check: kubectl get pods -n $GPU_OPERATOR_NAMESPACE"

log "Running CUDA vector-add test"
kubectl delete pod cuda-vectoradd --ignore-not-found >/dev/null
kubectl apply -f "$ROOT/gpu-operator/test-gpu-pod.yaml"
kubectl wait --for=jsonpath='{.status.phase}'=Succeeded pod/cuda-vectoradd --timeout=5m
kubectl logs cuda-vectoradd
kubectl delete pod cuda-vectoradd >/dev/null
ok "GPUs are schedulable ($total total)"
