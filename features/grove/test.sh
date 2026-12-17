#!/usr/bin/env bash
# Grove + KAI demo: show what the DGD became (PodCliqueSet -> PodCliques -> PodGang -> KAI PodGroup in a queue),
# how every pod was scheduled (schedulerName, KAI queue label, gang membership), then send a request through
# the disaggregated graph (frontend -> prefill -> NIXL KV transfer -> decode).
#   ./lab.sh test grove
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
source "$ROOT/lib/common.sh"; source "$ROOT/lib/labtest.sh"
DGD="$FEATURE_DGD"
# Grove and KAI both register the short name "pg" (podgangs / podgroups): always use the full resource names.
PCS_RES=podcliquesets.grove.io PCSG_RES=podcliquescalinggroups.grove.io PCLQ_RES=podcliques.grove.io
GANG_RES=podgangs.scheduler.grove.io PG_RES=podgroups.scheduling.run.ai Q_RES=queues.scheduling.run.ai

section "dgd/$DGD: workload provider and KAI queue"
kubectl get crd "$PCS_RES" >/dev/null 2>&1 || die "Grove is not installed (no CRD $PCS_RES). Run ./lab.sh up grove (it enables the grove overlay)."
kubectl get dgd "$DGD" -n "$NS" >/dev/null 2>&1 || die "dgd/$DGD not found in $NS: ./lab.sh up grove"
provider="$(kubectl get dgd "$DGD" -n "$NS" -o jsonpath='{.metadata.annotations.nvidia\.com/workload-provider}')"
QUEUE="$(kubectl get dgd "$DGD" -n "$NS" -o jsonpath='{.metadata.annotations.nvidia\.com/kai-scheduler-queue}')"
QUEUE="${QUEUE:-dynamo}"
echo "nvidia.com/workload-provider = ${provider:-<none>}   nvidia.com/kai-scheduler-queue = $QUEUE"
[[ "$provider" == grove ]] || die "dgd/$DGD uses provider '${provider:-?}', not grove: it was created before Grove was on. Recreate it: ./lab.sh down grove && ./lab.sh up grove"

# The PodCliqueSet carries the DGD's name label; Grove labels everything it creates with part-of=<PodCliqueSet>.
PCS="$(kubectl get "$PCS_RES" -n "$NS" -l "nvidia.com/dynamo-graph-deployment-name=$DGD" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
PCS="${PCS:-$DGD}"
SEL="app.kubernetes.io/part-of=$PCS"

section "Grove: PodCliqueSet $PCS -> PodCliques (one per component; multinode components add a scaling group)"
kubectl get "$PCS_RES" "$PCS" -n "$NS" || die "no PodCliqueSet $PCS for dgd/$DGD (kubectl describe dgd/$DGD -n $NS)"
kubectl get "$PCSG_RES" -n "$NS" -l "$SEL" 2>/dev/null | sed '/^No resources/d' || true
kubectl get "$PCLQ_RES" -n "$NS" -l "$SEL" -o wide

