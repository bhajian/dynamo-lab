#!/usr/bin/env bash
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
require_cluster
helm uninstall gpu-operator -n "$GPU_OPERATOR_NAMESPACE" --ignore-not-found
kubectl delete namespace "$GPU_OPERATOR_NAMESPACE" --ignore-not-found
ok "GPU Operator removed"
