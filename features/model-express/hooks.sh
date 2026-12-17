# Model Express hooks (sourced by lab.sh). Everything is a manifest; this only adds `./lab.sh status model-express`.

# The MX server, and the weight sources it knows about (one ModelMetadata CR per published worker rank).
status_hook() {
  kubectl get deploy,svc -n "$DYNAMO_NAMESPACE" -l app.kubernetes.io/name=modelexpress
  kubectl get modelmetadatas.modelexpress.nvidia.com -n "$DYNAMO_NAMESPACE" \
    -o custom-columns='NAME:.metadata.name,MODEL:.spec.modelName,TYPE:.spec.sourceType,STATUS:.status.worker.status,TENSORS:.status.worker.tensorCount,POD:.metadata.ownerReferences[0].name' \
    2>/dev/null || echo "(no ModelMetadata CRs yet)"
}
