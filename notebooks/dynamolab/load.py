"""Requests and load: streaming chat timed token by token, and prompts that are the same for the same seed."""
import json
import random
import statistics
import threading
import time
from concurrent.futures import ThreadPoolExecutor

import requests

WORDS = ("alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november oscar papa quebec "
         "romeo sierra tango uniform victor whiskey xray").split()
RUN_ID = str(int(time.time()))  # new prompts for every kernel, so entries cached by an earlier run do not count


def long_prompt(seed, words):
    """Random words; the same seed gives the same text. Different seeds differ from the first word on."""
    r = random.Random(f"{seed}-{RUN_ID}")
    return " ".join(r.choice(WORDS) for _ in range(words))


def median(values):
    return statistics.median(values) if values else float("nan")


def mean(values):
    return statistics.fmean(values) if values else float("nan")


def percentile(values, q):
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, round(q / 100 * (len(ordered) - 1)))] if ordered else float("nan")


def chat(url, model, prompt, system=None, max_tokens=16, timeout=300):
    """Send one streaming chat request. Returns times in ms, token counts and the worker that answered.
    ignore_eos makes every answer exactly max_tokens long, so variants do the same amount of work."""
    messages = ([{"role": "system", "content": system}] if system else []) + [{"role": "user", "content": prompt}]
    body = {"model": model, "messages": messages, "max_tokens": max_tokens, "temperature": 0, "ignore_eos": True,
            "stream": True, "stream_options": {"include_usage": True}, "nvext": {"extra_fields": ["worker_id"]}}
    start, stamps, text, usage, worker = time.perf_counter(), [], [], {}, {}
    with requests.post(url + "/v1/chat/completions", json=body, stream=True, timeout=timeout) as r:
        if r.status_code != 200:
            raise RuntimeError(f"HTTP {r.status_code}: {r.text[:300]}")
        # A large chunk_size still yields each HTTP chunk as it arrives. A small one parses byte by byte, and with
        # several streams the client itself would then cause the token gaps it is trying to measure.
        for line in r.iter_lines(chunk_size=65536):
            if not line.startswith(b"data: ") or line == b"data: [DONE]":
                continue
            now = time.perf_counter()
            chunk = json.loads(line[6:])
            if "error" in chunk:
                raise RuntimeError(f"error in the stream: {str(chunk['error'])[:300]}")
            usage = chunk.get("usage") or usage
            worker = (chunk.get("nvext") or {}).get("worker_id") or worker
            if chunk.get("choices"):
                stamps.append(now)
                delta = chunk["choices"][0].get("delta", {})
                text.append(delta.get("content") or delta.get("reasoning_content") or "")
    if not stamps:
        raise RuntimeError("the answer had no tokens")
    return {"ttft_ms": (stamps[0] - start) * 1000, "total_ms": (stamps[-1] - start) * 1000,
            "gaps_ms": [(b - a) * 1000 for a, b in zip(stamps, stamps[1:])],
            "prompt_tokens": usage.get("prompt_tokens", 0), "output_tokens": usage.get("completion_tokens", 0),
            "cached": (usage.get("prompt_tokens_details") or {}).get("cached_tokens") or 0,
            "worker": worker.get("decode_worker_id"), "prefill_worker": worker.get("prefill_worker_id"), "text": "".join(text)}


def streams_under_load(d, tag, streams=8, tokens=3000, prompt_words=4000, every_s=4.0):
    """Stream answers with no other traffic ("quiet"), then again while long prompts keep arriving ("busy").
    Returns the gaps between tokens for each answer, and the time to first token of the long prompts in sending order."""
    out = {}
    for phase in ("quiet", "busy"):
        stop, long_ttft = threading.Event(), {}

        def send(i):
            long_ttft[i] = d.chat(long_prompt(f"{tag}-long{i}", prompt_words), max_tokens=1)["ttft_ms"]

        def keep_sending(pool):
            futures = []
            while not stop.is_set():
                futures.append(pool.submit(send, len(futures)))
                stop.wait(every_s)
            for f in futures:
                f.result()                             # raise if a long prompt failed

        with ThreadPoolExecutor(streams) as front, ThreadPoolExecutor(32) as pool, ThreadPoolExecutor(1) as feeder:
            background = feeder.submit(keep_sending, pool) if phase == "busy" else None
            try:
                answers = list(front.map(lambda i: d.chat(f"Write a long story about city {i}. {tag} {phase}", max_tokens=tokens), range(streams)))
            except BaseException:
                stop.set()
                pool.shutdown(wait=False, cancel_futures=True)
                raise
            stop.set()
            if background:
                background.result()
        out[phase] = {"gaps_ms": [a["gaps_ms"] for a in answers], "long_ttft_ms": [long_ttft[i] for i in sorted(long_ttft)],
                      "tokens_per_s": median([1000 * a["output_tokens"] / a["total_ms"] for a in answers])}
    return out
