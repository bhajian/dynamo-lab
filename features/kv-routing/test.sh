#!/usr/bin/env bash
# KV-routing demo: requests that share a long prefix should land on the same worker and hit its prefix cache.
#   ./lab.sh test kv-routing [PREFIXES] [QUESTIONS]
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
source "$ROOT/lib/common.sh"; source "$ROOT/lib/labtest.sh"
PREFIXES="${1:-4}" QUESTIONS="${2:-4}"

section "Frontend $FRONTEND_URL (router mode: $ROUTER_MODE, workers: $WORKER_REPLICAS)"
frontend_wait
mapfile -t WORKERS < <(pods worker)
echo "worker pods: ${WORKERS[*]}"

section "Shared-prefix requests: $PREFIXES prefixes x $QUESTIONS questions (each prefix ~2k tokens)"
printf '%-8s %-4s %-22s %-8s %-8s %s\n' prefix q worker cached prompt ms
declare -A SEEN=()
for p in $(seq 1 "$PREFIXES"); do
  sys="[document $p] $(long_prompt "doc-$p" 1500)"
  for q in $(seq 1 "$QUESTIONS"); do
    line="$(chat_json "$sys" "Question $q: reply with one word." 8)"
    read -r w c pt ms < <("$PY" -I -c 'import json,sys; r=json.loads(sys.argv[1]); print(r["worker"], r["cached"], r["prompt_tokens"], r["ms"])' "$line")
    printf '%-8s %-4s %-22s %-8s %-8s %s\n' "$p" "$q" "$w" "$c" "$pt" "$ms"
    SEEN["$p"]+="$w "
  done
done

section "Verdict"
sticky=0
for p in "${!SEEN[@]}"; do
  n=$(tr ' ' '\n' <<<"${SEEN[$p]}" | sed '/^$/d' | sort -u | wc -l)
  (( n == 1 )) && sticky=$((sticky+1))
done
distinct=$(printf '%s\n' "${SEEN[@]}" | tr ' ' '\n' | sed '/^$/d' | sort -u | wc -l)
echo "prefixes that stayed on one worker: $sticky/$PREFIXES; workers used overall: $distinct"
if [[ "$ROUTER_MODE" == kv ]]; then
  (( sticky == PREFIXES )) && ok "KV routing: every prefix stuck to one worker (its cached blocks were reused)" \
                           || warn "some prefixes moved between workers (load balancing can override overlap under load)"
else
  echo "Router mode $ROUTER_MODE ignores the cache: expect prefixes to spread over workers and fewer cached tokens."
fi

section "Frontend router metrics ($FRONTEND_URL/metrics)"
curl -s "$FRONTEND_URL/metrics" | grep -E '^dynamo_(component_router_(kv_selected_cached_prefix_tokens_total|input_sequence_tokens_sum|requests_total|kv_event_source_mismatch_workers)|frontend_router_workers)' || true

section "Worker prefix-cache hits (vLLM counters, per worker)"
for w in "${WORKERS[@]}"; do
  printf '%s  queries=%s hits=%s\n' "$w" "$(metric_sum "$w" 9090 '^vllm:prefix_cache_queries_total')" "$(metric_sum "$w" 9090 '^vllm:prefix_cache_hits_total')"
done

section "Routing decisions in the frontend log (last 5)"
logs_grep "$(pods frontend | head -1)" 'Selected worker' 10m | tail -5 \
  | sed -E 's/.*Selected worker .*(worker_id=[0-9]+).*(logit=[^ ]+).*/  \1 \2/' || true
