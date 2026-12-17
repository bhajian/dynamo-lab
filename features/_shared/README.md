# Shared template snippets

Features include these with `#@include ../_shared/<file>` (lib/render.py). An include is indented by the
directive's own indentation, so put the directive at the column where the snippet's keys belong.

| Snippet | Include at | Emits |
|---|---|---|
| `frontend.yaml` | a `components:` list item (`  #@include ../_shared/frontend.yaml` under `components:`) | the whole Frontend component: router mode `__ROUTER_MODE__`, NodePort label, placement, model cache |
| `pod-meta.yaml` | `podTemplate:` level | `metadata.labels` (part-of, plus the KAI queue when `LAB_SCHEDULER=kai-scheduler`) |
| `placement.yaml` | pod `spec:` level | `schedulerName` (KAI, optional) and the GPU `nodeSelector` |
| `worker-env.yaml` | container level, right after `args` | `workingDir`, `envFrom` (HF token + `nixl-transport`), `env:` with the cache/compile env. Add more env items right after the include. |
| `worker-resources.yaml` | container level, after the env items | `resources` (memory, GPUs, RDMA when `RDMA_ENABLED`), `securityContext`, `volumeMounts` (model cache). Add more mounts right after. |
| `pod-volumes.yaml` | pod `spec:` level, last | `volumes:` with the model cache. Add more volumes right after. |
| `nodeport.yaml` | top level, after `---` | Service `__FEATURE_DGD__-nodeport` on `__LAB_NODE_PORT__` |

Variables they use: `FEATURE_DGD RUNTIME_IMAGE ROUTER_MODE GPU_NODE_LABEL LAB_SCHEDULER KAI_QUEUE MODEL_CACHE_PVC
WORKER_MEMORY WORKER_GPUS WORKER_EPHEMERAL_STORAGE RDMA_ENABLED RDMA_RESOURCE RDMA_COUNT LAB_NODE_PORT`.
