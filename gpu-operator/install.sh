#!/usr/bin/env bash
# Install the NVIDIA GPU Operator (device plugin, container toolkit, DCGM, GPU feature discovery).
# Safe to run before GPU nodes join: the operator configures each GPU node as it arrives.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
require_cluster; ensure_helm

log "Installing GPU Operator $GPU_OPERATOR_VERSION (driver.enabled=$GPU_DRIVER_ENABLED, toolkit.enabled=$GPU_TOOLKIT_ENABLED)"
helm repo add nvidia https://helm.ngc.nvidia.com/nvidia --force-update >/dev/null
helm repo update nvidia >/dev/null
helm upgrade --install gpu-operator nvidia/gpu-operator \
  --version "$GPU_OPERATOR_VERSION" \
  --namespace "$GPU_OPERATOR_NAMESPACE" --create-namespace \
  -f "$ROOT/gpu-operator/values-k3s.yaml" \
  --set driver.enabled="$GPU_DRIVER_ENABLED" \
  --set toolkit.enabled="$GPU_TOOLKIT_ENABLED" \
  --wait --timeout 10m

kubectl get pods -n "$GPU_OPERATOR_NAMESPACE"
ok "GPU Operator installed. After GPU nodes join, run gpu-operator/verify.sh"
