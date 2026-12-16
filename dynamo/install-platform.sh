#!/usr/bin/env bash
# Install or update the NVIDIA Dynamo platform (operator + CRDs, plus optional subcharts).
#
# Helm values are YAML templates, not --set flags:
#   dynamo/platform/base.yaml            always applied
#   dynamo/platform/overlays/<name>.yaml applied when enabled, in this order:
#     1. overlays named in DYNAMO_PLATFORM_OVERLAYS (config.env, space-separated; default: kai-scheduler)
#     2. overlays enabled with ./lab.sh platform enable <name> (kept in .state/platform-overlays)
#     3. switches: DYNAMO_INSTALL_GROVE_KAI=true -> kai-scheduler + grove, DYNAMO_ETCD_BITNAMI_LEGACY=true -> etcd-bitnami-legacy
#   dynamo/values.yaml                   your own git-ignored overrides, applied last
# The install is declarative: an overlay that is no longer enabled is removed on the next run.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
require_cluster; ensure_helm

PLATFORM_DIR="$ROOT/dynamo/platform"
STATE_FILE="$ROOT/.state/platform-overlays"

[[ $(kubectl get storageclass 2>/dev/null | grep -c '(default)') -gt 0 ]] \
  || warn "No default StorageClass; PVCs will stay Pending (k3s normally provides local-path)."

overlays=()
add_overlay() { local o; for o in "$@"; do [[ " ${overlays[*]:-} " == *" $o "* ]] || overlays+=("$o"); done; }
# shellcheck disable=SC2086
add_overlay $DYNAMO_PLATFORM_OVERLAYS
[[ -s "$STATE_FILE" ]] && mapfile -t saved < "$STATE_FILE" && add_overlay "${saved[@]}"
[[ "$DYNAMO_INSTALL_GROVE_KAI" == "true" ]] && add_overlay kai-scheduler grove
[[ "$DYNAMO_ETCD_BITNAMI_LEGACY" == "true" ]] && add_overlay etcd-bitnami-legacy

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
opts=()
render_checked "$PLATFORM_DIR/base.yaml" > "$tmp/00-base.yaml"; opts+=(-f "$tmp/00-base.yaml")
i=1
for o in "${overlays[@]:-}"; do
  [[ -n "$o" ]] || continue
  f="$PLATFORM_DIR/overlays/$o.yaml"
  [[ -f "$f" ]] || die "Unknown platform overlay '$o' (no $f). Available: $(ls "$PLATFORM_DIR/overlays" | sed 's/\.yaml$//' | tr '\n' ' ')"
  render_checked "$f" > "$tmp/$(printf '%02d' $i)-$o.yaml"; opts+=(-f "$tmp/$(printf '%02d' $i)-$o.yaml"); i=$((i+1))
done
[[ -f "$ROOT/dynamo/values.yaml" ]] && opts+=(-f "$ROOT/dynamo/values.yaml")

if [[ "${PLATFORM_DRY_RUN:-false}" == "true" ]]; then
  for f in "$tmp"/*.yaml; do echo "# ---- $(basename "$f")"; cat "$f"; done
  exit 0
fi

CHART="https://helm.ngc.nvidia.com/nvidia/ai-dynamo/charts/dynamo-platform-${DYNAMO_VERSION}.tgz"

# Helm installs a subchart's crds/ only on the release's first install, never on upgrade. So when an overlay
# turns on a subchart later (kai-scheduler, grove, snapshot), create the CRDs it brings that are still missing.
log "Checking subchart CRDs"
helm template dynamo-platform "$CHART" --namespace "$DYNAMO_NAMESPACE" "${opts[@]}" --include-crds > "$tmp/all.yaml"
"$PY" -I - "$tmp/all.yaml" "$tmp/crds" <<'PYEOF'
import os, sys, yaml
os.makedirs(sys.argv[2], exist_ok=True)
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get("kind") == "CustomResourceDefinition":
        with open(os.path.join(sys.argv[2], d["metadata"]["name"] + ".yaml"), "w") as f:
            yaml.safe_dump(d, f)
PYEOF
for f in "$tmp"/crds/*.yaml; do
  [[ -e "$f" ]] || continue
  crd="$(basename "$f" .yaml)"
  kubectl get crd "$crd" >/dev/null 2>&1 && continue
  log "Creating missing CRD $crd"
  kubectl create -f "$f" >/dev/null
  kubectl wait --for=condition=Established "crd/$crd" --timeout=60s >/dev/null
done

log "Installing Dynamo platform $DYNAMO_VERSION into $DYNAMO_NAMESPACE (overlays: ${overlays[*]:-none})"
# The chart's post-install hook creates KAI queues, which KAI's own webhook validates. On the first install of
# KAI that webhook (deployed by the KAI operator, so not covered by --wait) may not be up yet; then wait and retry.
for attempt in 1 2 3; do
  if helm upgrade --install dynamo-platform "$CHART" \
      --namespace "$DYNAMO_NAMESPACE" --create-namespace \
      "${opts[@]}" \
      --wait --timeout 15m; then
    break
  fi
  (( attempt < 3 )) || die "helm upgrade failed 3 times; see the errors above"
  warn "helm upgrade attempt $attempt failed; waiting for the platform's controllers, then retrying"
  sleep 15
  kubectl wait --for=condition=Available deployment --all -n "$DYNAMO_NAMESPACE" --timeout=5m >/dev/null || true
done

kubectl get crd | grep -E 'dynamo.*nvidia.com' || true
kubectl get pods -n "$DYNAMO_NAMESPACE"
if [[ " ${overlays[*]:-} " == *" kai-scheduler "* ]]; then
  log "KAI scheduler queues (Dynamo uses 'dynamo'):"
  kubectl get queues.scheduling.run.ai 2>/dev/null || warn "No KAI queues yet: check 'kubectl get pods -A | grep kai'"
fi
ok "Dynamo platform installed (overlays: ${overlays[*]:-none})"
