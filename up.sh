#!/usr/bin/env bash
# One command: k3s server -> GPU Operator -> Dynamo platform. Takes ~3-5 min on this VM.
# GPU nodes can join before or after (see k3s/print-join-cmd.sh).
ROOT="$(cd "$(dirname "$0")" && pwd)"
source "$ROOT/lib/common.sh"
start=$(date +%s)

"$ROOT/k3s/install-server.sh"
"$ROOT/gpu-operator/install.sh"
"$ROOT/dynamo/install-platform.sh"

ok "Cluster up in $(( $(date +%s) - start ))s"
echo
"$ROOT/k3s/print-join-cmd.sh"
cat <<MSG

Next steps:
  1. Run the command above on each GPU node.
  2. ./gpu-operator/verify.sh      # GPUs schedulable?
  3. ./dynamo/deploy-model.sh      # deploy $MODEL_NAME
  4. ./dynamo/test-inference.sh    # send a request
MSG
