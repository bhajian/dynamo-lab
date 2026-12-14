# Network-mode helpers shared by up.sh, install-server.sh, print-join-cmd.sh, uninstall.sh.
# Source after lib/common.sh.

NETWORK_MODE_FILE="$ROOT/.secrets/network-mode"
VPN_AUTH_FILE="$ROOT/.secrets/vpn-auth"

saved_network_mode() { [[ -s "$NETWORK_MODE_FILE" ]] && cat "$NETWORK_MODE_FILE" || echo standard; }

# Ask for the network mode (and Tailscale key) unless already given via env/config.
choose_network() {
  [[ "${NETWORK_CHOSEN:-}" == 1 ]] && return 0
  if [[ -z "$K3S_NETWORK" ]]; then
    if [[ -t 0 ]]; then
      echo
      echo "How will worker (GPU) nodes reach this control plane?"
      echo "  1) standard  - same network/VPC, ports 6443/tcp, 8472/udp, 10250/tcp open between nodes"
      echo "  2) tailscale - nodes anywhere with outbound internet only (no inbound ports needed)"
      read -r -p "Choose [1/2] (default 1): " c
      case "$c" in 2|tailscale) K3S_NETWORK=tailscale ;; *) K3S_NETWORK=standard ;; esac
    else
      K3S_NETWORK=standard
    fi
  fi
  [[ "$K3S_NETWORK" == standard || "$K3S_NETWORK" == tailscale ]] \
    || die "K3S_NETWORK must be 'standard' or 'tailscale' (got '$K3S_NETWORK')"

  if [[ "$K3S_NETWORK" == tailscale && -z "$TS_AUTHKEY" ]]; then
    if [[ -s "$VPN_AUTH_FILE" ]] && [[ -t 0 ]]; then
      read -r -p "Reuse the saved Tailscale auth key from .secrets/vpn-auth? [Y/n] " r
      if [[ "$r" != [nN] ]]; then NETWORK_CHOSEN=1; export K3S_NETWORK NETWORK_CHOSEN; return 0; fi
    elif [[ -s "$VPN_AUTH_FILE" ]]; then
      NETWORK_CHOSEN=1; export K3S_NETWORK NETWORK_CHOSEN; return 0
    fi
    [[ -t 0 ]] || die "K3S_NETWORK=tailscale needs TS_AUTHKEY when not running interactively"
    cat <<MSG

Tailscale setup (one time, in https://login.tailscale.com/admin):
  1. Settings -> Keys -> Generate auth key. Turn on "Reusable" (every node uses it).
  2. Access controls: let k3s pod routes in without manual approval:
       "autoApprovers": { "routes": { "10.42.0.0/16": ["autogroup:admin"] } }
MSG
    read -r -s -p "Paste your Tailscale auth key (tskey-auth-...): " TS_AUTHKEY; echo
    [[ "$TS_AUTHKEY" == tskey-* ]] || die "That does not look like a Tailscale auth key (expected tskey-...)"
    if [[ -z "$TS_CONTROL_URL" ]]; then
      read -r -p "Self-hosted control server URL (Headscale), blank for Tailscale: " TS_CONTROL_URL
    fi
  fi
  NETWORK_CHOSEN=1
  export K3S_NETWORK TS_AUTHKEY TS_CONTROL_URL NETWORK_CHOSEN
}

# Write .secrets/network-mode and, for tailscale, .secrets/vpn-auth.
save_network_config() {
  mkdir -p "$ROOT/.secrets"; chmod 700 "$ROOT/.secrets"
  echo "$K3S_NETWORK" > "$NETWORK_MODE_FILE"
  if [[ "$K3S_NETWORK" == tailscale && -n "$TS_AUTHKEY" ]]; then
    local v="name=tailscale,joinKey=$TS_AUTHKEY"
    [[ -n "$TS_CONTROL_URL" ]] && v+=",controlServerURL=$TS_CONTROL_URL"
    ( umask 077; printf '%s\n' "$v" > "$VPN_AUTH_FILE" )
  fi
}

ensure_tailscale() {
  if command -v tailscale >/dev/null 2>&1; then return; fi
  log "Installing Tailscale"
  curl -fsSL https://tailscale.com/install.sh | sh
}
