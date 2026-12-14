#!/usr/bin/env bash
# Port-forward the Dynamo frontend and send an OpenAI-compatible chat request.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
require_cluster

PORT="${PORT:-8000}"
kubectl port-forward -n "$DYNAMO_NAMESPACE" "service/${DGD_NAME}-frontend" "$PORT:8000" >/dev/null 2>&1 &
PF=$!; trap 'kill $PF 2>/dev/null' EXIT

for _ in $(seq 1 60); do curl -sf "http://localhost:$PORT/health" >/dev/null && break; sleep 2; done
curl -sf "http://localhost:$PORT/health" >/dev/null || die "Frontend not healthy on port $PORT"

curl -sS "http://localhost:$PORT/v1/chat/completions" -H 'Content-Type: application/json' -d "{
  \"model\": \"$MODEL_NAME\",
  \"messages\": [{\"role\": \"user\", \"content\": \"What is NVIDIA Dynamo? Answer in one sentence.\"}],
  \"max_tokens\": 100
}" | python3 -m json.tool
