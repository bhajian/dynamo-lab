#!/usr/bin/env bash
# One command: k3s server -> GPU Operator -> Dynamo platform. Takes ~3-5 min.
# Asks how worker nodes will connect (standard network or Tailscale) unless K3S_NETWORK is set.
# Non-interactive example: K3S_NETWORK=tailscale TS_AUTHKEY=tskey-auth-... ./up.sh
ROOT="$(cd "$(dirname "$0")" && pwd)"
source "$ROOT/lib/common.sh"
source "$ROOT/lib/network.sh"
start=$(date +%s)

# Ask all questions up front so the rest runs unattended.
if ! systemctl is-active --quiet k3s 2>/dev/null; then
  choose_network
fi

"$ROOT/k3s/install-server.sh"
"$ROOT/gpu-operator/install.sh"
"$ROOT/dynamo/install-platform.sh"

ok "Cluster up in $(( $(date +%s) - start ))s"
echo
"$ROOT/k3s/print-join-cmd.sh"
cat <<MSG

After the workers join:
  ./gpu-operator/verify.sh      # GPUs schedulable?
  ./dynamo/deploy-model.sh      # deploy $MODEL_NAME
  ./dynamo/test-inference.sh    # send a request
MSG
