# Dynamo control plane (k3s + NVIDIA GPU Operator + NVIDIA Dynamo)

Brings up a test cluster in about 3–5 minutes:

- a **k3s server** on a CPU-only VM (the control plane; tested target is arm64 Graviton, 8 vCPU / 32 GB),
- the **NVIDIA GPU Operator**, which configures each GPU node as it joins,
- the **NVIDIA Dynamo platform** (the Dynamo operator and its CRDs; NATS and etcd are off by default in 1.7.x),

and then lets you join 2–4 GPU nodes and deploy a test model.

## Quick start

```bash
./up.sh                         # asks: standard or Tailscale networking; installs k3s server + GPU Operator + Dynamo
                                # then prints exactly what to run on each GPU node
# on each GPU node: run the printed commands (print them again any time with ./k3s/print-join-cmd.sh)
./gpu-operator/verify.sh        # check GPUs are schedulable (runs a CUDA test pod)
./dynamo/deploy-model.sh        # deploy Qwen/Qwen3-0.6B with vLLM (aggregated)
./dynamo/test-inference.sh      # send an OpenAI-compatible chat request
./status.sh                     # nodes, GPUs, helm releases, Dynamo pods
./down.sh                       # delete the cluster on this machine
```

All versions and options are in [config.env](config.env). Override any of them per run, for example `DYNAMO_VERSION=1.8.0 ./up.sh`.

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
| `dynamo/delete-model.sh`, `dynamo/uninstall-platform.sh` | Cleanup |

## Pinned versions (as of 2026-12-14)

| Component | Version |
|---|---|
| k3s | `v1.37.3+k3s1` (Dynamo needs Kubernetes ≥ 1.30) |
| GPU Operator | `v26.7.3` |
| Dynamo platform and `vllm-runtime` image | `1.7.1` |

## GPU nodes

- **Driver:** `GPU_DRIVER_ENABLED=false` assumes the driver is already on the node, as on AWS Deep Learning AMIs. Set it to `true` if you want the operator to install the driver.
- **Ports (standard mode only):** open these between the server and the agents:
  - 6443/tcp (API server)
  - 8472/udp (flannel VXLAN)
  - 10250/tcp (kubelet)
  - 2379–2380/tcp, only if you add more server nodes
- **Architecture:** this server is **arm64**; GPU nodes are usually x86_64. The sample model manifest pins both frontend and worker to `nvidia.com/gpu.present=true` nodes so no serving pod lands on the control plane.
- **Multinode or disaggregated serving:** set `DYNAMO_INSTALL_GROVE_KAI=true`. Use EFA-capable instances plus the EFA device plugin for fast KV-cache transfer; without RDMA, Dynamo falls back to TCP, which is much slower.

## Notes and troubleshooting

- **Secrets:** the join token (`.secrets/k3s-token`) and the Tailscale key (`.secrets/vpn-auth`) are git-ignored. `down.sh` keeps them, so the next `up.sh` reuses them.
- **Your own Dynamo Helm values:** put them in `dynamo/values.yaml`. git ignores that file and `install-platform.sh` picks it up.
- **etcd pod fails with "unrecognized containers":** rerun with `DYNAMO_ETCD_BITNAMI_LEGACY=true`.
- **GPU Operator toolkit pod fails, or GPUs never appear:** check the k3s containerd paths in `gpu-operator/values-k3s.yaml` against the GPU Operator docs for your k3s version.
- **`/opt/dlami/nvme` is ephemeral** (instance store). Don't keep cluster data or model caches there.
