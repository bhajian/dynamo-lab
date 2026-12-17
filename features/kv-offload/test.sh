#!/usr/bin/env bash
# KV offload demo: prompt A, then enough other long prompts to evict A from the (small) GPU KV cache, then A again.
# With offload the repeat of A reloads its KV from host memory: cached_tokens ~ prompt length and vLLM counts the
# tokens as source="external_kv_transfer". With KV_OFFLOAD=none the repeat is recomputed (cached_tokens ~ 0).
#   ./lab.sh test kv-offload [FILL_PROMPTS] [WORDS_PER_PROMPT]     (or FILL_PROMPTS=.. WORDS_PER_PROMPT=.. env)
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
source "$ROOT/lib/common.sh"; source "$ROOT/lib/labtest.sh"
FILL="${1:-${FILL_PROMPTS:-8}}" WORDS="${2:-${WORDS_PER_PROMPT:-3000}}"
RUN="$(date +%s)"   # fresh prompts on every run, so earlier runs' cached blocks do not count

# The variant that is actually deployed (DGD label), so `./lab.sh test` without KV_OFFLOAD=... judges it right.
DEPLOYED="$(kubectl get dgd "$FEATURE_DGD" -n "$NS" -o jsonpath='{.metadata.labels.dynamo-lab/kv-offload}' 2>/dev/null || true)"
if [[ -n "$DEPLOYED" && "$DEPLOYED" != "$KV_OFFLOAD" ]]; then
  warn "KV_OFFLOAD=$KV_OFFLOAD here, but the deployed DGD runs KV_OFFLOAD=$DEPLOYED; testing $DEPLOYED."
  KV_OFFLOAD="$DEPLOYED"
fi
DISK_DEPLOYED="$(kubectl get dgd "$FEATURE_DGD" -n "$NS" -o jsonpath='{.metadata.labels.dynamo-lab/kv-offload-disk}' 2>/dev/null || true)"
[[ -n "$DISK_DEPLOYED" ]] && KV_OFFLOAD_DISK="$DISK_DEPLOYED"

section "Frontend $FRONTEND_URL (KV_OFFLOAD=$KV_OFFLOAD, GPU KV $KV_GPU_CACHE, host tier ${KV_CPU_GIB} GiB, disk tier $KV_OFFLOAD_DISK)"
frontend_wait
mapfile -t WORKERS < <(pods worker)
W="${WORKERS[0]:-}"
[[ -n "$W" ]] || die "no worker pod for $FEATURE_DGD"
echo "worker pods: ${WORKERS[*]} (request counters below are summed over all of them)"

section "Worker setup (log)"
case "$KV_OFFLOAD" in
  native)  RX='Creating offloading spec|mmap file|Insufficient space|cudaHostRegister failed|must be a multiple' ;;
  lmcache) RX='Initializing.*LMCache|LMCache.*(config|Config)|local_cpu|No LMCache configuration' ;;
  kvbm)    RX='kvbm|KVBM' ;;
  *)       RX='Creating offloading spec' ;;
esac
logs_grep "$W" "KV cache size:|reserved .* memory for KV Cache|$RX" | cut -c1-240 | sed -n '1,12p'
GPU_TOKENS="$(logs_grep "$W" 'KV cache size: [0-9,]+ tokens' | sed -n 1p | sed -E 's/.*KV cache size: ([0-9,]+) tokens.*/\1/' | tr -d ,)"
echo "GPU KV cache: ${GPU_TOKENS:-unknown} tokens"

# snap: "external_kv_transfer local_cache_hit local_compute load_bytes store_bytes" (cumulative counters, all workers).
snap() {
  local m="" s w
  for w in "${WORKERS[@]}"; do
    m+="$(pod_metrics "$w" 9090 '^vllm:(prompt_tokens_by_source|kv_offload_(load|store)_bytes)_total')"$'\n'
  done
  for s in 'source="external_kv_transfer"' 'source="local_cache_hit"' 'source="local_compute"' \
           '^vllm:kv_offload_load_bytes' '^vllm:kv_offload_store_bytes'; do
    { grep -E "$s" <<<"$m" || true; } | awk '{s+=$NF} END {printf "%.0f ", s+0}'
  done
  echo
}

# ask LABEL SEED: one request (max_tokens=1, so latency ~ TTFT); prints a row; sets R_* for the verdict.
ask() {
  local b a line
  read -ra b < <(snap)
  line="$(chat_json "[$2] $(long_prompt "$2" "$WORDS")" "Reply with one word." 1 2>&1)" || true
  read -r R_PROMPT R_CACHED R_MS < <("$PY" -I -c 'import json,sys; r=json.loads(sys.argv[1]); print(r["prompt_tokens"] or 0, r["cached"] or 0, r["ms"])' "$line" 2>/dev/null) \
    || die "request '$1' failed (prompt longer than MAX_MODEL_LEN=$MAX_MODEL_LEN? lower WORDS): ${line:0:300}"
  sleep 2   # let the worker publish its counters
  read -ra a < <(snap)
  R_EXT=$(( a[0]-b[0] )) R_LOC=$(( a[1]-b[1] )) R_CMP=$(( a[2]-b[2] ))
  printf '%-26s %7s %7s %8s | %9s %9s %9s %9s %9s\n' "$1" "$R_PROMPT" "$R_CACHED" "$R_MS" "$R_CMP" "$R_LOC" "$R_EXT" \
    "$(( (a[3]-b[3]) >> 20 ))" "$(( (a[4]-b[4]) >> 20 ))"
}

