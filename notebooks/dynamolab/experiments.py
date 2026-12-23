"""One function per feature. Each deploys a baseline and the feature, puts the same load on both and returns the
measurements as a dict that can be saved as JSON. charts.py draws it. Lab.run() passes the keyword arguments on."""
import random
import re
import time

import requests

from .cluster import LabError, condition, grep, is_ready, log, start_seconds
from .load import long_prompt, streams_under_load


def kv_routing(cluster, documents=8, questions=6, words=3000):
    """Questions about several long documents, in shuffled order, with round-robin and with KV-aware routing."""
    order = [(doc, q) for doc in range(documents) for q in range(questions)]
    random.Random(7).shuffle(order)
    data = {}
    for mode in ("round-robin", "kv"):
        d = cluster.deploy("kv-routing", ROUTER_MODE=mode)
        for i in range(6):                             # both workers do their first real work before timing starts
            d.chat(long_prompt(f"{mode}-warmup{i}", words), max_tokens=8)
        data[mode] = []
        for doc, q in order:
            r = d.chat(f"Question {q}: reply with one word.", system=long_prompt(f"doc{doc}", words), max_tokens=4)
            data[mode].append({"doc": doc, "worker": str(r["worker"]), "ttft_ms": r["ttft_ms"],
                               "cached": r["cached"], "prompt": r["prompt_tokens"]})
            time.sleep(0.05)                           # let the cache events reach the router
        d.delete()
    return data


def disagg(cluster, nixl_profiles=("tcp", "auto"), streams=8, tokens=3000, prompt_words=4000, every_s=4.0):
    """Running answers while long prompts arrive: two do-everything workers, then one prefill + one decode worker."""
    load = dict(streams=streams, tokens=tokens, prompt_words=prompt_words, every_s=every_s)
    warm = {**load, "streams": 2, "tokens": 50}
    # The same KV cache size on every worker, so the only difference is who does what.
    size = cluster.settings("disagg")["KV_CACHE_MEMORY_BYTES"]
    extra = cluster.settings("kv-routing")["VLLM_EXTRA_ARGS"]
    d = cluster.deploy("kv-routing", ROUTER_MODE="round-robin",
                       VLLM_EXTRA_ARGS=f"{extra} --kv-cache-memory-bytes {size}".strip() if size else extra)
    streams_under_load(d, "warmup", **warm)
    data = {"aggregated": streams_under_load(d, "agg", **load)}
    d.delete()
    for profile in nixl_profiles:
        d = cluster.deploy("disagg", NIXL_PROFILE=profile, RDMA_ENABLED=str(profile == "ib").lower(),
                           NIXL_KV_BUFFER_DEVICE="cpu" if profile == "tcp" else "cuda")
        streams_under_load(d, "warmup", **warm)
        probe = d.chat(long_prompt("probe", 300), max_tokens=4)
        if probe["prefill_worker"] == probe["worker"]:
            raise LabError("one worker did both phases: disaggregation is not active")
        r = streams_under_load(d, profile, **load)
        r["preemptions"] = cluster.metric(d.workers(), "vllm:num_preemptions_total")
        r.update(transfer_cost(cluster, d, prompt_words))
        data[f"disaggregated ({profile})"] = r
        d.delete()
    return data


def transfer_cost(cluster, d, prompt_words, prompts=4):
    """Send a few long prompts one at a time and read what each KV transfer cost from the decode worker's counters."""
    decode = d.workers("decode")

    def counters():
        time.sleep(12)                                 # vLLM updates these every ~10 s
        return [cluster.metric(decode, f"vllm:nixl_{m}") for m in
                ("xfer_time_seconds_count", "xfer_time_seconds_sum", "bytes_transferred_sum", "num_failed_transfers_total")]

    before = counters()
    for i in range(prompts):
        d.chat(long_prompt(f"transfer{i}-{d.env['NIXL_PROFILE']}", prompt_words), max_tokens=1)
    after = counters()
    n, seconds, size = (b - a for a, b in zip(before[:3], after[:3]))
    return {"transfers": after[0], "failed": after[3], "transfer_ms": 1000 * seconds / n if n else None,
            "transfer_mb": size / n / 1e6 if n else None}


