#!/usr/bin/env bash
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/common.sh"
require_cluster
kubectl delete dgd "$DGD_NAME" -n "$DYNAMO_NAMESPACE" --ignore-not-found
ok "dgd/$DGD_NAME deleted"
