# kv-offload hooks (sourced by lab.sh): check the variant before applying; show the host tier in `status`.

pre_up() {
  case "$KV_OFFLOAD" in
    native|lmcache|none) ;;
    kvbm)
      # KVBM was removed in Dynamo 1.7.0: vllm-runtime 1.7.x has no kvbm wheel, so the worker cannot import
      # kvbm.vllm_integration.connector. Refuse the default image unless forced (to show the failure).
      if [[ "$RUNTIME_IMAGE" == "nvcr.io/nvidia/ai-dynamo/vllm-runtime:${DYNAMO_VERSION}" && "${LAB_FORCE:-false}" != true ]]; then
        die "KV_OFFLOAD=kvbm needs an image with the kvbm package (removed in Dynamo 1.7.0; not in $RUNTIME_IMAGE).
       Set RUNTIME_IMAGE to such an image, or LAB_FORCE=true to deploy anyway. Use KV_OFFLOAD=native (default) instead."
      fi ;;
    *) die "KV_OFFLOAD must be native, lmcache, kvbm or none (got '$KV_OFFLOAD')" ;;
  esac
  # native: the whole CPU tier is one region in /dev/shm (sharedMemorySize), checked by vLLM at startup.
  if [[ "$KV_OFFLOAD" == native && "$KV_CPU_GIB" =~ ^[0-9]+$ && "$WORKER_SHM" =~ ^([0-9]+)Gi$ ]] \
     && (( BASH_REMATCH[1] < KV_CPU_GIB + 1 )) && [[ "${LAB_FORCE:-false}" != true ]]; then
    die "WORKER_SHM=$WORKER_SHM is too small for KV_CPU_GIB=$KV_CPU_GIB (native keeps the host tier in /dev/shm).
       Set WORKER_SHM to at least $(( KV_CPU_GIB + 2 ))Gi and WORKER_MEMORY to at least $(( KV_CPU_GIB + 10 ))Gi."
  fi
  if [[ "$KV_OFFLOAD_DISK" == true && "$KV_OFFLOAD" != native ]]; then
    warn "KV_OFFLOAD_DISK=true only applies to KV_OFFLOAD=native; ignored for $KV_OFFLOAD."
  fi
  log "KV offload: $KV_OFFLOAD (GPU KV cache $KV_GPU_CACHE, host tier ${KV_CPU_GIB} GiB, /dev/shm $WORKER_SHM, disk tier $KV_OFFLOAD_DISK)"
}

status_hook() {
  local w
  w="$(kubectl get pods -n "$DYNAMO_NAMESPACE" -o name \
        -l "nvidia.com/dynamo-graph-deployment-name=$FEATURE_DGD,nvidia.com/dynamo-component-type=worker" | head -1)"
  [[ -n "$w" ]] || return 0
  echo "# $w: /dev/shm (native host tier) and offload log lines"
  kubectl exec -n "$DYNAMO_NAMESPACE" "$w" -c main -- df -h /dev/shm 2>/dev/null || true
  kubectl logs -n "$DYNAMO_NAMESPACE" "$w" -c main 2>/dev/null \
    | grep -E 'KV cache size:|Creating offloading spec|Created mmap file|Insufficient space|cudaHostRegister failed|External prefix cache hit rate' \
    | tail -5 | cut -c1-240 || true
}
