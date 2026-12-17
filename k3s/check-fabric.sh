#!/usr/bin/env bash
# Check the GPU interconnect on every GPU node: NVLink / NVSwitch fabric, InfiniBand / RoCE ports, GPUDirect RDMA,
# the node's allocatable nvidia.com/gpu and RDMA resources, and GPU Operator / Network Operator state.
#
#   ./k3s/check-fabric.sh                 all nodes labelled $GPU_NODE_LABEL=true
#   ./k3s/check-fabric.sh <node>...       only these nodes
#   FABRIC_QUIET=1 ./k3s/check-fabric.sh  summary only (full logs are always saved to .state/fabric/<node>.log)
#
# Runs one short-lived pod per node (k3s/fabric-check.yaml: pinned with nodeName, no GPU requested, read-only
# hostPath /sys and /dev) and deletes it afterwards. Exit status 1 if any check FAILs.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
require_cluster

# The runtime image is already on GPU nodes; any glibc image works (e.g. FABRIC_IMAGE=ubuntu:24.04).
: "${FABRIC_IMAGE:=$RUNTIME_IMAGE}"
: "${FABRIC_NAMESPACE:=default}"
: "${FABRIC_TIMEOUT:=600}"           # seconds; the first run on a new node may pull the image
: "${FABRIC_QUIET:=}"
NIXL_PROFILE="${NIXL_PROFILE:-tcp}"
LOGDIR="$ROOT/.state/fabric"; mkdir -p "$LOGDIR"
export FABRIC_IMAGE FABRIC_TIMEOUT     # also the pod's activeDeadlineSeconds (k3s/fabric-check.yaml)

