# Dynamo control plane (k3s + NVIDIA GPU Operator + NVIDIA Dynamo)

Brings up a test cluster in about 3–5 minutes:

- a **k3s server** on a CPU-only VM (the control plane; tested target is arm64 Graviton, 8 vCPU / 32 GB),
- the **NVIDIA GPU Operator**, which configures each GPU node as it joins,
- the **NVIDIA Dynamo platform** (the Dynamo operator and its CRDs; NATS and etcd are off by default in 1.7.x),
- the **KAI scheduler** (bundled with the platform chart): GPU-aware placement, queues and gang scheduling,

and then lets you join 2–4 GPU nodes and deploy a test model.

## Quick start

```bash
./up.sh                         # asks: standard or Tailscale networking; installs k3s server + GPU Operator + Dynamo
                                # then prints exactly what to run on each GPU node
# on each GPU node: run the printed commands (print them again any time with ./k3s/print-join-cmd.sh)
./gpu-operator/verify.sh        # check GPUs are schedulable (runs a CUDA test pod)
./dynamo/deploy-model.sh        # deploy Qwen/Qwen3-0.6B with vLLM (aggregated)
./dynamo/test-inference.sh      # send an OpenAI-compatible chat request
./dynamo/serve.sh               # serve Nemotron 3.5 Lightning 30B-A3B on one H200, exposed on NodePort 30080
./status.sh                     # nodes, GPUs, helm releases, Dynamo pods
./down.sh                       # delete the cluster on this machine
```

All versions and options are in [config.env](config.env). Override any of them per run, for example `DYNAMO_VERSION=1.8.0 ./up.sh`.

## Serve a model (exposed on a NodePort)

`./dynamo/serve.sh` deploys a model that fits on one H200 and publishes its OpenAI-compatible API on a **NodePort**, so you can call it from inside the VM (`http://localhost:<port>`) or from outside (`http://<node-ip>:<port>`).

```bash
./dynamo/serve.sh                          # default profile: nemotron-lightning, NodePort 30080
./dynamo/serve.sh test                     # GET /v1/models + a chat request through the NodePort
./dynamo/serve.sh url                      # print every URL the model answers on
./dynamo/serve.sh list                     # profiles
./dynamo/serve.sh qwen3-30b-a3b            # another profile (several can run at once, one GPU each)
./dynamo/serve.sh down nemotron-lightning  # remove it (the downloaded weights stay; `purge` deletes them)
```

| Profile | Model | Weights | NodePort |
|---|---|---|---|
| `nemotron-lightning` (default) | `nvidia/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-NVFP4` + MTP speculative decoding | ~25 GB | 30080 |
| `nemotron-lightning-bf16` | `nvidia/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-BF16` + MTP | ~66 GB | 30081 |
| `qwen3-30b-a3b` | `Qwen/Qwen3-30B-A3B-Instruct-2507` | ~61 GB | 30082 |
| `qwen3-0.6b` | `Qwen/Qwen3-0.6B` (smoke test) | ~1.5 GB | 30083 |

