#!/usr/bin/env bash
# Tear down everything on this server. GPU nodes: run ./k3s/uninstall.sh on each one too.
ROOT="$(cd "$(dirname "$0")" && pwd)"
source "$ROOT/lib/common.sh"
read -r -p "This deletes the whole k3s cluster on this machine. Continue? [y/N] " a
[[ "$a" == [yY] ]] || exit 1
"$ROOT/k3s/uninstall.sh"
