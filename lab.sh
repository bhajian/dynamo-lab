#!/usr/bin/env bash
# Feature lab driver: deploy, test, scale and remove the Dynamo feature demos in features/.
#
#   ./lab.sh list                          features and what they show
#   ./lab.sh vars    <feature>             every template variable and its current value
#   ./lab.sh render  <feature>             print the manifests exactly as they would be applied
#   ./lab.sh up      <feature>             platform overlays -> NIXL profile -> pre_up hook -> apply -> wait Ready
#   ./lab.sh test    <feature> [args]      run the feature's test.sh (needs `up` first)
#   ./lab.sh scale   <feature> <replicas>  re-render with the feature's SCALE_VAR=<replicas> and apply
#   ./lab.sh down    <feature>             delete what `up` applied (platform overlays stay; see below)
#   ./lab.sh status  [feature]             DGDs, pods, and the feature's status hook
#   ./lab.sh nixl    [profile]             show or switch the NIXL transport profile (tcp|ib|auto)
#   ./lab.sh platform list|enable|disable [overlay]   manage dynamo-platform Helm overlays
#
# Any variable can be overridden per run:  WORKER_REPLICAS=4 NIXL_PROFILE=tcp ./lab.sh up disagg
#
# A feature is a directory features/<name>/ containing:
#   feature.env        defaults (plain KEY=value; they beat config.env, the caller's env beats them)
#                      plus FEATURE_DESC, and optionally
#                      FEATURE_OVERLAYS (platform overlays it needs), FEATURE_DGD (DGD to wait for),
#                      SCALE_VAR (variable `scale` sets), FEATURE_WAIT_TIMEOUT, FEATURE_GPUS (total
#                      nvidia.com/gpu requested, as an arithmetic expression such as 'WORKER_REPLICAS*WORKER_GPUS')
#   NN-*.yaml          templates, rendered (lib/render.py) and applied in file-name order
#   *.values.yaml      Helm values templates, used by hooks; never applied directly
#   hooks.sh           optional bash functions: pre_up post_up pre_down post_down status_hook
#   test.sh            optional test/demo, run with the feature's environment exported
ROOT="$(cd "$(dirname "$0")" && pwd)"

# Remember the caller's environment before config.env loads, so that per-run overrides
# (WORKER_REPLICAS=4 ./lab.sh up ...) beat feature.env, which in turn beats config.env.
declare -A _CALLER_ENV=()
while IFS= read -r -d '' _kv; do _CALLER_ENV["${_kv%%=*}"]="${_kv#*=}"; done < <(env -0)
unset _kv

source "$ROOT/lib/common.sh"

FEATURES_DIR="$ROOT/features"
STATE_DIR="$ROOT/.state"
OVERLAY_STATE="$STATE_DIR/platform-overlays"

usage() { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

feature_dir() {
  local f="${1:-}"; [[ -n "$f" ]] || { echo "Missing feature name." >&2; usage 1; }
  [[ -f "$FEATURES_DIR/$f/feature.env" ]] || die "Unknown feature '$f'. Run ./lab.sh list"
  echo "$FEATURES_DIR/$f"
}

# Load a feature's environment: config.env (already loaded) < feature.env < caller's environment.
load_feature() {
  FDIR="$(feature_dir "$1")"; FEATURE="$1"
  FEATURE_DESC="" FEATURE_OVERLAYS="" FEATURE_DGD="" SCALE_VAR="" FEATURE_WAIT_TIMEOUT="" FEATURE_GPUS=0
  ROUTER_MODE=round-robin
  set -a
  # shellcheck disable=SC1091
  source "$FDIR/feature.env"
  : "${FEATURE_WAIT_TIMEOUT:=30m}"
  set +a
  # The caller's values win over feature.env (and config.env).
  local k
  for k in "${!_CALLER_ENV[@]}"; do
    [[ "$k" =~ ^[A-Z_][A-Z0-9_]*$ ]] && export "$k=${_CALLER_ENV[$k]}"
  done
  export FEATURE FDIR ROOT
  # shellcheck disable=SC1091
  [[ -f "$FDIR/hooks.sh" ]] && source "$FDIR/hooks.sh"
  return 0
}

templates() { find "$FDIR" -maxdepth 1 -name '*.yaml' ! -name '*.values.yaml' | sort; }

run_hook() { if declare -F "$1" >/dev/null; then log "hook: $FEATURE/$1"; "$1"; fi; }

nixl_profile_file() {
  local f="$FEATURES_DIR/nixl/profiles/$NIXL_PROFILE.yaml"
  [[ -f "$f" ]] || die "Unknown NIXL_PROFILE '$NIXL_PROFILE'. Available: $(ls "$FEATURES_DIR/nixl/profiles" | sed 's/\.yaml$//' | tr '\n' ' ')"
  echo "$f"
}

apply_nixl_profile() {
  log "NIXL transport profile: $NIXL_PROFILE (RDMA_ENABLED=$RDMA_ENABLED)"
  render_checked "$(nixl_profile_file)" | kubectl apply -n "$DYNAMO_NAMESPACE" -f - >/dev/null
}

overlays_enabled() { [[ -s "$OVERLAY_STATE" ]] && cat "$OVERLAY_STATE" || true; }

# Enable the given platform overlays; reinstall the platform only if something changed.
ensure_overlays() {
  local changed=0 o
  mkdir -p "$STATE_DIR"; touch "$OVERLAY_STATE"
  for o in "$@"; do
    [[ -f "$ROOT/dynamo/platform/overlays/$o.yaml" ]] || die "Unknown platform overlay '$o'"
    grep -qx "$o" "$OVERLAY_STATE" || { echo "$o" >> "$OVERLAY_STATE"; changed=1; }
  done
  if (( changed )); then
    log "Enabling platform overlays: $*"
    "$ROOT/dynamo/install-platform.sh"
  fi
}

# Warn early when the feature asks for more nvidia.com/gpu than the cluster has (e.g. 2 workers on 1 GPU).
check_gpus() {
  local need have
  need=$(( FEATURE_GPUS ))
  (( need > 0 )) || return 0
  have=$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}' | awk '{s+=$1} END {print s+0}')
  if (( have < need )); then
    warn "$FEATURE requests $need nvidia.com/gpu but the cluster has $have allocatable; some pods would stay Pending."
    warn "On a single-GPU node, share the GPU first:  ./gpu-operator/time-slicing.sh on $need"
    [[ "${LAB_FORCE:-false}" == true ]] || die "Not enough GPUs (set LAB_FORCE=true to apply anyway)."
  fi
}