def kv_offload(cluster, rounds=5, fillers=4, words=3000):
    """Send prompt A, A again, enough others to push A out of the (small) GPU cache, then A once more."""
    data = {}
    for variant in ("none", "native"):
        d = cluster.deploy("kv-offload", KV_OFFLOAD=variant)
        for i in range(3):
            d.chat(long_prompt(f"{variant}-warmup{i}", words), max_tokens=1)
        workers = d.workers()

        def tokens_from(source):
            return cluster.metric(workers, "vllm:prompt_tokens_by_source_total", source=source)

        x = data[variant] = {"first time": [], "still on the GPU": [], "after eviction": [], "from_host": [], "from_gpu": []}
        for r in range(rounds):
            a = long_prompt(f"{variant}-A{r}", words)
            x["first time"].append(d.chat(a, max_tokens=1)["ttft_ms"])
            x["still on the GPU"].append(d.chat(a, max_tokens=1)["ttft_ms"])
            for i in range(fillers):
                d.chat(long_prompt(f"{variant}-fill{r}-{i}", words), max_tokens=1)
            time.sleep(2)                              # let the worker publish its counters
            host, gpu = tokens_from("external_kv_transfer"), tokens_from("local_cache_hit")
            again = d.chat(a, max_tokens=1)
            time.sleep(2)
            x["after eviction"].append(again["ttft_ms"])
            x["prompt"] = again["prompt_tokens"]
            x["from_host"].append(tokens_from("external_kv_transfer") - host)
            x["from_gpu"].append(tokens_from("local_cache_hit") - gpu)
        size = grep(cluster.pod_log(workers[0]), r"KV cache size: [\d,]+ tokens", last=1, width=400)
        x["gpu_cache_tokens"] = int(re.search(r"KV cache size: ([\d,]+)", size[0])[1].replace(",", "")) if size else None
        d.delete()
    return data


def model_express(cluster):
    """Scale from one replica to two and time the second one: weights from disk, then from the first replica's GPU."""
    data = {}
    # feature.env gives each worker 18% of a GPU, for four small replicas on one GPU. This test runs two, and 18% is too little for 8B.
    memory = {"WORKER_GPU_MEM_UTIL": cluster.overrides.get("WORKER_GPU_MEM_UTIL", 0.40)}
    for variant in ("auto", "modelexpress"):
        d = cluster.deploy("model-express", MX_LOAD_FORMAT=variant, **memory)
        if variant == "modelexpress":
            log("waiting for the first replica to publish its weights")
            start = time.time()
            while not any(i.get("status", {}).get("worker", {}).get("status") == "Ready" and i["spec"].get("sourceType") == "weights"
                          for i in cluster.items("modelmetadatas.modelexpress.nvidia.com")):
                if time.time() - start > 600:
                    raise LabError("the first replica did not publish its weights within 600s")
                time.sleep(3)
        first = set(d.workers())
        d.scale(WORKER_REPLICAS=2)
        pod = next(p for p in cluster.pods(d.name, "worker") if p["metadata"]["name"] not in first)
        text = cluster.pod_log(pod["metadata"]["name"])
        load = re.findall(r"Model loading took ([\d.]+) GiB memory and ([\d.]+) seconds", text)
        if not load:
            raise LabError(f"no 'Model loading took' line in the log of {pod['metadata']['name']}")
        strategy = (re.findall(r"Trying strategy: ([\w-]+)", text) or ["disk"])[-1]
        # Only the weights: "Model loading took" also covers building the model and copying compile caches.
        weights = re.findall(r"Transfer complete: .*? in ([\d.]+) ?s" if strategy == "rdma" else r"Loading weights took ([\d.]+) seconds", text)
        data[variant] = {"weights_s": sum(map(float, weights)) if weights else None, "gib": float(load[-1][0]),
                         "load_s": float(load[-1][1]), "ready_s": start_seconds(pod), "strategy": strategy,
                         "transfer": grep(text, "Transfer complete:", last=1, width=300)}
        d.delete()
    return data


def custom_kernels(cluster, requests=12):
    """Prefill and decode speed with the stock image, then with the Triton RMSNorm plugin, plus proof that it ran."""
    data = {}
    for variant in ("stock", "plugin"):
        d = cluster.deploy("custom-kernels", KERNEL_PLUGIN=str(variant == "plugin").lower())
        for i in range(5):
            d.chat(long_prompt(f"{variant}-warmup{i}", 1500), max_tokens=64)
        prefill = [d.chat(long_prompt(f"{variant}-{i}", 1500), max_tokens=1)["ttft_ms"] for i in range(requests)]
        decode = []
        for i in range(requests):
            r = d.chat(f"Write a long story about a lighthouse keeper. ({i})", max_tokens=256)
            decode.append((r["total_ms"] - r["ttft_ms"]) / (r["output_tokens"] - 1))
        answers = [d.chat("What is the capital of France? Answer with one word. /no_think", max_tokens=24)["text"],
                   d.chat("List the numbers from 1 to 10, separated by commas. /no_think", max_tokens=64)["text"]]
        data[variant] = {"prefill_ms": prefill, "decode_ms": decode, "answers": answers,
                         "correct": ["paris" in answers[0].lower(), bool(re.search(r"1, ?2, ?3, ?4, ?5", answers[1]))],
                         "log": grep(cluster.pod_log(d.workers()[0]), r"\[dynamo-lab-kernels\]", last=200, width=220)}
        d.delete()
    lines = "\n".join(data["plugin"]["log"])
    if re.search("FAILED|MISMATCH", lines) or not re.search("first call:.* OK", lines):
        raise LabError("the plugin's kernel did not run cleanly:\n" + (lines or "(no plugin lines in the worker's log)"))
    return data


