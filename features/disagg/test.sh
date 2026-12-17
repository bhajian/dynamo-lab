#!/usr/bin/env bash
# Disaggregation demo: every request is prefilled on a prefill worker and decoded on a decode worker; the prompt's
# KV cache moves between them over NIXL. Shows who served each request, the NIXL transfer evidence (decode log
# "KV Transfer metrics", vllm:nixl_* metrics), the active NIXL profile / UCX transport, and TTFT for a long prompt.
#   ./lab.sh test disagg [LONG_WORDS] [REQUESTS]
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
source "$ROOT/lib/common.sh"; source "$ROOT/lib/labtest.sh"
LONG_WORDS="${1:-4000}" REQUESTS="${2:-4}"

# field JSON KEY...: print the keys of a chat_json line, space-separated.
field() { "$PY" -I -c 'import json,sys; r=json.loads(sys.argv[1]); print(*(r.get(k) for k in sys.argv[2:]))' "$@"; }

section "Frontend $FRONTEND_URL (router mode $ROUTER_MODE, prefill x$PREFILL_REPLICAS, decode x$DECODE_REPLICAS, NIXL profile $NIXL_PROFILE)"
frontend_wait
FRONTEND="$(pods frontend | head -1)"
mapfile -t PREFILL < <(pods prefill)
mapfile -t DECODE < <(pods decode)
echo "frontend: $FRONTEND"
echo "prefill:  ${PREFILL[*]}"
echo "decode:   ${DECODE[*]}"
(( ${#PREFILL[@]} && ${#DECODE[@]} )) || die "need at least one prefill and one decode pod (kubectl get pods -n $NS)"

# Right after startup the frontend answers 503 "prefill routing ... is still activating" until its prefill router
# has found the prefill workers; retry until one request goes through.
section "Prefill router activation"
start=$(date +%s)
until chat_json "You are terse." "Say hi." 4 >/dev/null 2>&1; do
  (( $(date +%s) - start > 300 )) && die "no successful request in 300s; frontend log: kubectl logs -n $NS $FRONTEND -c main | tail"
  sleep 5
done
echo "first request served after $(( $(date +%s) - start ))s"
logs_grep "$FRONTEND" 'Activating prefill router|Prefill router target activated' | tail -2 | cut -c1-300

section "Who served each request ($REQUESTS requests, ~300-word prompts so the KV is pulled over NIXL)"
printf '%-4s %-22s %-22s %-8s %s\n' req prefill_worker decode_worker prompt ms
both=0; declare -A PW=() DW=()
for i in $(seq 1 "$REQUESTS"); do
  line="$(chat_json "[conversation $i $$] $(long_prompt "disagg-$i-$$" 300)" "Reply with one word." 8)" \
    || { warn "request $i failed"; continue; }
  read -r p d pt ms < <(field "$line" prefill_worker worker prompt_tokens ms)
  printf '%-4s %-22s %-22s %-8s %s\n' "$i" "$p" "$d" "$pt" "$ms"
  if [[ "$p" != None && "$d" != None ]]; then both=$((both+1)); PW["$p"]=1; DW["$d"]=1; fi
done
echo "requests with a prefill AND a decode worker: $both/$REQUESTS; distinct prefill workers: ${#PW[@]}, decode workers: ${#DW[@]}"

section "TTFT (streaming, time to first byte)"
short="$(ttft "Say hi." 16)"
lp="[ttft $$ $(date +%s)] $(long_prompt "ttft-$$-$(date +%s)" "$LONG_WORDS") Summarize the text above in one sentence."
cold="$(ttft "$lp" 16)"
info="$(chat_json "" "$lp" 16 2>/dev/null || echo '{}')"
warm="$(ttft "$lp" 16)"
read -r lpt cached < <(field "$info" prompt_tokens cached)
printf '%-34s %-10s %s\n' prompt ttft_s total_s
printf '%-34s %-10s %s\n' "short (a few tokens)" $short
printf '%-34s %-10s %s\n' "long, cold (~$lpt tokens)" $cold
printf '%-34s %-10s %s\n' "long, again (prefix cached)" $warm
echo "Cold long-prompt TTFT = prefill compute + NIXL transfer of ~$lpt tokens of KV (decode pulls it before the first token)."
echo "Again: prefill hits its prefix cache and decode already holds the blocks locally, so little or nothing is transferred."

section "NIXL transfer evidence: decode log 'KV Transfer metrics' (logged every ~10s while transfers happen)"
sleep 12
for d in "${DECODE[@]}"; do
  echo "--- $d"
  logs_grep "$d" 'KV Transfer metrics' 15m | tail -3 | sed 's/.*KV Transfer metrics/KV Transfer metrics/' | cut -c1-400
  logs_grep "$d" 'NIXL compatibility check passed' | tail -1 | sed -E 's/.*(NIXL compatibility)/\1/' | cut -c1-200
  # The "Engine 000: ..." stats line is long; keep only its External (NIXL-loaded) prefix hit rate.
  logs_grep "$d" 'External prefix cache hit rate' 15m | tail -1 | sed -E 's/.*(External prefix cache hit rate: [0-9.]+%).*/\1/'
done
for w in "${PREFILL[@]}" "${DECODE[@]}"; do
  echo "--- $w (NIXL setup)"
  logs_grep "$w" 'Backend UCX was instantiated|Registering KV_Caches|VLLM_NIXL_SIDE_CHANNEL_HOST' | tail -3 | cut -c1-220
done
errs=""
for w in "${PREFILL[@]}" "${DECODE[@]}"; do
  e="$(logs_grep "$w" 'NIXL transfer failure|Releasing expired KV blocks|compatibility hash mismatch' 15m | tail -3 | cut -c1-260)"
  [[ -z "$e" ]] || errs+="--- $w"$'\n'"$e"$'\n'
done
[[ -n "$errs" ]] && { warn "NIXL problems in the worker logs:"; echo "$errs"; }

section "NIXL metrics on the decode workers (port 9090; decode READs the KV, so it records the transfers)"
xfers=0; failed=0
printf '%-48s %-8s %-12s %-12s %s\n' pod xfers avg_xfer_ms avg_MB failed
for d in "${DECODE[@]}"; do
  m="$(pod_metrics "$d" 9090 '^vllm:nixl_')"
  read -r n tsum bsum bcnt f < <("$PY" -I -c '
import re, sys
tot = {}
for line in sys.stdin:
    m = re.match(r"^(vllm:nixl_[a-z_]+?)(\{.*\})?\s+(\S+)$", line.strip())
    if m:
        tot[m.group(1)] = tot.get(m.group(1), 0.0) + float(m.group(3))
g = lambda k: tot.get(k, 0.0)
print(int(g("vllm:nixl_xfer_time_seconds_count")), g("vllm:nixl_xfer_time_seconds_sum"),
      g("vllm:nixl_bytes_transferred_sum"), g("vllm:nixl_bytes_transferred_count"),
      int(g("vllm:nixl_num_failed_transfers_total") + g("vllm:nixl_num_failed_transfers")))' <<<"$m")
  avg_ms="$("$PY" -I -c 'import sys; n=float(sys.argv[1]); print(f"{float(sys.argv[2])/n*1000:.1f}" if n else "-")' "$n" "$tsum")"
  avg_mb="$("$PY" -I -c 'import sys; n=float(sys.argv[2]); print(f"{float(sys.argv[1])/n/1e6:.1f}" if n else "-")' "$bsum" "$bcnt")"
  printf '%-48s %-8s %-12s %-12s %s\n' "$d" "$n" "$avg_ms" "$avg_mb" "$f"
  xfers=$((xfers + n)); failed=$((failed + f))
done
(( xfers > 0 )) || echo "(no vllm:nixl_* transfers counted yet; full list: kubectl get --raw /api/v1/namespaces/$NS/pods/${DECODE[0]}:9090/proxy/metrics | grep nixl)"

section "NIXL transport"
echo "active profile (ConfigMap nixl-transport): $(kubectl get configmap nixl-transport -n "$NS" -o jsonpath="{.metadata.labels['dynamo-lab/nixl-profile']}" 2>/dev/null || echo none)"
kubectl get configmap nixl-transport -n "$NS" -o jsonpath='{.data}' 2>/dev/null; echo
echo "what ${DECODE[0]} loaded at start (pods read the profile only when they start):"
kubectl exec -n "$NS" "${DECODE[0]}" -c main -- sh -c 'env | grep -E "^(UCX_|NIXL_|VLLM_NIXL)" | sort' 2>/dev/null | sed 's/^/  /' || true
# What the running pod was started with (can differ from the current NIXL_PROFILE until ./lab.sh up disagg).
kbd="$(kubectl get pod -n "$NS" "${DECODE[0]}" -o jsonpath='{.spec.containers[?(@.name=="main")].args}' 2>/dev/null \
  | grep -oE 'kv_buffer_device[^a-z]+[a-z]+' | grep -oE '[a-z]+$' | head -1 || true)"
echo "kv_buffer_device in the running decode pod's KV transfer config: ${kbd:-unknown} (current profile gives $NIXL_KV_BUFFER_DEVICE)"
ucx_all="$(for w in "${DECODE[@]}" "${PREFILL[@]}"; do logs_grep "$w" '(intra|inter)-node|[|,] *(cuda_ipc|tcp|rc_mlx5|rc_verbs|dc_mlx5|ud_mlx5)/'; done)"
if [[ -n "$ucx_all" ]]; then
  echo "UCX protocol lines (UCX_PROTO_INFO=y), last 6:"; tail -6 <<<"$ucx_all" | cut -c1-220
  # Count transports over all protocol lines (before any cut); || true: no match must not end the script.
  transport="$(grep -oE 'cuda_ipc/[a-z0-9_]+|rc_mlx5/[a-z0-9_:]+|rc_verbs/[a-z0-9_:]+|dc_mlx5/[a-z0-9_:]+|tcp/[a-z0-9_.@-]+' <<<"$ucx_all" | sort | uniq -c | sort -rn | head -3 | awk '{print $2}' | paste -sd' ' - || true)"
  echo "UCX transport(s) used: ${transport:-see lines above}"
else
  echo "UCX did not log its transport. To see it: NIXL_DEBUG=true ./lab.sh up disagg (adds UCX_PROTO_INFO=y), rerun this test."
fi

section "Verdict"
(( both > 0 )) || die "no request reported both a prefill and a decode worker: disaggregation is not active (frontend log: 'Activating prefill router')"
echo "disaggregated requests: $both/$REQUESTS; NIXL transfers on decode: $xfers; failed: $failed; long-prompt TTFT cold/warm: ${cold%% *}s/${warm%% *}s"
if (( failed > 0 )) || [[ -n "$errs" ]]; then
  warn "requests were disaggregated but NIXL reported failures/expired leases (slow TCP? raise NIXL_KV_LEASE_S, check the profile)"
elif (( xfers > 0 )); then
  ok "prefill/decode disaggregation works: prefill on ${#PW[@]} worker(s), decode on ${#DW[@]}, $xfers KV transfers over NIXL ($NIXL_PROFILE profile)"
else
  warn "requests used prefill + decode workers but no vllm:nixl_* transfer was counted (see the decode log 'KV Transfer metrics')"
fi
