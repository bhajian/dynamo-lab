"""One function per feature: draw the dict its experiment returned, and say in a sentence what it shows."""
import matplotlib.pyplot as plt
import pandas as pd
from IPython.display import Markdown, display

from .load import mean, median, percentile

# A fixed, colour-blind-safe order: baseline first, then the feature and further variants.
BASE, FEAT, THIRD, FOURTH = COLORS = "#257de0", "#f47230", "#00b894", "#f2a600"
INK, MUTED, GRID, AXIS = "#191919", "#666666", "#e7e7e7", "#c2c2c2"

STYLE = {
    "figure.dpi": 110, "figure.facecolor": "white", "axes.facecolor": "white", "font.size": 10, "text.color": INK,
    "axes.labelcolor": MUTED, "axes.edgecolor": AXIS, "axes.spines.top": False, "axes.spines.right": False,
    "axes.spines.left": False, "axes.titlesize": 11, "axes.titleweight": "bold", "axes.titlelocation": "left",
    "axes.grid": True, "axes.axisbelow": True, "grid.color": GRID, "grid.linewidth": 0.8, "xtick.color": MUTED,
    "ytick.color": MUTED, "xtick.major.size": 0, "ytick.major.size": 0, "legend.frameon": False, "lines.linewidth": 2,
}


def say(text):
    display(Markdown(text))


def bars(ax, labels, values, colors, title, unit="", digits=0):
    """Horizontal bars with the value at the end of each."""
    ax.barh(range(len(values)), values, height=0.45, color=colors)
    for i, v in enumerate(values):
        ax.annotate(f"{v:,.{digits}f}{unit}", (v, i), xytext=(5, 0), textcoords="offset points", va="center")
    ax.set_yticks(range(len(labels)), labels, color=INK)
    ax.set_ylim(len(values) - 0.4, -0.6)
    ax.set_xlim(0, (max(values) or 1) * 1.25)
    ax.grid(axis="y", visible=False)
    ax.set_title(title)


def finish():
    plt.tight_layout()
    plt.show()


def kv_routing(data):
    runs = [pd.DataFrame(data[m]) for m in ("round-robin", "kv")]
    hit = [100 * x.cached.sum() / x.prompt.sum() for x in runs]
    ttft = [x.ttft_ms.mean() for x in runs]
    both = [int((x.groupby("doc").worker.nunique() > 1).sum()) for x in runs]
    names, colors = ["round-robin", "KV-aware"], [BASE, FEAT]
    _, ax = plt.subplots(1, 3, figsize=(13, 2.6))
    bars(ax[0], names, hit, colors, "Prompt tokens served from cache", "%")
    bars(ax[1], names, ttft, colors, "Mean time to first token", " ms", 1)
    bars(ax[2], names, both, colors, "Documents read by both workers")
    finish()
    say(f"**KV-aware routing:** {hit[1]:.0f}% of prompt tokens came from cache, against {hit[0]:.0f}% with round-robin. "
        f"Mean time to first token was {ttft[1]:.1f} ms against {ttft[0]:.1f} ms.")


def worst_stall(phase):
    """The longest gap within an answer, for a typical (median) answer."""
    return median([max(answer) for answer in phase["gaps_ms"]])


