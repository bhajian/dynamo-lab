#!/usr/bin/env bash
# Install the k3s server (control plane) on THIS machine and set up kubectl + helm.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"

need curl "Install curl first."

if systemctl is-active --quiet k3s 2>/dev/null; then
  ok "k3s server already running ($(k3s --version | head -1))"
else
  # Token: config > saved file > new random one.
  mkdir -p "$ROOT/.secrets"; chmod 700 "$ROOT/.secrets"
  if [[ -z "$K3S_TOKEN" ]]; then
    if [[ -s "$ROOT/.secrets/k3s-token" ]]; then
      K3S_TOKEN="$(cat "$ROOT/.secrets/k3s-token")"
    else
      K3S_TOKEN="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    fi
  fi
  printf '%s' "$K3S_TOKEN" > "$ROOT/.secrets/k3s-token"; chmod 600 "$ROOT/.secrets/k3s-token"

  args=(server $K3S_SERVER_ARGS)
  if [[ -n "$K3S_TLS_SAN" ]]; then
    IFS=',' read -ra sans <<< "$K3S_TLS_SAN"
    for s in "${sans[@]}"; do args+=(--tls-san "$s"); done
  fi

  log "Installing k3s $K3S_VERSION server: ${args[*]}"
  curl -sfL https://get.k3s.io | \
    $SUDO env INSTALL_K3S_VERSION="$K3S_VERSION" K3S_TOKEN="$K3S_TOKEN" sh -s - "${args[@]}"
fi

# kubeconfig for the current user
mkdir -p "$HOME/.kube"
$SUDO cp /etc/rancher/k3s/k3s.yaml "$HOME/.kube/config"
$SUDO chown "$(id -u):$(id -g)" "$HOME/.kube/config"
chmod 600 "$HOME/.kube/config"

log "Waiting for the node to become Ready"
for _ in $(seq 1 60); do
  kubectl get nodes 2>/dev/null | grep -q ' Ready ' && break
  sleep 2
done
kubectl wait --for=condition=Ready node --all --timeout=120s
kubectl get nodes -o wide

ensure_helm
ok "k3s server ready. Run k3s/print-join-cmd.sh to get the command for GPU nodes."
