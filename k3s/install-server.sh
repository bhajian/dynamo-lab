#!/usr/bin/env bash
# Install the k3s server (control plane) on THIS machine and set up kubectl + helm.
# Network mode comes from K3S_NETWORK (standard|tailscale); asked interactively if unset.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
source "$ROOT/lib/network.sh"

need curl "Install curl first."

if systemctl is-active --quiet k3s 2>/dev/null; then
  ok "k3s server already running ($(k3s --version | head -1)), network: $(saved_network_mode)"
else
  choose_network
  save_network_config

  # Token: config > saved file > new random one.
  if [[ -z "$K3S_TOKEN" ]]; then
    if [[ -s "$ROOT/.secrets/k3s-token" ]]; then
      K3S_TOKEN="$(cat "$ROOT/.secrets/k3s-token")"
    else
      K3S_TOKEN="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    fi
  fi
  ( umask 077; printf '%s' "$K3S_TOKEN" > "$ROOT/.secrets/k3s-token" )

  # shellcheck disable=SC2206
  args=(server $K3S_SERVER_ARGS)
  if [[ -n "$K3S_TLS_SAN" ]]; then
    IFS=',' read -ra sans <<< "$K3S_TLS_SAN"
    for s in "${sans[@]}"; do args+=(--tls-san "$s"); done
  fi

  if [[ "$K3S_NETWORK" == tailscale ]]; then
    ensure_tailscale
    # k3s reads this file as root and runs `tailscale up` itself; the node IP becomes its Tailscale IP.
    $SUDO install -d -m 700 /etc/rancher/k3s
    $SUDO install -m 600 "$VPN_AUTH_FILE" /etc/rancher/k3s/vpn-auth
    args+=(--vpn-auth-file /etc/rancher/k3s/vpn-auth)
  fi

  log "Installing k3s $K3S_VERSION server (network: $K3S_NETWORK)"
  curl -sfL https://get.k3s.io | \
    $SUDO env INSTALL_K3S_VERSION="$K3S_VERSION" K3S_TOKEN="$K3S_TOKEN" sh -s - "${args[@]}"
fi

# kubeconfig for the current user
mkdir -p "$HOME/.kube"
$SUDO cp /etc/rancher/k3s/k3s.yaml "$HOME/.kube/config"
$SUDO chown "$(id -u):$(id -g)" "$HOME/.kube/config"
chmod 600 "$HOME/.kube/config"

log "Waiting for the node to become Ready"
for _ in $(seq 1 90); do
  kubectl get nodes 2>/dev/null | grep -q ' Ready ' && break
  sleep 2
done
kubectl wait --for=condition=Ready node --all --timeout=120s
kubectl get nodes -o wide

ensure_helm
ok "k3s server ready. Run k3s/print-join-cmd.sh to get the command for GPU nodes."