def disagg(data):
    variants = [k for k in data if k != "meta"]
    colors = dict(zip(variants, COLORS))
    gaps = {(v, ph): [g for answer in data[v][ph]["gaps_ms"] for g in answer] for v in variants for ph in ("quiet", "busy")}
    stall = {(v, ph): worst_stall(data[v][ph]) for v in variants for ph in ("quiet", "busy")}
    ttft = {v: median(data[v]["busy"]["long_ttft_ms"]) for v in variants}
    _, ax = plt.subplots(1, 3, figsize=(14, 3.4), width_ratios=[1.3, 1, 1])
    for v in variants:
        x = sorted(gaps[v, "busy"])
        ax[0].plot(x, [100 * (1 - i / len(x)) for i in range(len(x))], color=colors[v], label=v, drawstyle="steps-post")
    ax[0].set(xscale="log", yscale="log", xlabel="gap between tokens (ms, log scale)", ylabel="% of gaps at least this long (log)")
    ax[0].set_xlim(left=max(0.5, 0.5 * min(median(gaps[v, "busy"]) for v in variants)))
    ax[0].set_title("Token gaps while long prompts arrive")
    ax[0].legend()
    bars(ax[1], variants, [stall[v, "busy"] for v in variants], [colors[v] for v in variants], "Longest stall in a typical answer", " ms")
    bars(ax[2], variants, list(ttft.values()), [colors[v] for v in variants], "Median TTFT of the long prompts", " ms")
    finish()
    display(pd.DataFrame([{"variant": v, "long prompts arriving": "yes" if ph == "busy" else "no",
                           "median gap (ms)": median(gaps[v, ph]), "p99 gap (ms)": percentile(gaps[v, ph], 99),
                           "longest stall, typical answer (ms)": stall[v, ph], "longest stall, any answer (ms)": max(gaps[v, ph]), "tokens/s per answer": data[v][ph]["tokens_per_s"]}
                          for v in variants for ph in ("quiet", "busy")]).round(1))
    for v in variants[1:]:
        x = data[v]
        say(f"**Disaggregation, {v}:** while long prompts arrived, the longest stall in a typical answer was {stall[v, 'busy']:,.0f} ms, against "
            f"{stall['aggregated', 'busy']:,.0f} ms aggregated. The long prompts' TTFT was {ttft[v]:,.0f} ms against {ttft['aggregated']:,.0f} ms.")
        if x["transfers"]:
            print(f"NIXL: one long prompt's KV cache is {x['transfer_mb']:,.0f} MB and took {x['transfer_ms']:,.0f} ms to move "
                  f"({x['transfer_mb'] / x['transfer_ms']:.1f} GB/s). {x['transfers']:.0f} transfers in total, {x['failed']:.0f} failed.")
        else:
            print("NIXL: no transfers were counted; check the decode worker's log")
        ttfts = x["busy"]["long_ttft_ms"]
        third = max(1, len(ttfts) // 3)
        if x["preemptions"] or median(ttfts[-third:]) > 1.5 * median(ttfts[:third]):
            print("Note: long prompts arrived faster than they could be transferred, so a queue built up. Raise every_s for a fairer TTFT.")


def kv_offload(data):
    steps = ["first time", "still on the GPU", "after eviction"]
    _, ax = plt.subplots(1, 2, figsize=(13, 3.2), width_ratios=[1.5, 1])
    for k, (variant, label, color) in enumerate([("none", "no offload", BASE), ("native", "offload to host memory", FEAT)]):
        for i, step in enumerate(steps):
            y, values = i + (k - 0.5) * 0.36, data[variant][step]
            ax[0].barh(y, median(values), height=0.32, color=color, label=label if i == 0 else None)
            ax[0].plot(values, [y] * len(values), "o", ms=4, color=INK, alpha=0.45, mew=0)
            ax[0].annotate(f"{median(values):.0f} ms", (max(values), y), xytext=(7, 0), textcoords="offset points", va="center")
    ax[0].set_yticks(range(len(steps)), steps, color=INK)
    ax[0].invert_yaxis()
    ax[0].grid(axis="y", visible=False)
    ax[0].margins(x=0.15)
    ax[0].legend(loc="upper left", bbox_to_anchor=(0, -0.1), ncols=2)
    ax[0].set_title("Time to first token (bar: median, dots: each round)")
    share = [100 * median(data[v]["from_host"]) / data[v]["prompt"] for v in ("none", "native")]
    bars(ax[1], ["no offload", "offload"], share, [BASE, FEAT], "Returning prompt loaded from host memory", "%")
    finish()
    back = [median(data[v]["after eviction"]) for v in ("none", "native")]
    say(f"**KV offload:** a returning {data['native']['prompt']:,}-token prompt took {back[1]:.0f} ms with offload and {back[0]:.0f} ms "
        f"without. {share[1]:.0f}% of its tokens came back from host memory instead of being computed again.")
    if back[1] >= back[0]:
        print("Here, computing the prompt again is as fast as copying it back. Offload pays off with larger models or longer prompts.")
    if max(data["none"]["from_gpu"]) > 0.25 * data["none"]["prompt"]:
        print("Note: without offload, part of the prompt was still on the GPU, so eviction was incomplete. Raise fillers.")


def model_express(data):
    a, b = data["auto"], data["modelexpress"]
    names, colors = ["from disk", "Model Express"], [BASE, FEAT]
    _, ax = plt.subplots(1, 3, figsize=(14, 2.4))
    bars(ax[0], names, [a["weights_s"] or 0, b["weights_s"] or 0], colors, f"Reading the weights ({b['gib']:.1f} GiB)", " s", 1)
    bars(ax[1], names, [a["load_s"], b["load_s"]], colors, "Whole model-load step", " s", 1)
    bars(ax[2], names, [a["ready_s"], b["ready_s"]], colors, "Scheduled to ready (checked every 10 s)", " s")
    finish()
    source = "from the running replica's GPU" if b["strategy"] == "rdma" else f"by falling back to '{b['strategy']}', NOT from the running replica,"
    say(f"**Model Express:** the second replica got its weights {source} in {b['weights_s'] or float('nan'):.1f} s, against {a['weights_s'] or float('nan'):.1f} s from disk.")
    if a["weights_s"] and b["weights_s"] and b["weights_s"] > a["weights_s"]:
        print("Disk won: the file was read from this machine's own disk or page cache. Model Express helps when a new node does not have the weights.")
    print(*b["transfer"], sep="\n")


def custom_kernels(data):
    _, ax = plt.subplots(1, 2, figsize=(12, 2.6))
    change = {}
    for a, key, title in ((ax[0], "prefill_ms", "Time to first token, long prompt (ms)"), (ax[1], "decode_ms", "Time per generated token (ms)")):
        for y, (v, color) in enumerate((("stock", BASE), ("plugin", FEAT))):
            values, mid = data[v][key], median(data[v][key])
            a.plot(values, [y] * len(values), "o", ms=8, color=color, alpha=0.6, mec="white", mew=1)
            a.plot([mid, mid], [y - 0.25, y + 0.25], color=INK)
            a.annotate(f"median {mid:.2f}", (mid, y - 0.25), xytext=(0, 3), textcoords="offset points", ha="center")
        a.set_yticks([0, 1], ["stock kernel", "Triton plugin"], color=INK)
        a.set_ylim(1.5, -0.7)
        a.grid(axis="y", visible=False)
        a.set_title(title)
        change[key] = 100 * (median(data["plugin"][key]) / median(data["stock"][key]) - 1)
    finish()
    proof = [line for line in data["plugin"]["log"] if "first call" in line and "OK" in line]
    say(f"**Custom kernels:** the Triton kernel ran and passed {len(proof)} numerical self-checks. Prefill time changed by {change['prefill_ms']:+.1f}% "
        f"and decode time by {change['decode_ms']:+.1f}%. Correct answers: stock {sum(data['stock']['correct'])}/2, plugin {sum(data['plugin']['correct'])}/2.")
    print(*proof[:4], sep="\n")


def snapshot(data):
    cold, warm = (median(data[v]["ready_s"]) for v in ("cold", "restored"))
    _, ax = plt.subplots(figsize=(8, 2.4))
    bars(ax, ["cold start", "restored from snapshot"], [cold, warm], [BASE, FEAT], "New worker: scheduled to ready (median, checked every 10 s)", " s")
    finish()
    say(f"**Snapshot:** a new worker was ready in {warm:.0f} s from a snapshot and {cold:.0f} s from a cold start, about {cold / max(warm, 1):.1f}x faster. "
        "Readiness is checked every 10 s, so each time can be up to 10 s too long.")
    print("each run, seconds:", {v: data[v]["ready_s"] for v in ("cold", "restored")})
    print("answer from a restored worker:", data["restored"]["answer"].strip()[:120])


def grove(data):
    cases = ["default scheduler", "Grove + KAI", "Grove + KAI, fits"]
    labels = [f"{c.replace(', fits', '')}: asks for {data[c]['placed'] + data[c]['waiting']} GPUs" for c in cases]
    placed, waiting = ([data[c][k] for c in cases] for k in ("placed", "waiting"))
    _, ax = plt.subplots(figsize=(10, 2.9))
    style = dict(height=0.45, edgecolor="white", linewidth=2)
    ax.barh(range(3), placed, color=BASE, label="GPUs taken by started workers", **style)
    ax.barh(range(3), waiting, left=placed, color=FEAT, label="GPUs of waiting workers", **style)
    ax.axvline(data["free_gpus"], color=MUTED, lw=1.5, ls=(0, (6, 4)))
    ax.annotate(f"{data['free_gpus']} GPUs free", (data["free_gpus"], -0.6), xytext=(6, 0), textcoords="offset points", color=MUTED)
    ax.set_yticks(range(3), labels, color=INK)
    ax.set_ylim(2.5, -0.9)
    ax.grid(axis="y", visible=False)
    ax.xaxis.get_major_locator().set_params(integer=True)
    ax.legend(loc="upper left", bbox_to_anchor=(0, -0.12), ncols=2)
    ax.set_title("What the scheduler did with each request")
    finish()
    first = data["default scheduler"]
    started = " and ".join(r for r, n in first["roles_placed"].items() if n) or "no"
    say(f"**Gang scheduling:** with too few GPUs, the default scheduler started only the {started} worker. It held {placed[0]} GPUs, and the deployment "
        f"{'still answered requests' if first['serves'] else 'did not answer requests'}. Grove + KAI used {placed[1]} GPUs for the same request, "
        f"and started the deployment that fits on {placed[2]}.")
    display(pd.DataFrame(data["objects"]), pd.DataFrame(data["pods"]))


def headline(name, data):
    """The feature's main numbers for the summary: (what, baseline, with the feature, unit, lower is better)."""
    if name == "kv-routing":
        runs = [data[m] for m in ("round-robin", "kv")]
        yield "prompt tokens from cache", *(100 * sum(r["cached"] for r in x) / sum(r["prompt"] for r in x) for x in runs), "%", False
        yield "mean time to first token", *(mean([r["ttft_ms"] for r in x]) for x in runs), " ms", True
    elif name == "disagg":
        base = data["aggregated"]["busy"]
        ttft = median(base["long_ttft_ms"])
        for v in (k for k in data if k.startswith("disaggregated")):
            yield f"longest stall in an answer, {v}", worst_stall(base), worst_stall(data[v]["busy"]), " ms", True
            yield f"long-prompt TTFT, {v}", ttft, median(data[v]["busy"]["long_ttft_ms"]), " ms", True
    elif name == "kv-offload":
        yield "TTFT of an evicted prompt", *(median(data[v]["after eviction"]) for v in ("none", "native")), " ms", True
    elif name == "model-express":
        yield "weight loading, second replica", data["auto"]["weights_s"], data["modelexpress"]["weights_s"], " s", True
    elif name == "custom-kernels":
        yield "TTFT of a long prompt", *(median(data[v]["prefill_ms"]) for v in ("stock", "plugin")), " ms", True
        yield "time per generated token", *(median(data[v]["decode_ms"]) for v in ("stock", "plugin")), " ms", True
    elif name == "snapshot":
        yield "new worker ready", *(median(data[v]["ready_s"]) for v in ("cold", "restored")), " s", True
    elif name == "grove":
        yield "GPUs held by a deployment that does not fit", *(data[c]["placed"] for c in ("default scheduler", "Grove + KAI")), "", True