- **Why NVFP4 by default on H200:** it is what Dynamo's own H200 recipe for this model uses (`recipes/nemotron-3.5-lightning/vllm/agg-h200-mtp` in ai-dynamo/dynamo): on Hopper, vLLM runs NVFP4 with Marlin W4A16 kernels, which cuts the weight memory traffic of decode. The BF16 profile is there to compare against.
- **Tool calls and reasoning:** the Nemotron profiles turn on Dynamo's `nemotron_nano` tool-call and reasoning parsers, so the model's thinking comes back in `reasoning_content` and tool calls in `tool_calls`.
- **Persistent model cache on the node's local disk:** every model downloads into one Hugging Face cache at `MODEL_CACHE_DIR` (default `/var/lib/dynamo-lab/model-cache`) on the GPU node. It is exposed as a static `local` PersistentVolume with reclaim policy `Retain` and mounted through `pvc/model-cache` ([dynamo/manifests/model-cache.yaml](dynamo/manifests/model-cache.yaml)). Only the first start downloads; when a pod dies or you redeploy, the worker loads the weights from local NVMe. The cache is created on first use; set `MODEL_CACHE_DIR` / `MODEL_CACHE_NODE` in `config.env` before that to put it on another drive or node. On a multi-node cluster, pods that use it run on that node; for weights on every node, use shared (RWX) storage or Model Express.
- **KAI scheduling (optional):** `SERVE_SCHEDULER=kai-scheduler ./dynamo/serve.sh` places the frontend and workers with KAI (queue `dynamo`). Without it they use the default scheduler. Grove-managed deployments (`./lab.sh platform enable grove`) always use KAI.
- **Reaching it from outside the VM:** open the NodePort (30080 by default) in the VM's firewall or cloud security group. In Tailscale mode, use the node's Tailscale IP. Any node's IP works; k3s forwards the port to the frontend pod.
- **Change anything per run:** `SERVE_REPLICAS=2 SERVE_NODE_PORT=31000 SERVE_MAX_MODEL_LEN=131072 ./dynamo/serve.sh`. The variables are documented in [dynamo/models/_defaults.env](dynamo/models/_defaults.env); a profile is a short file in [dynamo/models/](dynamo/models/), and the manifests (PVC, DynamoGraphDeployment, NodePort Service) are one template, [dynamo/manifests/serve.yaml](dynamo/manifests/serve.yaml).
- **Add a model:** copy a profile in `dynamo/models/`, change `SERVE_NAME`, `SERVE_MODEL`, `SERVE_NODE_PORT` and the vLLM flags.

## Feature notebook

[notebooks/dynamo_features.ipynb](notebooks/dynamo_features.ipynb) tests every feature in `features/` against a baseline and plots the difference: KV-aware routing, disaggregated prefill/decode, KV offload, Model Express, custom kernels, Snapshot, and Grove + KAI. It does the job of `./lab.sh up/test/down` in Python, from the same manifests.

```bash
./setup-venv.sh notebook                                  # once: .venv with Jupyter
.venv/bin/jupyter lab notebooks/dynamo_features.ipynb     # or open it in VS Code with the .venv kernel
```

