#!/usr/bin/env bash
# Deploy a test model with Dynamo (aggregated vLLM) and wait until it is ready.
# Usage: ./dynamo/deploy-model.sh [manifest]   (default: dynamo/manifests/vllm-agg.yaml)
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
require_cluster

MANIFEST="${1:-$ROOT/dynamo/manifests/vllm-agg.yaml}"

kubectl create secret generic hf-token-secret -n "$DYNAMO_NAMESPACE" \
  --from-literal=HF_TOKEN="$HF_TOKEN" --dry-run=client -o yaml | kubectl apply -f -

log "Deploying $MODEL_NAME as dgd/$DGD_NAME"
sed -e "s|__DYNAMO_VERSION__|$DYNAMO_VERSION|g" \
    -e "s|__MODEL_NAME__|$MODEL_NAME|g" \
    -e "s|__DGD_NAME__|$DGD_NAME|g" "$MANIFEST" \
  | kubectl apply -n "$DYNAMO_NAMESPACE" -f -

log "Waiting for dgd/$DGD_NAME to be Ready (image pull + model download can take a while)"
kubectl wait --for=condition=Ready "dgd/$DGD_NAME" -n "$DYNAMO_NAMESPACE" --timeout=30m
kubectl get pods -n "$DYNAMO_NAMESPACE" -o wide
ok "Model deployed. Test it with ./dynamo/test-inference.sh"
