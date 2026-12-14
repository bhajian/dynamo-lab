#!/usr/bin/env bash
# Remove all Dynamo deployments, the platform chart, and Dynamo CRDs.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
require_cluster
kubectl delete dgd --all -n "$DYNAMO_NAMESPACE" --ignore-not-found 2>/dev/null || true
helm uninstall dynamo-platform -n "$DYNAMO_NAMESPACE" --ignore-not-found
kubectl delete job,serviceaccount,role,rolebinding -n "$DYNAMO_NAMESPACE" \
  -l app.kubernetes.io/instance=dynamo-platform --ignore-not-found 2>/dev/null || true
kubectl get crd -o name | { grep -E 'dynamo.*nvidia\.com' || true; } | xargs -r kubectl delete
kubectl delete namespace "$DYNAMO_NAMESPACE" --ignore-not-found
ok "Dynamo platform removed"