Two options in the Setup cell are off by default: `stop_served_models` (takes served models offline, because four sections need two free GPUs) and `allow_platform_changes` (Snapshot and Grove upgrade the platform's Helm release). The code behind the cells is in [notebooks/dynamolab/](notebooks/dynamolab/). Sections that cannot run are skipped with the reason.

## Networking: standard vs Tailscale

`up.sh` asks which mode to use. You can also set it ahead of time, for example `K3S_NETWORK=tailscale TS_AUTHKEY=tskey-auth-... ./up.sh`.

| Mode | When to use it | Ports |
|---|---|---|
| `standard` | All nodes on one network (same VPC or LAN) | Between nodes: 6443/tcp (API), 8472/udp (VXLAN), 10250/tcp (kubelet) |
| `tailscale` | Nodes in different places, behind NAT, or with outbound internet only | **No inbound ports** on any node; only outbound 443/tcp (+ 41641/udp for direct connections) |

**Tailscale setup (one time, in the [Tailscale admin console](https://login.tailscale.com/admin)):**
1. Settings → Keys → **Generate auth key**, with **Reusable** turned on. `up.sh` asks for it and saves it to `.secrets/vpn-auth`, which git ignores.
2. So k3s's pod routes don't need manual approval, add this to Access controls:
   `"autoApprovers": { "routes": { "10.42.0.0/16": ["autogroup:admin"] } }`

For a self-hosted Headscale server, give its URL when asked (or set `TS_CONTROL_URL`).

You can't switch the mode on a running cluster: run `./down.sh`, then `./up.sh`. `down.sh` also logs this machine out of Tailscale.

## Layout

| Path | What it does |
|---|---|
| `up.sh` / `down.sh` / `status.sh` | Run every step / tear down / show status |
| `config.env` | Pinned versions and options (k3s, GPU Operator, Dynamo, test model) |
| `k3s/install-server.sh` | Installs the k3s server (standard or Tailscale), sets up `~/.kube/config`, installs helm |
| `lib/network.sh` | The network-mode prompt and Tailscale helpers |
| `k3s/print-join-cmd.sh` | Prints the commands to run on each GPU node, for the cluster's network mode |
| `k3s/join-agent.sh` | The same join step, run from this repo on a GPU node |
| `k3s/uninstall.sh` | Removes k3s (server or agent) from the current machine |
| `gpu-operator/install.sh` | Helm-installs the GPU Operator with the k3s containerd settings in `values-k3s.yaml` |
| `gpu-operator/verify.sh` | Shows GPUs per node and runs `test-gpu-pod.yaml` (CUDA vector-add) |
| `dynamo/install-platform.sh` | Helm-installs the `dynamo-platform` chart from NGC |
| `dynamo/deploy-model.sh` | Creates `hf-token-secret` and applies `manifests/vllm-agg.yaml` |
| `dynamo/test-inference.sh` | Port-forwards the frontend and sends a chat completion |
| `dynamo/serve.sh` | Serves a model profile from `dynamo/models/` and exposes it on a NodePort ([details](#serve-a-model-exposed-on-a-nodeport)) |
| `dynamo/manifests/serve.yaml` | Template for `serve.sh`: DynamoGraphDeployment + NodePort Service |
| `dynamo/manifests/model-cache.yaml` | Persistent node-local model cache: init Job, StorageClass, `local` PV (Retain), `model-cache` PVC |
| `dynamo/platform/` | Helm values for the platform chart: `base.yaml` plus overlays (`kai-scheduler` on by default, `grove`, ...) |
| `lib/render.py` | Fills `__PLACEHOLDERS__` and `#@if` blocks in the YAML templates from `config.env` and profiles |
| `dynamo/delete-model.sh`, `dynamo/uninstall-platform.sh` | Cleanup |

## Pinned versions (as of 2026-12-14)

| Component | Version |
|---|---|
| k3s | `v1.37.3+k3s1` (Dynamo needs Kubernetes ≥ 1.30) |
| GPU Operator | `v26.7.3` |
| Dynamo platform and `vllm-runtime` image | `1.7.1` |
| KAI scheduler / Grove (bundled subcharts of the platform chart) | `v0.17.0` / `v0.2.0-beta1` |

## GPU nodes

- **Driver:** `GPU_DRIVER_ENABLED=false` assumes the driver is already on the node, as on AWS Deep Learning AMIs. Set it to `true` if you want the operator to install the driver.
- **Ports (standard mode only):** open these between the server and the agents:
  - 6443/tcp (API server)
  - 8472/udp (flannel VXLAN)
  - 10250/tcp (kubelet)
  - 2379–2380/tcp, only if you add more server nodes
- **Architecture:** this server is **arm64**; GPU nodes are usually x86_64. The sample model manifest pins both frontend and worker to `nvidia.com/gpu.present=true` nodes so no serving pod lands on the control plane.
- **Scheduling:** the KAI scheduler is installed with the platform (overlay `kai-scheduler`; queues `dynamo-default` and `dynamo`). For multinode serving also install Grove: `./lab.sh platform enable grove` (or `DYNAMO_INSTALL_GROVE_KAI=true`). Once Grove is on, every new DGD runs as a Grove PodCliqueSet whose pods KAI places.
- **Multinode or disaggregated serving:** Use EFA-capable instances plus the EFA device plugin for fast KV-cache transfer; without RDMA, Dynamo falls back to TCP, which is much slower.

## Notes and troubleshooting

- **Secrets:** the join token (`.secrets/k3s-token`) and the Tailscale key (`.secrets/vpn-auth`) are git-ignored. `down.sh` keeps them, so the next `up.sh` reuses them.
- **Your own Dynamo Helm values:** put them in `dynamo/values.yaml`. git ignores that file and `install-platform.sh` picks it up.
- **etcd pod fails with "unrecognized containers":** rerun with `DYNAMO_ETCD_BITNAMI_LEGACY=true`.
- **GPU Operator toolkit pod fails, or GPUs never appear:** check the k3s containerd paths in `gpu-operator/values-k3s.yaml` against the GPU Operator docs for your k3s version.
- **`/opt/dlami/nvme` is ephemeral** (instance store). Don't keep cluster data or model caches there.
