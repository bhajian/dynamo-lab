# Dynamo control plane (k3s + NVIDIA GPU Operator + NVIDIA Dynamo)

Brings up a test cluster in about 3–5 minutes:

- a **k3s server** on a CPU-only VM (the control plane; tested target is arm64 Graviton, 8 vCPU / 32 GB),
- the **NVIDIA GPU Operator**, which configures each GPU node as it joins,
- the **NVIDIA Dynamo platform** (operator, CRDs, NATS, etcd),

and then lets you join 2–4 GPU nodes and deploy a test model.

## Quick start

```bash
./up.sh                         # k3s server + GPU Operator + Dynamo platform; prints the GPU-node join command
# on each GPU node: run the printed command (or ./k3s/join-agent.sh)
./gpu-operator/verify.sh        # check GPUs are schedulable (runs a CUDA test pod)
./dynamo/deploy-model.sh        # deploy Qwen/Qwen3-0.6B with vLLM (aggregated)
./dynamo/test-inference.sh      # send an OpenAI-compatible chat request
./status.sh                     # nodes, GPUs, helm releases, Dynamo pods
./down.sh                       # delete the cluster on this machine
```

All versions and options are in [config.env](config.env). Override any of them per run, for example `DYNAMO_VERSION=1.8.0 ./up.sh`.

## Layout

| Path | What it does |
|---|---|
| `up.sh` / `down.sh` / `status.sh` | Run every step / tear down / show status |
| `config.env` | Pinned versions and options (k3s, GPU Operator, Dynamo, test model) |
| `k3s/install-server.sh` | Installs the k3s server, sets up `~/.kube/config`, installs helm |
| `k3s/print-join-cmd.sh` | Prints the one-liner that joins a GPU node as an agent |
| `k3s/join-agent.sh` | The same join step, run from this repo on a GPU node |
| `k3s/uninstall.sh` | Removes k3s (server or agent) from the current machine |
| `gpu-operator/install.sh` | Helm-installs the GPU Operator with the k3s containerd settings in `values-k3s.yaml` |
| `gpu-operator/verify.sh` | Shows GPUs per node and runs `test-gpu-pod.yaml` (CUDA vector-add) |
| `dynamo/install-platform.sh` | Helm-installs the `dynamo-platform` chart from NGC |
| `dynamo/deploy-model.sh` | Creates `hf-token-secret` and applies `manifests/vllm-agg.yaml` |
| `dynamo/test-inference.sh` | Port-forwards the frontend and sends a chat completion |
| `dynamo/delete-model.sh`, `dynamo/uninstall-platform.sh` | Cleanup |

## Pinned versions (as of 2026-12-14)

| Component | Version |
|---|---|
| k3s | `v1.37.3+k3s1` (Dynamo needs Kubernetes ≥ 1.30) |
| GPU Operator | `v26.7.3` |
| Dynamo platform and `vllm-runtime` image | `1.7.1` |

## GPU nodes

- **Driver:** `GPU_DRIVER_ENABLED=false` assumes the driver is already on the node, as on AWS Deep Learning AMIs. Set it to `true` if you want the operator to install the driver.
- **Ports:** open these in the security group between the server and the agents:
  - 6443/tcp (API server)
  - 8472/udp (flannel VXLAN)
  - 10250/tcp (kubelet)
  - 2379–2380/tcp, only if you add more server nodes
- **Architecture:** this server is **arm64**; GPU nodes are usually x86_64. The sample model manifest pins both frontend and worker to `nvidia.com/gpu.present=true` nodes so no serving pod lands on the control plane.
- **Multinode or disaggregated serving:** set `DYNAMO_INSTALL_GROVE_KAI=true`. Use EFA-capable instances plus the EFA device plugin for fast KV-cache transfer; without RDMA, Dynamo falls back to TCP, which is much slower.

## Notes and troubleshooting

- **Join token:** saved to `.secrets/k3s-token`, which git ignores. Run `up.sh` again with the same token and agents can rejoin.
- **Your own Dynamo Helm values:** put them in `dynamo/values.yaml`. git ignores that file and `install-platform.sh` picks it up.
- **etcd pod fails with "unrecognized containers":** rerun with `DYNAMO_ETCD_BITNAMI_LEGACY=true`.
- **GPU Operator toolkit pod fails, or GPUs never appear:** check the k3s containerd paths in `gpu-operator/values-k3s.yaml` against the GPU Operator docs for your k3s version.
- **`/opt/dlami/nvme` is ephemeral** (instance store). Don't keep cluster data or model caches there.
