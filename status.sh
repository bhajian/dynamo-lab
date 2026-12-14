#!/usr/bin/env bash
ROOT="$(cd "$(dirname "$0")" && pwd)"
source "$ROOT/lib/common.sh"
require_cluster
log "Nodes";        kubectl get nodes -o custom-columns='NODE:.metadata.name,STATUS:.status.conditions[-1].type,ARCH:.status.nodeInfo.architecture,GPUS:.status.allocatable.nvidia\.com/gpu,VERSION:.status.nodeInfo.kubeletVersion'
log "Helm releases"; helm list -A
log "GPU Operator"; kubectl get pods -n "$GPU_OPERATOR_NAMESPACE" 2>/dev/null || true
log "Dynamo";       kubectl get pods,dgd -n "$DYNAMO_NAMESPACE" 2>/dev/null || true