section "Grove: PodGang (the unit that is scheduled all-or-nothing)"
mapfile -t GANGS < <(kubectl get "$GANG_RES" -n "$NS" -l "$SEL" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
kubectl get "$GANG_RES" -n "$NS" -l "$SEL"
kubectl get "$GANG_RES" -n "$NS" -l "$SEL" -o jsonpath='{range .items[*]}{"podgang "}{.metadata.name}{":\n"}{range .spec.podgroups[*]}{"  clique "}{.name}{"  minReplicas="}{.minReplicas}{"  pods="}{.podReferences[*].name}{"\n"}{end}{end}'

section "KAI: PodGroup per PodGang (queue, gang minimum, one subgroup per clique)"
# Grove's KAI backend names each PodGroup after its PodGang (<pcs>-0-<epoch>). With no gang, list nothing
# (a bare "kubectl get podgroups" would show every other workload's PodGroups).
if (( ${#GANGS[@]} == 0 )); then
  warn "no PodGang for $PCS yet (kubectl describe $PCS_RES $PCS -n $NS)"
else
  kubectl get "$PG_RES" -n "$NS" "${GANGS[@]}" 2>/dev/null || warn "no KAI PodGroup named like the PodGang(s) ${GANGS[*]}: is the kai-scheduler overlay on? (./lab.sh platform list)"
  # One object per call: "kubectl get <res> <one-name>" returns the object itself, not a List with .items.
  for g in "${GANGS[@]}"; do
    kubectl get "$PG_RES" -n "$NS" "$g" -o jsonpath='{"podgroup "}{.metadata.name}{"  queue="}{.spec.queue}{"  minMember="}{.spec.minMember}{"\n"}{range .spec.subGroups[*]}{"  subgroup "}{.name}{"  minMember="}{.minMember}{"\n"}{end}' 2>/dev/null || true
  done
fi
PG_QUEUE="$(kubectl get "$PG_RES" -n "$NS" "${GANGS[0]:-none}" -o jsonpath='{.spec.queue}' 2>/dev/null || true)"

section "KAI queues (kubectl get queues)"
kubectl get "$Q_RES" || warn "cannot list KAI queues: is the kai-scheduler overlay on? (./lab.sh platform list)"
echo "queue $QUEUE status: $(kubectl get "$Q_RES" "$QUEUE" -o jsonpath='{.status}' 2>/dev/null || echo '<missing>')"

section "Pods: scheduler, KAI queue label, Grove clique/gang, node"
kubectl get pods -n "$NS" -l "nvidia.com/dynamo-graph-deployment-name=$DGD" -o custom-columns='POD:.metadata.name,SCHEDULER:.spec.schedulerName,QUEUE:.metadata.labels.kai\.scheduler/queue,PODCLIQUE:.metadata.labels.grove\.io/podclique,PODGANG:.metadata.labels.grove\.io/podgang,NODE:.spec.nodeName,PHASE:.status.phase'
mapfile -t POD_INFO < <(kubectl get pods -n "$NS" -l "nvidia.com/dynamo-graph-deployment-name=$DGD" \
  -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.spec.schedulerName}{"|"}{.metadata.labels.kai\.scheduler/queue}{"|"}{.spec.nodeName}{"\n"}{end}')
total=${#POD_INFO[@]} on_kai=0 in_queue=0 placed=0
for l in "${POD_INFO[@]}"; do
  IFS='|' read -r _ sched q node <<<"$l"
  [[ "$sched" == kai-scheduler ]] && on_kai=$((on_kai+1))
  [[ "$q" == "$QUEUE" ]] && in_queue=$((in_queue+1))
  [[ -n "$node" ]] && placed=$((placed+1))
done
echo "pods: $total   schedulerName=kai-scheduler: $on_kai   kai.scheduler/queue=$QUEUE: $in_queue   placed on a node: $placed"

section "KAI's decisions (BindRequests and recent events for $PCS)"
kubectl get bindrequests.scheduling.run.ai -n "$NS" 2>/dev/null | grep -E "^NAME|$PCS-" | tail -10 || true
kubectl get events -n "$NS" --sort-by=.lastTimestamp \
  -o custom-columns='LAST:.lastTimestamp,KIND:.involvedObject.kind,OBJECT:.involvedObject.name,REASON:.reason,FROM:.source.component,MESSAGE:.message' 2>/dev/null \
  | grep -E "^LAST|[[:space:]]$PCS(-|[[:space:]])" | tail -12 | cut -c1-240 || true

if (( total > 0 && placed == 0 )); then
  section "Verdict"
  ok "Gang scheduling: KAI placed NONE of the $total pods (frontend included) because the gang minimum does not fit."
  echo "This is the all-or-nothing demo (e.g. DECODE_MIN_AVAILABLE > free GPUs). Details:"
  echo "  kubectl describe $PG_RES ${GANGS[0]:-<podgang>} -n $NS ;  kubectl logs -n $NS deploy/kai-scheduler-default | grep ${GANGS[0]:-$PCS}"
  exit 0
fi
(( placed < total )) && warn "$((total - placed)) pod(s) not placed yet: replicas above the gang minimum are scheduled best-effort, or capacity is short."

section "Request through the frontend $FRONTEND_URL (prefill -> NIXL -> decode)"
frontend_wait
echo "prefill pods: $(pods prefill | tr '\n' ' ')"
echo "decode pods:  $(pods decode | tr '\n' ' ')"
reply="$(chat "In one sentence: what does gang scheduling guarantee?" 48)" || reply=""
echo "reply: $reply"
line="$(chat_json "You are terse." "Name one GPU scheduler for Kubernetes." 16)" || line="<chat_json failed>"
echo "worker ids: $line"

section "Disaggregation evidence"
logs_grep "$(pods frontend | head -1)" 'Activating prefill router|Prefill router target activated' | tail -2 | cut -c1-240 || true
d="$(pods decode | head -1)"
[[ -n "$d" ]] && { logs_grep "$d" 'NIXL|nixl' | grep -iE 'instantiated|backend|agent' | head -3 | cut -c1-240 || true; }
[[ -n "$d" ]] && { pod_metrics "$d" 9090 '^vllm:nixl' | head -6 || true; }

section "Verdict"
fail=0
[[ "$on_kai" -eq "$total" ]] || { warn "$((total - on_kai))/$total pods not on kai-scheduler (is the kai-scheduler overlay on?)"; fail=1; }
[[ "$in_queue" -eq "$total" ]] || { warn "$((total - in_queue))/$total pods without kai.scheduler/queue=$QUEUE"; fail=1; }
(( ${#GANGS[@]} > 0 )) || { warn "no PodGang for $PCS"; fail=1; }
[[ "$PG_QUEUE" == "$QUEUE" ]] || { warn "KAI PodGroup queue is '${PG_QUEUE:-<none>}', expected '$QUEUE'"; fail=1; }
[[ -n "$reply" && "$reply" != "{"* ]] || die "no completion through the frontend (kubectl logs -n $NS $(pods frontend | head -1))"
if (( fail == 0 )); then
  ok "Grove + KAI: dgd/$DGD runs as PodCliqueSet $PCS, gang ${GANGS[*]} was placed by KAI from queue $QUEUE, and it serves requests."
else
  warn "The graph serves requests, but the Grove/KAI wiring above is incomplete."
fi
