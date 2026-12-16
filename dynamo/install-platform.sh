#!/usr/bin/env bash
# Install or update the NVIDIA Dynamo platform (operator + CRDs, plus optional subcharts).
#
# Helm values are YAML templates, not --set flags:
#   dynamo/platform/base.yaml            always applied
#   dynamo/platform/overlays/<name>.yaml applied when enabled, in this order:
#     1. overlays named in DYNAMO_PLATFORM_OVERLAYS (config.env, space-separated)
#     2. overlays enabled with ./lab.sh platform enable <name> (kept in .state/platform-overlays)
#     3. legacy switches: DYNAMO_INSTALL_GROVE_KAI=true -> grove-kai, DYNAMO_ETCD_BITNAMI_LEGACY=true -> etcd-bitnami-legacy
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
[[ "$DYNAMO_INSTALL_GROVE_KAI" == "true" ]] && add_overlay grove-kai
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

log "Installing Dynamo platform $DYNAMO_VERSION into $DYNAMO_NAMESPACE (overlays: ${overlays[*]:-none})"
helm upgrade --install dynamo-platform \
  "https://helm.ngc.nvidia.com/nvidia/ai-dynamo/charts/dynamo-platform-${DYNAMO_VERSION}.tgz" \
  --namespace "$DYNAMO_NAMESPACE" --create-namespace \
  "${opts[@]}" \
  --wait --timeout 15m

kubectl get crd | grep -E 'dynamo.*nvidia.com' || true
kubectl get pods -n "$DYNAMO_NAMESPACE"
ok "Dynamo platform installed (overlays: ${overlays[*]:-none})"
