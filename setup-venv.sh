#!/usr/bin/env bash
# Create ./.venv with pip and the tools in requirements-dev.txt.
#   ./setup-venv.sh            the repo's tools
#   ./setup-venv.sh notebook   also Jupyter and what notebooks/dynamo_features.ipynb needs
# The lab scripts use .venv/bin/python when it exists (for PyYAML validation of rendered manifests),
# and fall back to the system python3 otherwise.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

if [[ ! -x .venv/bin/pip ]]; then
  if python3 -c 'import ensurepip' 2>/dev/null; then
    python3 -m venv --upgrade-deps .venv 2>/dev/null || python3 -m venv .venv
  else
    # Ubuntu/Debian without the python3-venv package: create the venv without pip, then add pip with PyPA's
    # installer. No root needed.
    echo "python3 has no ensurepip; installing pip from https://bootstrap.pypa.io/get-pip.py"
    tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
    python3 -m venv --without-pip .venv
    curl -fsSL https://bootstrap.pypa.io/get-pip.py -o "$tmp/get-pip.py"
    .venv/bin/python -I "$tmp/get-pip.py" --quiet
  fi
fi
.venv/bin/python -m pip install --upgrade pip >/dev/null
.venv/bin/python -m pip install -r requirements-dev.txt
if [[ "${1:-}" == notebook ]]; then
  .venv/bin/python -m pip install -r notebooks/requirements.txt
  echo "Open the notebook: .venv/bin/jupyter lab notebooks/dynamo_features.ipynb  (or pick the .venv kernel in VS Code)"
fi
echo "Ready: $(.venv/bin/python --version), $(.venv/bin/pip --version | cut -d' ' -f1-2)"
echo "Activate with: source .venv/bin/activate"
