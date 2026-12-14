#!/usr/bin/env bash
# Install the NVIDIA Dynamo platform (operator + CRDs, NATS, etcd).
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
require_cluster; ensure_helm

[[ $(kubectl get storageclass 2>/dev/null | grep -c '(default)') -gt 0 ]] \
  || warn "No default StorageClass; etcd/NATS PVCs will stay Pending (k3s normally provides local-path)."

opts=()
if [[ "$DYNAMO_INSTALL_GROVE_KAI" == "true" ]]; then
  opts+=(--set global.grove.install=true --set global.kai-scheduler.install=true
         --set-string kai-scheduler.scheduler.args.default-staleness-grace-period=-1s)
fi
if [[ "$DYNAMO_ETCD_BITNAMI_LEGACY" == "true" ]]; then
  opts+=(--set etcd.image.repository=bitnamilegacy/etcd --set etcd.global.security.allowInsecureImages=true)
fi
if [[ -n "$DYNAMO_PROMETHEUS_ENDPOINT" ]]; then
  opts+=(--set "dynamo-operator.dynamo.metrics.prometheusEndpoint=$DYNAMO_PROMETHEUS_ENDPOINT")
fi
# Optional site-specific overrides
[[ -f "$ROOT/dynamo/values.yaml" ]] && opts+=(-f "$ROOT/dynamo/values.yaml")

log "Installing Dynamo platform $DYNAMO_VERSION into $DYNAMO_NAMESPACE ${opts[*]:-}"
helm upgrade --install dynamo-platform \
  "https://helm.ngc.nvidia.com/nvidia/ai-dynamo/charts/dynamo-platform-${DYNAMO_VERSION}.tgz" \
  --namespace "$DYNAMO_NAMESPACE" --create-namespace \
  "${opts[@]}" \
  --wait --timeout 10m

kubectl get crd | grep -E 'dynamo.*nvidia.com' || true
kubectl get pods -n "$DYNAMO_NAMESPACE"
ok "Dynamo platform installed"