wait_dgd() {
  local dgd="$1" timeout="$2"
  log "Waiting for dgd/$dgd to be Ready (timeout $timeout; image pull + model download can take a while)"
  if ! kubectl wait --for=condition=Ready "dgd/$dgd" -n "$DYNAMO_NAMESPACE" --timeout="$timeout"; then
    kubectl get pods -n "$DYNAMO_NAMESPACE" -l "nvidia.com/dynamo-graph-deployment-name=$dgd" -o wide || true
    die "dgd/$dgd did not become Ready. Check: kubectl describe dgd/$dgd -n $DYNAMO_NAMESPACE"
  fi
}

apply_templates() {
  local files; mapfile -t files < <(templates)
  (( ${#files[@]} )) || return 0
  render_checked "${files[@]}" | kubectl apply -n "$DYNAMO_NAMESPACE" -f -
}

cmd_list() {
  local d name desc
  printf '%-16s %s\n' FEATURE DESCRIPTION
  for d in "$FEATURES_DIR"/*/; do
    name="$(basename "$d")"; [[ -f "$d/feature.env" ]] || continue
    desc="$(bash -c 'set -a; source "$1" >/dev/null 2>&1; echo "$FEATURE_DESC"' _ "$d/feature.env" 2>/dev/null || true)"
    printf '%-16s %s\n' "$name" "$desc"
  done
}

cmd_vars() {
  load_feature "$1"
  local files v; mapfile -t files < <(templates; find "$FDIR" -maxdepth 1 -name '*.values.yaml' | sort; nixl_profile_file)
  echo "# $FEATURE: $FEATURE_DESC"
  for v in $(render --vars "${files[@]}"); do printf '%-32s = %s\n' "$v" "${!v-<unset>}"; done
}

cmd_render() { load_feature "$1"; apply_nixl_profile_dry; local files; mapfile -t files < <(templates); render_checked "${files[@]}"; }
apply_nixl_profile_dry() { echo "# NIXL profile ($NIXL_PROFILE):"; render_checked "$(nixl_profile_file)"; echo "---"; }

cmd_up() {
  load_feature "$1"; require_cluster
  log "Feature: $FEATURE - $FEATURE_DESC"
  # shellcheck disable=SC2086
  [[ -n "$FEATURE_OVERLAYS" ]] && ensure_overlays $FEATURE_OVERLAYS
  check_gpus
  ensure_hf_secret
  ensure_model_cache
  [[ "${MODEL_PREFETCH:-true}" == true && -n "${MODEL_NAME:-}" ]] && ensure_model_prefetched "$MODEL_NAME"
  apply_nixl_profile
  run_hook pre_up
  apply_templates
  [[ -n "$FEATURE_DGD" ]] && wait_dgd "$FEATURE_DGD" "$FEATURE_WAIT_TIMEOUT"
  run_hook post_up
  kubectl get pods -n "$DYNAMO_NAMESPACE" -o wide
  ok "$FEATURE is up: http://localhost:$LAB_NODE_PORT/v1/models (and http://<node-ip>:$LAB_NODE_PORT). Next: ./lab.sh test $FEATURE"
}

cmd_test() {
  load_feature "$1"; shift; require_cluster
  [[ -x "$FDIR/test.sh" ]] || die "$FEATURE has no test.sh"
  "$FDIR/test.sh" "$@"
}

cmd_scale() {
  load_feature "$1"; require_cluster
  local n="${2:-}"
  [[ -n "$SCALE_VAR" ]] || die "$FEATURE does not define SCALE_VAR in feature.env"
  [[ "$n" =~ ^[0-9]+$ ]] || die "Usage: ./lab.sh scale $FEATURE <replicas>"
  export "$SCALE_VAR=$n"
  log "Scaling $FEATURE: $SCALE_VAR=$n"
  apply_templates
}

cmd_down() {
  load_feature "$1"; require_cluster
  run_hook pre_down
  local files; mapfile -t files < <(templates)
  if (( ${#files[@]} )); then
    render "${files[@]}" | kubectl delete -n "$DYNAMO_NAMESPACE" --ignore-not-found -f - || true
  fi
  run_hook post_down
  ok "$FEATURE removed. Platform overlays it enabled stay on: ./lab.sh platform list"
}

cmd_status() {
  require_cluster
  kubectl get dgd -n "$DYNAMO_NAMESPACE" 2>/dev/null || true
  kubectl get pods -n "$DYNAMO_NAMESPACE" -o wide
  if [[ -n "${1:-}" ]]; then load_feature "$1"; run_hook status_hook; fi
}

cmd_nixl() {
  if [[ -z "${1:-}" ]]; then
    echo "Current NIXL_PROFILE=$NIXL_PROFILE (RDMA_ENABLED=$RDMA_ENABLED). Switch with ./lab.sh nixl <profile>. Profiles:"
    for f in "$FEATURES_DIR"/nixl/profiles/*.yaml; do
      printf '  %-8s %s\n' "$(basename "$f" .yaml)" "$(sed -n 's/^# Profile: //p' "$f" | head -1)"
    done
    kubectl get configmap nixl-transport -n "$DYNAMO_NAMESPACE" -o jsonpath='{.data}' 2>/dev/null && echo || true
    return
  fi
  require_cluster
  NIXL_PROFILE="$1"; nixl_profile_file >/dev/null
  RDMA_ENABLED="$([[ "$NIXL_PROFILE" == ib ]] && echo true || echo false)"
  NIXL_KV_BUFFER_DEVICE="$([[ "$NIXL_PROFILE" == tcp ]] && echo cpu || echo cuda)"
  export NIXL_PROFILE RDMA_ENABLED NIXL_KV_BUFFER_DEVICE
  apply_nixl_profile
  mkdir -p "$STATE_DIR"; echo "$NIXL_PROFILE" > "$STATE_DIR/nixl-profile"
  ok "NIXL profile '$NIXL_PROFILE' saved; later ./lab.sh runs use it unless NIXL_PROFILE is set."
  warn "Workers read the profile when they start. Redeploy (./lab.sh up <feature>, which also adds/removes"
  warn "the RDMA resource requests) or restart the workers:"
  echo "  kubectl delete pod -n $DYNAMO_NAMESPACE -l 'nvidia.com/dynamo-component-type in (worker,prefill,decode)'"
}

cmd_platform() {
  local action="${1:-list}" o="${2:-}"
  case "$action" in
    list)
      echo "Available overlays (dynamo/platform/overlays):"
      for f in "$ROOT"/dynamo/platform/overlays/*.yaml; do
        o="$(basename "$f" .yaml)"
        if overlays_enabled | grep -qx "$o" || [[ " $DYNAMO_PLATFORM_OVERLAYS " == *" $o "* ]]; then
          printf '  [on]  %-22s %s\n' "$o" "$(sed -n '1s/^# //p' "$f")"
        else
          printf '  [ ]   %-22s %s\n' "$o" "$(sed -n '1s/^# //p' "$f")"
        fi
      done ;;
    enable)  [[ -n "$o" ]] || die "Usage: ./lab.sh platform enable <overlay>"; require_cluster; ensure_overlays "$o" ;;
    disable)
      [[ -n "$o" ]] || die "Usage: ./lab.sh platform disable <overlay>"; require_cluster
      mkdir -p "$STATE_DIR"; touch "$OVERLAY_STATE"
      grep -vx "$o" "$OVERLAY_STATE" > "$OVERLAY_STATE.tmp" || true; mv "$OVERLAY_STATE.tmp" "$OVERLAY_STATE"
      "$ROOT/dynamo/install-platform.sh" ;;
    render) PLATFORM_DRY_RUN=true "$ROOT/dynamo/install-platform.sh" ;;
    *) die "Usage: ./lab.sh platform list|enable|disable|render [overlay]" ;;
  esac
}

cmd="${1:-}"; shift || true
case "$cmd" in
  list) cmd_list ;;
  vars) cmd_vars "$@" ;;
  render) cmd_render "$@" ;;
  up) cmd_up "$@" ;;
  test) cmd_test "$@" ;;
  scale) cmd_scale "$@" ;;
  down) cmd_down "$@" ;;
  status) cmd_status "$@" ;;
  nixl) cmd_nixl "$@" ;;
  platform) cmd_platform "$@" ;;
  -h|--help|help|"") usage 0 ;;
  *) echo "Unknown command '$cmd'" >&2; usage 1 ;;
esac