section "Requests: A, A again, $FILL other prompts (~$WORDS words each), A after eviction, B (new, cold control)"
printf '%-26s %7s %7s %8s | %9s %9s %9s %9s %9s\n' request prompt cached ms computed gpu_hit host_hit load_MB store_MB
# Seeds start with the distinct part: Qwen tokenizes digits one by one, so a shared "kvo-<timestamp>-" lead would
# fill the first 16-token block identically in every prompt and show up as a spurious GPU hit.
ask "warm-up" "warmup-kvo-$RUN"
ask "A first (cold)" "A-kvo-$RUN";                A1_MS=$R_MS PROMPT=$R_PROMPT
ask "A again (GPU prefix cache)" "A-kvo-$RUN";    A2_MS=$R_MS A2_LOC=$R_LOC
for i in $(seq 1 "$FILL"); do ask "fill $i" "fill$i-kvo-$RUN"; done
ask "A after eviction" "A-kvo-$RUN";              A3_MS=$R_MS A3_CACHED=$R_CACHED A3_EXT=$R_EXT A3_LOC=$R_LOC A3_CMP=$R_CMP
ask "B new (cold control)" "B-kvo-$RUN";          B_MS=$R_MS
echo "columns: computed/gpu_hit/host_hit = prompt tokens by source (vllm:prompt_tokens_by_source_total deltas);"
echo "         load_MB/store_MB = CPU->GPU / GPU->CPU bytes (vllm:kv_offload_*_bytes_total deltas, native only)"
if [[ -n "$GPU_TOKENS" ]] && (( FILL * PROMPT <= GPU_TOKENS )); then
  warn "fill = $FILL x $PROMPT tokens does not exceed the GPU KV cache ($GPU_TOKENS tokens): A may still be on the GPU. Raise FILL_PROMPTS."
fi

section "Offload evidence (worker $W)"
pod_metrics "$W" 9090 '^vllm:(kv_offload_(load|store)_bytes_total|kv_offload_cpu_cache_usage_perc|kv_offload_allocation_failure_total|kv_offload_config_info|external_prefix_cache_(queries|hits)_total|prompt_tokens_by_source_total|prompt_tokens_cached_by_source_total|prefix_cache_hits_total)' | cut -c1-260
case "$KV_OFFLOAD" in
  native)
    [[ "$KV_OFFLOAD_DISK" == true ]] && { pod_metrics "$W" 9090 '^vllm:kv_offload_tiering_(read|write)_bytes' | cut -c1-200
      kubectl exec -n "$NS" "$W" -c main -- du -sh /kvcache 2>/dev/null || true; }
    kubectl exec -n "$NS" "$W" -c main -- df -h /dev/shm 2>/dev/null || true ;;
  lmcache) pod_metrics "$W" 9090 '^lmcache:' | { grep -iE 'hit|retriev|stor|local_cpu' || true; } | sed -n '1,20p' | cut -c1-200 ;;
  kvbm)    pod_metrics "$W" 6880 '^kvbm_' | sed -n '1,30p' ;;
esac
echo "# worker stats log (vLLM logs these every few seconds):"
logs_grep "$W" 'External prefix cache hit rate|KV Transfer metrics' 15m | tail -3 | cut -c1-300
echo "# router KV events (frontend):"
curl -s "$FRONTEND_URL/metrics" | grep -E '^dynamo_.*kv_cache_events_applied' | sed -n '1,6p' || true

section "Verdict"
echo "latency (max_tokens=1, ~TTFT):  A cold ${A1_MS} ms | A from GPU ${A2_MS} ms | A after eviction ${A3_MS} ms | B cold ${B_MS} ms"
echo "A after eviction: prompt $PROMPT tokens, cached $A3_CACHED (from host memory: $A3_EXT, from GPU: $A3_LOC, recomputed: $A3_CMP)"
if [[ "$KV_OFFLOAD" == none ]]; then
  if (( A3_CACHED * 4 < PROMPT )); then
    ok "Control run: A was evicted from the GPU cache and recomputed (cached $A3_CACHED). Compare: KV_OFFLOAD=native ./lab.sh up kv-offload"
  else
    warn "A was still (partly) cached on the GPU ($A3_CACHED tokens): raise FILL_PROMPTS or lower KV_GPU_CACHE"
  fi
elif (( A3_EXT > 0 )); then
  ok "A's KV came back from host memory ($KV_OFFLOAD): $A3_EXT of $PROMPT prompt tokens loaded, not recomputed; ${A3_MS} ms vs ${B_MS} ms for a cold prompt of the same size"
  (( A3_LOC > KV_BLOCK_SIZE )) && warn "$A3_LOC tokens were still on the GPU (partial eviction); raise FILL_PROMPTS for a clean demo"
  (( A2_LOC == 0 )) && warn "the immediate repeat of A had no GPU prefix hit (unexpected; is prefix caching on?)"
elif (( A3_CACHED * 2 >= PROMPT )) && (( A3_LOC > 0 )); then
  warn "A was served from the GPU prefix cache, not from host memory: it was not evicted. Raise FILL_PROMPTS or lower KV_GPU_CACHE."
elif (( A3_CACHED * 2 >= PROMPT )); then
  warn "A was cached ($A3_CACHED tokens) but the vLLM token-source counters are missing, so the tier is unproven; check the metrics above"
else
  die "no offload hit: A after eviction had cached_tokens=$A3_CACHED. Check the worker log: kubectl logs -n $NS $W -c main | grep -iE 'offload|lmcache|kvbm|error'"
fi
[[ "$KV_OFFLOAD" != none ]] && echo "Control run without offload: KV_OFFLOAD=none ./lab.sh up kv-offload && KV_OFFLOAD=none ./lab.sh test kv-offload"
exit 0
