# Snapshot hooks (sourced by lab.sh). The DGD is a manifest (10-dgd.yaml); the hooks only do what cannot be one:
#   pre_up      create the checkpoint PV (platform/storage.yaml), THEN enable the "snapshot" platform overlay
#               (its PVC must bind before `helm --wait` returns), and wait for the Snapshot agent
#   post_up     show the checkpoint state
#   status_hook ./lab.sh status snapshot: Snapshot platform, SnapshotJob / PodSnapshot, worker restore state

SNAPSHOT_RELEASE=dynamo-platform-snapshot      # <helm release>-snapshot (chart fullname)

snapshot_storage() {
  if kubectl get pv "$SNAPSHOT_PV" >/dev/null 2>&1; then
    log "Checkpoint PV $SNAPSHOT_PV exists ($(kubectl get pv "$SNAPSHOT_PV" -o jsonpath='{.status.phase} {.spec.hostPath.path}'))"
    # Released = its old PVC is gone (platform uninstalled): free it so the chart's new snapshot-pvc can bind.
    if [[ "$(kubectl get pv "$SNAPSHOT_PV" -o jsonpath='{.status.phase}')" == Released ]]; then
      kubectl patch pv "$SNAPSHOT_PV" --type json -p '[{"op":"remove","path":"/spec/claimRef"}]'
    fi
    return 0
  fi
  [[ -n "$SNAPSHOT_NODE" ]] || SNAPSHOT_NODE="${MODEL_CACHE_NODE:-}"
  [[ -n "$SNAPSHOT_NODE" ]] || SNAPSHOT_NODE="$(kubectl get nodes -l "$GPU_NODE_LABEL=true" -o jsonpath='{.items[0].metadata.name}')"
  [[ -n "$SNAPSHOT_NODE" ]] || die "No GPU node for the checkpoint store; set SNAPSHOT_NODE."
  export SNAPSHOT_NODE
  log "Creating the checkpoint store: $SNAPSHOT_DIR on $SNAPSHOT_NODE as PV $SNAPSHOT_PV (RWX hostPath, single node)"
  render_checked "$FDIR/platform/storage.yaml" | kubectl apply -n "$DYNAMO_NAMESPACE" -f -
  kubectl wait --for=condition=complete job/snapshot-storage-init -n "$DYNAMO_NAMESPACE" --timeout=10m \
    || die "snapshot-storage-init did not finish: kubectl logs -n $DYNAMO_NAMESPACE job/snapshot-storage-init"
}

pre_up() {
  snapshot_storage
  # ensure_overlays is lab.sh's own function (reinstalls the platform only when the overlay was not on yet).
  declare -F ensure_overlays >/dev/null || die "run through ./lab.sh up snapshot"
  ensure_overlays snapshot
  # ensure_overlays reinstalls only when the overlay is new; if an earlier install failed half-way (overlay recorded,
  # Snapshot not deployed), run the install again instead of waiting for an agent that does not exist.
  kubectl get "ds/$SNAPSHOT_RELEASE-agent" -n "$DYNAMO_NAMESPACE" >/dev/null 2>&1 || "$ROOT/dynamo/install-platform.sh"
  # helm --wait does not wait for a one-node DaemonSet (maxUnavailable 1), so wait for the agent here.
  log "Waiting for the Snapshot agent and operator"
  kubectl rollout status "ds/$SNAPSHOT_RELEASE-agent" -n "$DYNAMO_NAMESPACE" --timeout=15m \
    || die "Snapshot agent not ready: kubectl describe ds/$SNAPSHOT_RELEASE-agent -n $DYNAMO_NAMESPACE"
  kubectl rollout status "deploy/$SNAPSHOT_RELEASE-operator" -n "$DYNAMO_NAMESPACE" --timeout=10m \
    || die "Snapshot operator not ready: kubectl describe deploy/$SNAPSHOT_RELEASE-operator -n $DYNAMO_NAMESPACE"
  kubectl get pvc snapshot-pvc -n "$DYNAMO_NAMESPACE"
  log "Checkpoint startup policy: $CHECKPOINT_STARTUP_POLICY (workers $WORKER_REPLICAS, GPU memory fraction $WORKER_GPU_MEM_UTIL each)"
}

snapshot_objects() {
  local sel="nvidia.com/dynamo-graph-deployment-name=$FEATURE_DGD"
  echo "# DGD checkpoint status (.status.checkpoints):"
  kubectl get dgd "$FEATURE_DGD" -n "$DYNAMO_NAMESPACE" -o jsonpath='{.status.checkpoints}' 2>/dev/null; echo
  kubectl get snapshotjobs.nvidia.com,podsnapshots.nvidia.com -n "$DYNAMO_NAMESPACE" -l "$sel" 2>/dev/null || true
  kubectl get pods -n "$DYNAMO_NAMESPACE" -l nvidia.com/snapshot-job -o wide 2>/dev/null || true
  kubectl get pods -n "$DYNAMO_NAMESPACE" -l "$sel,nvidia.com/dynamo-component-type=worker,!nvidia.com/snapshot-job" \
    -o custom-columns='WORKER:.metadata.name,RESTORE_FROM:.metadata.annotations.nvidia\.com/restore-from,RESTORED:.status.conditions[?(@.type=="nvidia.com/Restored")].reason,READY:.status.conditions[?(@.type=="Ready")].status' 2>/dev/null || true
}

post_up() {
  snapshot_objects
  log "Next: ./lab.sh test snapshot  (waits for the checkpoint, then restores a new worker and times it)"
}

status_hook() {
  kubectl get deploy/"$SNAPSHOT_RELEASE"-operator ds/"$SNAPSHOT_RELEASE"-agent pvc/snapshot-pvc -n "$DYNAMO_NAMESPACE" 2>/dev/null \
    || warn "Snapshot platform not installed (./lab.sh up snapshot installs it)"
  snapshot_objects
}
