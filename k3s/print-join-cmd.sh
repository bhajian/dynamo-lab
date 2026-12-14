#!/usr/bin/env bash
# Print what to run on each worker (GPU) node so it joins this cluster as a k3s agent.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
source "$ROOT/lib/network.sh"

MODE="$(saved_network_mode)"
TOKEN="$($SUDO cat /var/lib/rancher/k3s/server/node-token)"

if [[ "$MODE" == tailscale ]]; then
  SERVER_IP="${SERVER_IP:-$(tailscale ip -4 2>/dev/null | head -1)}"
  [[ -n "$SERVER_IP" ]] || die "No Tailscale IP on this server. Check: tailscale status"
  VPN_AUTH="$(cat "$VPN_AUTH_FILE")"
else
  SERVER_IP="${SERVER_IP:-$(hostname -I | awk '{print $1}')}"
fi

cat <<MSG
================================================================================
 Run on EACH worker (GPU) node  (network mode: $MODE, server: $SERVER_IP)
================================================================================
# 0) Prerequisites: NVIDIA driver working, no swap, unique hostname
nvidia-smi
sudo swapoff -a && sudo sed -i '/\\sswap\\s/s/^/#/' /etc/fstab

MSG

if [[ "$MODE" == tailscale ]]; then
cat <<MSG
# 1) Install Tailscale (k3s brings it up with the key below; do not run 'tailscale up' yourself)
curl -fsSL https://tailscale.com/install.sh | sh

# 2) Save the Tailscale auth settings (contains your auth key: treat as a secret)
sudo install -d -m 700 /etc/rancher/k3s
echo '$VPN_AUTH' | sudo tee /etc/rancher/k3s/vpn-auth >/dev/null && sudo chmod 600 /etc/rancher/k3s/vpn-auth

# 3) Join (outbound internet only; no inbound ports needed)
curl -sfL https://get.k3s.io | sudo env INSTALL_K3S_VERSION='$K3S_VERSION' \\
  K3S_URL='https://$SERVER_IP:6443' K3S_TOKEN='$TOKEN' \\
  sh -s - agent --vpn-auth-file /etc/rancher/k3s/vpn-auth
MSG
else
cat <<MSG
# 1) Join (worker must reach $SERVER_IP:6443/tcp; nodes need 8472/udp and 10250/tcp open between them)
curl -sfL https://get.k3s.io | sudo env INSTALL_K3S_VERSION='$K3S_VERSION' \\
  K3S_URL='https://$SERVER_IP:6443' K3S_TOKEN='$TOKEN' sh -s - agent
MSG
fi

cat <<MSG

# Then, back on this server:
kubectl get nodes -o wide        # worker shows Ready
./gpu-operator/verify.sh         # GPUs schedulable
================================================================================
MSG