if [[ $# -gt 0 ]]; then nodes=("$@")
else mapfile -t nodes < <(kubectl get nodes -l "$GPU_NODE_LABEL=true" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
fi
[[ ${#nodes[@]} -gt 0 ]] || die "No GPU nodes (label $GPU_NODE_LABEL=true). Join one, wait for the GPU Operator, or name nodes."
for n in "${nodes[@]}"; do kubectl get node "$n" >/dev/null 2>&1 || die "No node named '$n' (kubectl get nodes)"; done

pod_name() { echo "fabric-check-$1" | tr '[:upper:].' '[:lower:]-' | cut -c1-63 | sed 's/-*$//'; }
cleanup() { kubectl delete pod -n "$FABRIC_NAMESPACE" -l app.kubernetes.io/name=fabric-check --ignore-not-found --timeout=60s >/dev/null 2>&1 || true; }
trap cleanup EXIT

declare -A RESULT          # "<node>|<check>" -> "STATUS|detail"
declare -a ORDER=()
record() {                 # record NODE CHECK STATUS DETAIL
  [[ -n "${RESULT[$1|$2]+x}" ]] || ORDER+=("$1|$2")
  RESULT["$1|$2"]="$3|$4"
}

# ---- 1. Start one pod per node (in parallel) ------------------------------------------------------------------
cleanup
log "Starting fabric-check pods on: ${nodes[*]} (image $FABRIC_IMAGE)"
for n in "${nodes[@]}"; do
  FABRIC_NODE="$n" FABRIC_POD="$(pod_name "$n")" render_checked "$ROOT/k3s/fabric-check.yaml" \
    | kubectl apply -n "$FABRIC_NAMESPACE" -f - >/dev/null
done

# ---- 2. Kubernetes-side checks (while the pods run) -------------------------------------------------------------
policy_json="$(kubectl get clusterpolicies.nvidia.com -o json 2>/dev/null || echo '{"items":[]}')"
read -r cp_state cp_rdma cp_hostmofed cp_gdr cp_driver < <(printf '%s' "$policy_json" | "$PY" -I -c '
import json, sys
items = json.load(sys.stdin).get("items", [])
if not items: print("missing - - - -"); sys.exit()
p = items[0]; s = p.get("spec", {}); d = s.get("driver", {}); r = d.get("rdma", {})
print(p.get("status", {}).get("state", "unknown"), str(r.get("enabled", False)).lower(),
      str(r.get("useHostMofed", False)).lower(), str(s.get("gdrcopy", {}).get("enabled", False)).lower(),
      str(d.get("enabled", True)).lower())')
netop="none"
if kubectl get crd nicclusterpolicies.mellanox.com >/dev/null 2>&1; then
  netop="$(kubectl get nicclusterpolicies.mellanox.com -o jsonpath='{range .items[*]}{.metadata.name}={.status.state}{" "}{end}' 2>/dev/null)"
  netop="${netop:-CRD present, no NicClusterPolicy}"
fi

for n in "${nodes[@]}"; do
  node_json="$(kubectl get node "$n" -o json)"
  read -r gpu_alloc gpu_count gpu_replicas rdma_list < <(printf '%s' "$node_json" | "$PY" -I -c '
import json, sys
n = json.load(sys.stdin); a = n["status"].get("allocatable", {}); l = n["metadata"].get("labels", {})
rdma = [f"{k}={v}" for k, v in sorted(a.items())
        if k.startswith("rdma/") or k in ("nvidia.com/hostdev", "vpc.amazonaws.com/efa") or "rdma" in k]
print(a.get("nvidia.com/gpu", "0"), l.get("nvidia.com/gpu.count", "?"), l.get("nvidia.com/gpu.replicas", "1"),
      ",".join(rdma) or "-")')
  if [[ "${gpu_alloc:-0}" -gt 0 ]]; then
    extra=""; [[ "$gpu_replicas" != 1 ]] && extra=" (time-sliced: $gpu_count physical x $gpu_replicas)"
    record "$n" gpu-allocatable PASS "nvidia.com/gpu=$gpu_alloc$extra"
  else
    record "$n" gpu-allocatable FAIL "no allocatable nvidia.com/gpu: kubectl get pods -n $GPU_OPERATOR_NAMESPACE -o wide"
  fi

  bad="$(kubectl get pods -n "$GPU_OPERATOR_NAMESPACE" --field-selector "spec.nodeName=$n" --no-headers 2>/dev/null \
    | awk '$3!="Running" && $3!="Completed" {printf "%s(%s) ", $1, $3}')"
  if [[ "$cp_state" == ready && -z "$bad" ]]; then
    record "$n" gpu-operator PASS "ClusterPolicy ready; operator pods on node Running"
  elif [[ "$cp_state" == missing ]]; then
    record "$n" gpu-operator FAIL "no ClusterPolicy: ./gpu-operator/install.sh"
  else
    record "$n" gpu-operator WARN "ClusterPolicy $cp_state; not running on node: ${bad:-none}"
  fi
  # remember for the RDMA verdict once the pod has reported the NICs
  declare -g "RDMA_LIST_${n//[^a-zA-Z0-9]/_}=$rdma_list"
done

# ---- 3. Collect the pods' results --------------------------------------------------------------------------------
for n in "${nodes[@]}"; do
  pod="$(pod_name "$n")"; logf="$LOGDIR/$n.log"
  start=$(date +%s); phase=""
  while (( $(date +%s) - start < FABRIC_TIMEOUT )); do
    phase="$(kubectl get pod "$pod" -n "$FABRIC_NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [[ "$phase" == Succeeded || "$phase" == Failed ]] && break
    sleep 2
  done
  if [[ "$phase" != Succeeded ]]; then
    kubectl get pod "$pod" -n "$FABRIC_NAMESPACE" -o wide 2>&1 | tail -1 >&2 || true
    kubectl describe pod "$pod" -n "$FABRIC_NAMESPACE" 2>/dev/null | sed -n '/^Events:/,$p' | tail -5 >&2 || true
  fi
  kubectl logs "$pod" -n "$FABRIC_NAMESPACE" >"$logf" 2>&1 || true
  if ! grep -q '^@@DONE' "$logf"; then
    record "$n" fabric-pod FAIL "pod $pod did not finish; see $logf"
    continue
  fi
  if [[ -z "$FABRIC_QUIET" ]]; then
    printf '\n\033[1;35m==== %s ====\033[0m' "$n"; grep -v -e '^@@' "$logf"
  fi
  ib_present=no
  while read -r _ name status detail; do
    record "$n" "$name" "$status" "$detail"
    [[ "$name" == rdma-ports && "$status" != SKIP ]] && ib_present=yes
  done < <(grep '^@@CHECK ' "$logf")

  # RDMA resource: what NIXL's ib profile requests ($RDMA_RESOURCE, from config.env)
  v="RDMA_LIST_${n//[^a-zA-Z0-9]/_}"; rdma_list="${!v}"
  have="$(tr ',' '\n' <<<"$rdma_list" | awk -F= -v r="$RDMA_RESOURCE" '$1==r {print $2}')"
  if [[ -n "$have" && "$have" != 0 ]]; then
    record "$n" rdma-resource PASS "$RDMA_RESOURCE=$have (all RDMA resources: $rdma_list)"
  elif [[ "$ib_present" == no ]]; then
    if [[ "$NIXL_PROFILE" == ib ]]; then
      record "$n" rdma-resource FAIL "NIXL profile is ib but the node has no RDMA NIC: ./lab.sh nixl tcp"
    else
      record "$n" rdma-resource SKIP "no RDMA NIC, nothing to advertise (RDMA resources: $rdma_list)"
    fi
  else
    st=WARN; [[ "$NIXL_PROFILE" == ib ]] && st=FAIL
    record "$n" rdma-resource "$st" "RDMA NICs present but $RDMA_RESOURCE not allocatable (have: $rdma_list): install the Network Operator's RDMA shared device plugin, or set RDMA_RESOURCE"
  fi
done

# ---- 4. Summary ----------------------------------------------------------------------------------------------------
printf '\n\033[1;35m==== Cluster ====\033[0m\n'
echo "GPU Operator ClusterPolicy: state=$cp_state driver.enabled=$cp_driver driver.rdma.enabled=$cp_rdma useHostMofed=$cp_hostmofed gdrcopy.enabled=$cp_gdr"
echo "Network Operator (NicClusterPolicy): $netop"
echo "NIXL profile: $NIXL_PROFILE   RDMA_RESOURCE: $RDMA_RESOURCE   logs: $LOGDIR/"

printf '\n\033[1;35m==== Summary ====\033[0m\n'
fails=0; warns=0
for k in "${ORDER[@]}"; do
  IFS='|' read -r st detail <<<"${RESULT[$k]}"
  case "$st" in
    PASS) c='1;32' ;; WARN) c='1;33'; warns=$((warns+1)) ;; FAIL) c='1;31'; fails=$((fails+1)) ;; *) c='0;37' ;;
  esac
  printf '%-14s %-16s \033[%sm%-4s\033[0m  %s\n' "${k%%|*}" "${k#*|}" "$c" "$st" "$detail"
done
echo
ib_ok=yes
for n in "${nodes[@]}"; do
  for c in rdma-ports gpudirect-rdma rdma-resource; do
    [[ "${RESULT[$n|$c]:-}" == PASS\|* ]] || ib_ok=no
  done
done
if [[ "$ib_ok" == yes ]]; then
  ok "Every node passes the RDMA checks: './lab.sh nixl ib' can be used (current profile: $NIXL_PROFILE)."
else
  log "Not every node passes the RDMA checks: keep NIXL on tcp (current profile: $NIXL_PROFILE)."
fi
[[ $fails -eq 0 ]] || die "$fails check(s) failed, $warns warning(s)."
ok "No failures ($warns warning(s))."