def snapshot(cluster, repeats=3):
    """Replace a worker several times and time each start: cold, then restored from a snapshot."""
    cluster.prepare_snapshot(cluster.settings("snapshot"))

    def without_checkpoint(graph):
        for c in graph["spec"]["components"]:
            c.pop("experimental", None)

    data = {}
    for variant, patch in (("cold", without_checkpoint), ("restored", None)):
        d = cluster.deploy("snapshot", patch=patch, wait=False)
        if variant == "restored":
            log("a first worker is started and saved; the serving worker waits for that")
        d.wait(timeout=3700)
        samples = []
        for _ in range(repeats):
            pod = replace_worker(cluster, d)
            restored = condition(pod, "nvidia.com/Restored")
            if variant == "restored" and restored.get("reason") != "RestoreSucceeded":
                raise LabError(f"{pod['metadata']['name']} was not restored: {restored or 'it started cold'}")
            samples.append(start_seconds(pod))
        d.wait()                                       # the last worker must also answer
        data[variant] = {"ready_s": samples, "answer": d.chat("What is the capital of France? /no_think", max_tokens=24)["text"]}
        d.delete()
    return data


def replace_worker(cluster, d, timeout=1800):
    """Delete the worker and return its replacement once that is ready."""
    old = set(d.workers())
    cluster.kubectl("delete", "pod", *old, "--wait=false")
    start = time.time()
    while time.time() - start < timeout:
        for p in cluster.pods(d.name, "worker"):
            if p["metadata"]["name"] not in old and is_ready(p):
                log(f"{p['metadata']['name']}: ready {start_seconds(p):.0f}s after it was scheduled")
                return p
        time.sleep(1)
    raise LabError(f"no replacement worker after {timeout}s: kubectl describe pods -n {cluster.ns}")


def grove(cluster):
    """One prefill and one decode worker, each too big for both to fit, without and with gang scheduling; then a size that fits."""
    free = cluster.free_gpus()
    size = free // 2 + 1                               # GPUs per worker: one fits, two do not
    data = {"free_gpus": free}

    def no_grove(graph):
        graph["metadata"].setdefault("annotations", {})["nvidia.com/enable-grove"] = "false"

    d = cluster.deploy("disagg", patch=no_grove, wait=False, WORKER_GPUS=size)
    data["default scheduler"] = {**placement(cluster, d), "serves": serves(cluster, d)}
    d.delete()
    try:
        cluster.grove_on()
        d = cluster.deploy("grove", wait=False, WORKER_GPUS=size)
        data["Grove + KAI"] = placement(cluster, d)
        d.delete()
        d = cluster.deploy("grove", WORKER_GPUS=1)
        data["Grove + KAI, fits"] = placement(cluster, d, settle_s=5)
        data["answer"] = d.chat("What does gang scheduling guarantee? /no_think", max_tokens=48)["text"]
        data["objects"] = [{"kind": o["kind"], "name": o["metadata"]["name"]} for kind in
                           ("podcliquesets.grove.io", "podcliques.grove.io", "podgangs.scheduler.grove.io", "podgroups.scheduling.run.ai")
                           for o in cluster.items(kind) if o["metadata"]["name"].startswith(d.name)]
        data["pods"] = [{"pod": p["metadata"]["name"], "scheduler": p["spec"]["schedulerName"],
                         "gang": p["metadata"]["labels"].get("grove.io/podgang")} for p in cluster.pods(d.name)]
        d.delete()
    finally:
        cluster.cleanup()                              # prints errors instead of raising, so Grove is always switched off
        cluster.grove_off()
    return data


def placement(cluster, d, settle_s=45, timeout=240):
    """Wait until the scheduler's decisions stop changing, then count the GPUs of the placed and the waiting workers."""
    size, start, last, since = int(d.env["WORKER_GPUS"]), time.time(), None, time.time()
    while time.time() - start < timeout:
        now = {role: [bool(p["spec"].get("nodeName")) for p in cluster.pods(d.name, role)] for role in ("prefill", "decode")}
        if now != last:
            last, since = now, time.time()
        pods = sum(now.values(), [])
        if len(pods) >= d.replicas and time.time() - since > settle_s:
            return {"placed": size * sum(pods), "waiting": size * (d.replicas - sum(pods)), "roles_placed": {r: sum(v) for r, v in now.items()}}
        time.sleep(3)
    raise LabError(f"{d.name}: only {len(pods)} of {d.replicas} GPU pods were created within {timeout}s")


def serves(cluster, d, timeout=300, grace=30):
    """Whether a partly placed deployment answers a request once the workers that did start are ready."""
    start = time.time()
    while not all(is_ready(p) for p in cluster.pods(d.name) if p["spec"].get("nodeName")):
        if time.time() - start > timeout:
            raise LabError(f"{d.name}: the placed pods were not ready within {timeout}s")
        time.sleep(3)
    log(f"{d.name}: the placed pods are ready; sending requests for {grace}s")
    start = time.time()
    while time.time() - start < grace:
        try:
            d.chat("Say hi.", max_tokens=4, timeout=15)
            return True
        except (requests.RequestException, RuntimeError):
            time.sleep(3)
    return False
