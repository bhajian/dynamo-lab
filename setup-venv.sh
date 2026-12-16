#!/usr/bin/env bash
# Create ./.venv with pip and the tools in requirements-dev.txt.
# The lab scripts use .venv/bin/python when it exists (for PyYAML validation of rendered manifests),
# and fall back to the system python3 otherwise.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

if ! python3 -c 'import ensurepip' 2>/dev/null; then
  cat >&2 <<MSG
This python3 has no ensurepip/venv support. Install it first, then rerun ./setup-venv.sh:
  Ubuntu/Debian:  sudo apt-get install -y python3-venv python3-pip
  RHEL/Amazon:    sudo dnf install -y python3-pip
MSG
  # A venv created earlier without pip is upgraded in place once ensurepip exists.
  exit 1
fi

if [[ ! -x .venv/bin/pip ]]; then
  python3 -m venv --upgrade-deps .venv 2>/dev/null || python3 -m venv .venv
fi
.venv/bin/python -m pip install --upgrade pip >/dev/null
.venv/bin/python -m pip install -r requirements-dev.txt
echo "Ready: $(.venv/bin/python --version), $(.venv/bin/pip --version | cut -d' ' -f1-2)"
echo "Activate with: source .venv/bin/activate"
