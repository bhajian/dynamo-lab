#!/usr/bin/env bash
# Custom-kernels demo: prove the Triton RMSNorm plugin was loaded and actually ran inside the vLLM worker, that
# the model still answers correctly, and time prefill/decode. Run it once per variant to get an A/B:
#   ./lab.sh test custom-kernels [REQUESTS]                                           (KERNEL_PLUGIN=true)
#   KERNEL_PLUGIN=false ./lab.sh up custom-kernels && ./lab.sh test custom-kernels    (baseline; prints both)
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
source "$ROOT/lib/common.sh"; source "$ROOT/lib/labtest.sh"
REQUESTS="${1:-8}"
TAG='\[dynamo-lab-kernels\]'

section "Frontend $FRONTEND_URL"
frontend_wait
# Worker pods that are not terminating (after a KERNEL_PLUGIN flip the old pod may still be shutting down).
mapfile -t WORKERS < <(kubectl get pods -n "$NS" --no-headers \
  -l "nvidia.com/dynamo-graph-deployment-name=$FEATURE_DGD,nvidia.com/dynamo-component-type=worker" \
  -o custom-columns=NAME:.metadata.name,DEL:.metadata.deletionTimestamp | awk '$2=="<none>"{print $1}')
(( ${#WORKERS[@]} )) || die "no worker pods for $FEATURE_DGD"
W="${WORKERS[0]}"
# What is deployed decides the mode (this shell's KERNEL_PLUGIN may differ from what `up` applied).
if [[ -n "$(kubectl get pod -n "$NS" "$W" -o jsonpath='{.spec.volumes[?(@.name=="kernel-plugin")].name}')" ]]; then
  MODE=plugin
else
  MODE=baseline
fi
echo "worker pods: ${WORKERS[*]}   deployed variant: $MODE"

section "Plugin wiring in $W"
kubectl exec -n "$NS" "$W" -c main -- sh -c 'echo "PYTHONPATH=${PYTHONPATH:-<unset>}"; echo "VLLM_PLUGINS=${VLLM_PLUGINS:-<unset>}"; python3 -c "import importlib.metadata as m; print(\"vllm.general_plugins:\", sorted(e.name for e in m.entry_points(group=\"vllm.general_plugins\")))"' \
  || warn "kubectl exec failed"

section "Plugin log lines ($W)"
LINES="$(logs_grep "$W" "$TAG")"
if [[ -n "$LINES" ]]; then cut -c1-220 <<<"$LINES" | head -20; else echo "(none)"; fi
procs=$(grep -c 'registered OOT RMSNorm' <<<"$LINES" || true)
first=$(grep -c 'first call:.* OK' <<<"$LINES" || true)
if [[ "$MODE" == plugin ]]; then
  grep -qE 'FAILED|MISMATCH' <<<"$LINES" && die "the plugin reported a failure or a numerical mismatch (lines above)"
  (( procs > 0 )) || die "plugin not loaded: no 'registered OOT RMSNorm' line. Check the entry point list above and: kubectl describe pod -n $NS $W"
  (( first > 0 )) || die "plugin registered but the Triton kernel never ran (no 'first call' line)"
  echo "plugin registered in $procs vLLM process(es); kernel self-checks passed: $first (rms_norm, fused_add_rms_norm)"
else
  [[ -z "$LINES" ]] && echo "baseline: no plugin lines, vLLM's own RMSNorm path is used" \
                    || warn "baseline deployment but plugin lines found (an older container log?)"
fi

section "Compile caches on the persistent model cache (reused by the next pod)"
logs_grep "$W" "Using cache directory|Directly load|torch.compile and initial profiling|Dynamo bytecode transform time" | tail -4 | cut -c1-220
kubectl exec -n "$NS" "$W" -c main -- sh -c 'echo "TRITON_CACHE_DIR=$TRITON_CACHE_DIR: $(ls "$TRITON_CACHE_DIR" 2>/dev/null | wc -l) kernels, _rms_norm_fwd builds: $(find "$TRITON_CACHE_DIR" -name "_rms_norm_fwd*.json" 2>/dev/null | grep -v __grp__ | wc -l)"' \
  || true

section "Chat output (a broken norm kernel produces gibberish)"
a="$(chat 'What is the capital of France? Answer with one word. /no_think' 64)"
b="$(chat 'List the numbers from 1 to 10, separated by commas. /no_think' 96)"
printf 'Q1 capital of France -> %s\n' "$(tr '\n' ' ' <<<"$a" | cut -c1-160)"
printf 'Q2 count to ten      -> %s\n' "$(tr '\n' ' ' <<<"$b" | cut -c1-160)"
good=0
grep -qi paris <<<"$a" && good=$((good+1))
grep -qE '1, ?2, ?3, ?4, ?5' <<<"$b" && good=$((good+1))
(( good > 0 )) || die "both answers are wrong: output is not coherent"
(( good == 2 )) && echo "both answers correct" || warn "one answer was off (small model); check the text above"

section "Latency: $REQUESTS prefill requests (~2k-token prompts, unique) and $REQUESTS decode requests (256 tokens)"
bench() {  # bench PROMPT MAX_TOKENS -> "ttft_s total_s" (streaming; ignore_eos so every decode is 256 tokens)
  local body
  body="$("$PY" -I -c 'import json,sys; print(json.dumps({"model": sys.argv[1], "messages":[{"role":"user","content":sys.argv[2]}], "max_tokens": int(sys.argv[3]), "ignore_eos": True, "stream": True}))' \
    "$MODEL_NAME" "$1" "$2")"
  curl -sS -o /dev/null -w '%{time_starttransfer} %{time_total}\n' "$FRONTEND_URL/v1/chat/completions" \
    -H 'Content-Type: application/json' -d "$body"
}
bench "warm up" 8 >/dev/null
PREFILL=() DECODE=()
for i in $(seq 1 "$REQUESTS"); do
  read -r t _ < <(bench "[$RANDOM-$i] $(long_prompt "ck-$$-$i" 1500) Summarize in one sentence." 1)
  PREFILL+=("$t")
  read -r t tot < <(bench "Write a long story about a lighthouse keeper. ($i)" 256)
  DECODE+=("$("$PY" -I -c 'import sys; print((float(sys.argv[2]) - float(sys.argv[1])) / 255)' "$t" "$tot")")
done
read -r P D < <("$PY" -I -c '
import statistics, sys
n = int(sys.argv[1]); v = [float(x) for x in sys.argv[2:]]
print(f"{statistics.median(v[:n])*1000:.1f} {statistics.median(v[n:])*1000:.2f}")' "$REQUESTS" "${PREFILL[@]}" "${DECODE[@]}")
echo "$MODE: prefill TTFT median ${P} ms, decode median ${D} ms/token"
mkdir -p "$ROOT/.state"; echo "$P $D" > "$ROOT/.state/custom-kernels-$MODE"
logs_grep "$W" "$TAG triton .* calls=" | tail -2 | cut -c1-200

section "A/B (last result of each variant, saved in .state/)"
printf '%-10s %-20s %s\n' variant prefill_ttft_ms decode_ms_per_token
for m in baseline plugin; do
  [[ -f "$ROOT/.state/custom-kernels-$m" ]] && { read -r p d < "$ROOT/.state/custom-kernels-$m"; printf '%-10s %-20s %s\n' "$m" "$p" "$d"; }
done
other=$([[ "$MODE" == plugin ]] && echo baseline || echo plugin)
[[ -f "$ROOT/.state/custom-kernels-$other" ]] \
  || echo "For the comparison: KERNEL_PLUGIN=$([[ $other == plugin ]] && echo true || echo false) ./lab.sh up $FEATURE && ./lab.sh test $FEATURE"
echo "RMSNorm is a small share of a step; expect differences of a few percent (noise on a time-sliced GPU)."

section "Verdict"
if [[ "$MODE" == plugin ]]; then
  ok "Triton RMSNorm injected without an image rebuild: loaded in $procs vLLM process(es), ran in the worker with numerics matching vLLM, and the model answers coherently"
else
  ok "baseline (no plugin) serves correctly; compare with the plugin run above"
fi
