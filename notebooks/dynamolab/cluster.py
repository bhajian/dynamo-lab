"""Everything that talks to the cluster: the parts ./lab.sh does in bash, on the same templates and settings."""
import fcntl
import json
import os
import re
import shlex
import subprocess
import sys
import time
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path

import requests
import yaml

from .load import chat

ROOT = Path(__file__).resolve().parents[2]
STATE = ROOT / ".state" / "notebook"
WORKER_TYPES = ("worker", "prefill", "decode")
DGD_LABEL = "nvidia.com/dynamo-graph-deployment-name"
TYPE_LABEL = "nvidia.com/dynamo-component-type"


class LabError(RuntimeError):
    """A step failed; the message says what to look at."""


class LabBusy(LabError):
    """Another notebook is using the lab."""


def log(msg):
    print(f"[{datetime.now():%H:%M:%S}] {msg}", flush=True)


def plain(text):
    """Text without terminal colour codes."""
    return re.sub(r"\x1b\[[0-9;]*m", "", text)


def crash_cause(text):
    """The first exception in a worker's log; the later ones only say that the engine did not start."""
    errors = re.findall(r"\b(\w+(?:Error|Exception): .+)", text)
    return next((e for e in errors if "Engine core initialization failed" not in e), "\n".join(text.splitlines()[-15:]))[:600]


def sh(cmd, input=None, env=None, check=True, timeout=600):
    """Run a command (a list) in the repo and return its stdout."""
    p = subprocess.run(cmd, input=input, env=env, cwd=ROOT, text=True, capture_output=True, timeout=timeout)
    if check and p.returncode:
        raise LabError(f"{shlex.join(cmd)[:200]}\n{plain(p.stderr or p.stdout).strip()[-2000:]}")
    return p.stdout


def condition(obj, ctype):
    return next((c for c in obj.get("status", {}).get("conditions", []) if c["type"] == ctype), {})


def is_ready(pod):
    return condition(pod, "Ready").get("status") == "True"


def start_seconds(pod):
    """Seconds from getting a GPU (scheduled) to Ready. Waiting for another pod to release its GPU does not count."""
    when = lambda c: datetime.strptime(condition(pod, c)["lastTransitionTime"], "%Y-%m-%dT%H:%M:%SZ")
    return (when("Ready") - when("PodScheduled")).total_seconds()


def metric_samples(text):
    """Prometheus text -> [(name, {labels}, value)]."""
    return [(m[1], dict(re.findall(r'(\w+)="([^"]*)"', m[2] or "")), float(m[3]))
            for m in re.finditer(r"(?m)^([a-zA-Z_:][\w:]*)(?:\{(.*)\})? (\S+)$", text)]


def grep(text, pattern, last=5, width=200):
    return [line[:width] for line in text.splitlines() if re.search(pattern, line)][-last:]


@contextmanager
def only_user(task):
    """Hold the lab for one task. Two notebooks at once would delete each other's deployments (they share names and a port).
    The lock is released when the task ends or its kernel dies."""
    with open(STATE / "lock", "a+") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            f.seek(0)
            raise LabBusy(f"another notebook is using the lab ({f.read().strip() or 'unknown task'}). Wait for it, or stop that kernel") from None
        f.truncate(0)
        f.write(f"{task}, process {os.getpid()}, since {datetime.now():%H:%M:%S}")
        f.flush()
        yield


class Cluster:
    """The k3s cluster and the lab's deployments on it."""

    def __init__(self, settings=None):
        os.environ.setdefault("KUBECONFIG", str(Path.home() / ".kube" / "config"))
        STATE.mkdir(parents=True, exist_ok=True)
        self.overrides = {k: str(v) for k, v in (settings or {}).items()}
        self.cfg = self.settings()
        self.ns = self.cfg["DYNAMO_NAMESPACE"]

    # ---- settings and templates --------------------------------------------------------------------------------

    def settings(self, feature=None, **overrides):
        """Settings as lab.sh resolves them: config.env, the feature's feature.env, then our own overrides on top."""
        overrides = {**self.overrides, **{k: str(v) for k, v in overrides.items()}}
        script = ('set -a; source "$ROOT/config.env"; ROUTER_MODE=round-robin; '
                  '[ -z "$FDIR" ] || source "$FDIR/feature.env"; env -0')
        base = {**os.environ, **overrides, "ROOT": str(ROOT), "FEATURE": feature or "",
                "FDIR": str(ROOT / "features" / feature) if feature else ""}
        env = dict(kv.split("=", 1) for kv in sh(["bash", "-c", script], env=base).split("\0") if "=" in kv)
        return {**env, **overrides}

    def lib(self, call, env):
        """Call a function of lib/common.sh, e.g. lib("ensure_model_cache", env)."""
        return sh(["bash", "-c", f'source "$ROOT/lib/common.sh"; {call}'], env=env, timeout=3900)

    @staticmethod
    def render(files, env):
        """Fill the repo's templates with lib/render.py and return the Kubernetes objects."""
        text = sh([sys.executable, "-I", "lib/render.py", *map(str, files)], env=env)
        return [d for d in yaml.safe_load_all(text) if d]

    def render_feature(self, feature, env):
        folder = ROOT / "features" / feature
        return self.render(sorted(f for f in folder.glob("*.yaml") if not f.name.endswith(".values.yaml")), env)

    # ---- kubectl -----------------------------------------------------------------------------------------------

    def kubectl(self, *args, input=None, check=True, timeout=600):
        return sh(["kubectl", "-n", self.ns, *args], input=input, check=check, timeout=timeout)

    def get(self, *args):
        """kubectl get ... as a Python object ({} if it does not exist)."""
        out = self.kubectl("get", *args, "-o", "json", check=False)
        return json.loads(out) if out.strip() else {}

    def items(self, *args):
        return self.get(*args).get("items", [])

    def apply(self, docs):
        return self.kubectl("apply", "-f", "-", input=yaml.safe_dump_all(docs))

    def pods(self, dgd, *types):
        """Live pods of a deployment, oldest first; snapshot capture pods are left out."""
        found = [p for p in self.items("pods", "-l", f"{DGD_LABEL}={dgd},!nvidia.com/snapshot-job")
                 if not p["metadata"].get("deletionTimestamp")
                 and (not types or p["metadata"]["labels"].get(TYPE_LABEL) in types)]
        return sorted(found, key=lambda p: (p["metadata"]["creationTimestamp"], p["metadata"]["name"]))

    def pod_names(self, dgd, *types):
        return [p["metadata"]["name"] for p in self.pods(dgd, *types)]

    def pod_log(self, name):
        return plain(self.kubectl("logs", name, "-c", "main", check=False))

    def metric(self, pods, name, port=9090, **labels):
        """Sum of one metric over pods, keeping only the samples with these labels."""
        total = 0.0
        for pod in pods:
            text = self.kubectl("get", "--raw", f"/api/v1/namespaces/{self.ns}/pods/{pod}:{port}/proxy/metrics")
            total += sum(v for n, l, v in metric_samples(text) if n == name and all(l.get(k) == x for k, x in labels.items()))
        return total

    def wait_gone(self, dgds, timeout=300):
        """Wait until no pod of these deployments is left, so their GPUs are free."""
        start = time.time()
        while left := [n for n in dgds if self.items("pods", "-l", f"{DGD_LABEL}={n}")]:
            if time.time() - start > timeout:
                raise LabError(f"pods of {', '.join(left)} are still there after {timeout}s: kubectl get pods -n {self.ns}")
            time.sleep(2)

    # ---- GPUs --------------------------------------------------------------------------------------------------

    def gpus(self):
        """(GPUs in the cluster, {pod: GPUs it holds}). With time-slicing on, a "GPU" is one slice."""
        nodes = json.loads(sh(["kubectl", "get", "nodes", "-o", "json"]))["items"]
        total = sum(int(n["status"]["allocatable"].get("nvidia.com/gpu", 0)) for n in nodes)
        held = {}
        for p in json.loads(sh(["kubectl", "get", "pods", "-A", "-o", "json"]))["items"]:
            if p["status"].get("phase") in ("Succeeded", "Failed") or not p["spec"].get("nodeName"):
                continue
            n = sum(int(c.get("resources", {}).get("limits", {}).get("nvidia.com/gpu", 0)) for c in p["spec"]["containers"])
            if n:
                held[p["metadata"]["name"]] = n
        return total, held

    def free_gpus(self):
        total, held = self.gpus()
        return total - sum(held.values())

    # ---- deployments -------------------------------------------------------------------------------------------

    def lab_deployments(self):
        """Feature deployments that are running, whether this package or ./lab.sh started them."""
        return [o["metadata"]["name"] for o in self.items("dgd", "-l", "dynamo-lab/feature")]

    def deploy(self, feature, patch=None, wait=True, **overrides):
        """Deploy features/<feature> with some settings changed, and wait until it serves.
        patch(graph) can edit the DynamoGraphDeployment first."""
        env = self.settings(feature, **overrides)
        if others := self.lab_deployments():
            raise LabError(f"lab deployment(s) already running: {', '.join(others)}. "
                           "Remove them first with lab.cleanup() or ./lab.sh down <feature>")
        d = Deployment(self, feature, env, patch)
        log(f"{d.name}: deploying " + (", ".join(f"{k}={v}" for k, v in overrides.items()) or "with the defaults"))
        if not self.get("secret", "hf-token-secret"):
            self.lib("ensure_hf_secret", env)
        self.lib(f"ensure_model_cache; ensure_model_prefetched {shlex.quote(d.model)}", env)
        self.apply(self.render([ROOT / "features" / "nixl" / "profiles" / f"{env['NIXL_PROFILE']}.yaml"], env))
        d.apply()
        return d.wait() if wait else d

    def cleanup(self):
        """Remove deployments this package made and did not remove, also after a kernel restart. Errors are printed."""
        for f in sorted(STATE.glob("deployed-*.json")):
            docs = json.loads(f.read_text())
            name = f.stem.removeprefix("deployed-")
            try:
                self.delete(docs, name)
                f.unlink(missing_ok=True)
                log(f"{name}: removed")
            except Exception as e:
                print(f"could not remove {name}: {e}")

    def delete(self, docs, name):
        self.kubectl("delete", "--ignore-not-found", "--wait=false", "-f", "-", input=yaml.safe_dump_all(docs))
        self.wait_gone([name])

    # ---- platform add-ons (Helm overlays, shared with ./lab.sh platform) ----------------------------------------

    def overlay(self, name, on):
        """Turn a platform add-on on or off. Returns True if that changed anything."""
        state = ROOT / ".state" / "platform-overlays"
        before = state.read_text() if state.exists() else ""
        current = before.split()
        if (name in current) == on:
            return False
        state.write_text("".join(f"{o}\n" for o in ([*current, name] if on else [o for o in current if o != name])))
        log(f"{'enabling' if on else 'disabling'} the {name} add-on (Helm upgrade, takes a few minutes)")
        try:
            self.install_platform()
        except BaseException:
            state.write_text(before)                   # the file must describe what is really installed
            raise
        return True

    def install_platform(self):
        """Run dynamo/install-platform.sh and show its output as it appears."""
        p = subprocess.Popen(["dynamo/install-platform.sh"], cwd=ROOT, env=self.settings(), text=True,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        try:
            tail = []
            for line in p.stdout:
                tail = [*tail[-30:], plain(line.rstrip())]
                if re.match(r"\[", tail[-1]):          # the script's own progress lines
                    print("   ", tail[-1], flush=True)
            if p.wait():
                raise LabError("dynamo/install-platform.sh failed:\n" + "\n".join(tail))
        finally:
            if p.poll() is None:
                p.terminate()
                p.wait()

    GROVE_MARK = STATE / "grove-enabled-by-notebook"

    def grove_on(self):
        """Switch Grove on, and remember on disk that we did, so it is switched off again even after a crash."""
        state = ROOT / ".state" / "platform-overlays"
        if not (state.exists() and "grove" in state.read_text().split()):
            self.GROVE_MARK.touch()
        if not self.overlay("grove", on=True) and not self.get("crd", "podcliquesets.grove.io"):
            self.install_platform()                    # an earlier install stopped half-way

    def grove_off(self):
        """Switch Grove off if this package switched it on."""
        if not self.GROVE_MARK.exists():
            return
        start = time.time()                            # Grove must clean up its own objects before it goes
        while self.items("podcliquesets.grove.io") and time.time() - start < 180:
            time.sleep(3)
        if not self.overlay("grove", on=False):
            self.install_platform()                    # enabling failed half-way: remove what it did install
        self.GROVE_MARK.unlink()

    def prepare_snapshot(self, env):
        """Storage for the checkpoints, then the Snapshot add-on, then wait for its node agent."""
        pv = self.get("pv", env["SNAPSHOT_PV"])
        if not pv:
            self.lib("ensure_model_cache", env)
            cache = self.get("pv", self.get("pvc", env["MODEL_CACHE_PVC"])["spec"]["volumeName"])
            node = cache["spec"]["nodeAffinity"]["required"]["nodeSelectorTerms"][0]["matchExpressions"][0]["values"][0]
            env = {**env, "SNAPSHOT_NODE": env["SNAPSHOT_NODE"] or node}
            self.apply(self.render([ROOT / "features/snapshot/platform/storage.yaml"], env))
            self.kubectl("wait", "--for=condition=complete", "job/snapshot-storage-init", "--timeout=10m", timeout=660)
        elif pv["status"].get("phase") == "Released":  # its old claim is gone: make it usable again
            self.kubectl("patch", "pv", env["SNAPSHOT_PV"], "--type=json", "-p", '[{"op":"remove","path":"/spec/claimRef"}]')
        if not self.overlay("snapshot", on=True) and not self.get("daemonset", "dynamo-platform-snapshot-agent"):
            self.install_platform()                    # an earlier install stopped half-way
        for target in ("ds/dynamo-platform-snapshot-agent", "deploy/dynamo-platform-snapshot-operator"):
            self.kubectl("rollout", "status", target, "--timeout=15m", timeout=960)

    # ---- models started with dynamo/serve.sh ---------------------------------------------------------------------

    SERVED = STATE / "served-models.json"

    def served_models(self):
        """{deployment name: GPUs held} for models started with dynamo/serve.sh."""
        _, held = self.gpus()
        return {n: sum(held.get(p, 0) for p in self.pod_names(n))
                for n in (o["metadata"]["name"] for o in self.items("dgd", "-l", "dynamo-lab/serve"))}

    def stop_served_models(self):
        """Save the served models to disk, then take them down. restore_served_models() brings them back."""
        found = [recreatable(o) for kind in ("dgd", "service") for o in self.items(kind, "-l", "dynamo-lab/serve")]
        if not found:
            return
        key = lambda o: (o["kind"], o["metadata"]["name"])
        saved = json.loads(self.SERVED.read_text()) if self.SERVED.exists() else []
        self.SERVED.write_text(json.dumps([o for o in saved if key(o) not in set(map(key, found))] + found, indent=1))
        names = [o["metadata"]["name"] for o in found if o["kind"] == "DynamoGraphDeployment"]
        log(f"stopping {', '.join(names)} (saved in {self.SERVED.relative_to(ROOT)})")
        self.kubectl("delete", "--wait=false", "-f", "-", input=yaml.safe_dump_all(found))
        self.wait_gone(names)

    def restore_served_models(self, timeout=1800):
        """Put back what stop_served_models() took down and wait until it is ready."""
        if not self.SERVED.exists():
            return print("No served model was stopped, so there is nothing to restore.")
        docs = []
        for o in json.loads(self.SERVED.read_text()):
            if self.get(o["kind"], o["metadata"]["name"]):
                print(f"{o['kind']} {o['metadata']['name']} is running already; left as it is")
            else:
                docs.append(o)
        if docs and (others := self.lab_deployments()):
            print(f"Note: {', '.join(others)} is running too. If the GPUs are not enough for both, remove it with ./lab.sh down <feature>")
        names = [o["metadata"]["name"] for o in docs if o["kind"] == "DynamoGraphDeployment"]
        if docs:
            self.apply(docs)
        if names:
            log(f"restoring {', '.join(names)}; loading takes a few minutes")
        start = time.time()
        while waiting := [n for n in names if not (self.pods(n, "frontend") and self.pods(n, *WORKER_TYPES)
                                                   and all(map(is_ready, self.pods(n))))]:
            if time.time() - start > timeout:
                why = [condition(p, "PodScheduled").get("message", "") for n in waiting for p in self.pods(n)]
                raise LabError(f"{', '.join(waiting)} not ready after {timeout}s. {' '.join(filter(None, why))}\n"
                               f"The saved objects are still in {self.SERVED}")
            time.sleep(5)
        self.SERVED.unlink()
        if names:
            log(f"{', '.join(names)}: ready again after {time.time() - start:.0f}s")


def recreatable(obj):
    """A copy without the fields the cluster fills in, so the object can be created again."""
    meta = {k: v for k, v in obj["metadata"].items() if k in ("name", "namespace", "labels", "annotations")}
    notes = meta.get("annotations", {})
    if notes.get("nvidia.com/workload-provider") == "component":
        notes.setdefault("nvidia.com/enable-grove", "false")   # recreate it the same way even if Grove is on by then
    operator_owned = ("last-applied", "workload-provider", "current-worker-hash", "operator-origin-version")
    meta["annotations"] = {k: v for k, v in notes.items() if not any(o in k for o in operator_owned)}
    spec = {k: v for k, v in obj["spec"].items() if k not in ("clusterIP", "clusterIPs")}
    return {"apiVersion": obj["apiVersion"], "kind": obj["kind"], "metadata": meta, "spec": spec}


class Deployment:
    """One deployed variant of a feature, answering at .url."""

    def __init__(self, cluster, feature, env, patch=None):
        self.cluster, self.feature, self.patch = cluster, feature, patch
        self.load(env)

    def load(self, env):
        self.env, self.docs = env, self.cluster.render_feature(self.feature, env)
        self.graph = next(d for d in self.docs if d["kind"] == "DynamoGraphDeployment")
        if self.patch:
            self.patch(self.graph)
        self.name = self.graph["metadata"]["name"]
        self.model = env["MODEL_NAME"]
        self.url = f"http://127.0.0.1:{env['LAB_NODE_PORT']}"
        self.replicas = sum(c.get("replicas", 1) for c in self.graph["spec"]["components"] if c["type"] in WORKER_TYPES)

    def apply(self):
        # Written first, so cleanup() can find the deployment even if the kernel dies.
        (STATE / f"deployed-{self.name}.json").write_text(json.dumps(self.docs))
        self.cluster.apply(self.docs)

    def scale(self, **overrides):
        """Apply the same deployment with other replica counts, and wait."""
        self.load({**self.env, **{k: str(v) for k, v in overrides.items()}})
        self.apply()
        return self.wait()

    def chat(self, prompt, **options):
        return chat(self.url, self.model, prompt, **options)

    def workers(self, *types):
        return self.cluster.pod_names(self.name, *(types or WORKER_TYPES))

    def registered(self):
        """Workers the frontend can route to, from its own metrics."""
        try:
            text = requests.get(self.url + "/metrics", timeout=5).text
        except requests.RequestException:
            return 0
        return int(sum(v for n, l, v in metric_samples(text)
                       if n == "dynamo_frontend_router_workers" and l.get("state") == "available"))

    def check_capture(self):
        """Stop waiting when a snapshot capture has failed: it is not retried."""
        for job in self.cluster.items("snapshotjobs.nvidia.com", "-l", f"{DGD_LABEL}={self.name}"):
            failed = condition(job, "Failed")
            if failed.get("status") == "True":
                tail = self.cluster.kubectl("logs", "-l", "nvidia.com/snapshot-job", "-c", "main", "--tail=15", check=False)
                raise LabError(f"the snapshot capture failed: {failed.get('reason')}: {failed.get('message')}\n{plain(tail)[-1500:]}")

    def wait(self, timeout=1800):
        """Wait until every worker is ready, known to the frontend, and a request succeeds."""
        start, last = time.time(), None
        while True:
            now = self.cluster.pods(self.name)
            ready = [p for p in now if is_ready(p)]
            workers = sum(p["metadata"]["labels"].get(TYPE_LABEL) in WORKER_TYPES for p in ready)
            state = f"{workers}/{self.replicas} workers ready"
            if workers >= self.replicas and len(ready) == len(now):
                registered = self.registered()
                state = f"workers ready, {registered}/{self.replicas} registered with the frontend"
                if registered >= self.replicas:
                    try:
                        self.chat("Say hi.", max_tokens=1, timeout=60)
                        log(f"{self.name}: serving after {time.time() - start:.0f}s")
                        return self
                    except (requests.RequestException, RuntimeError) as e:
                        state = f"waiting for the first successful request ({str(e)[:100]})"
            if state != last:
                log(f"{self.name}: {state}")
                last = state
            for p in now:
                for c in p["status"].get("containerStatuses", []):
                    if c["restartCount"] >= 3:
                        text = plain(self.cluster.kubectl("logs", p["metadata"]["name"], "-c", c["name"], "--previous", check=False))
                        file = STATE / f"crash-{self.name}.log"      # the pod is removed after this, and its log with it
                        file.write_text(text)
                        raise LabError(f"{p['metadata']['name']} keeps crashing: {crash_cause(text)}\nFull log: {file}")
            if self.feature == "snapshot":
                self.check_capture()
            if time.time() - start > timeout:
                why = [f"{p['metadata']['name']}: {condition(p, 'PodScheduled').get('message', 'not ready')}" for p in now if not is_ready(p)]
                raise LabError(f"{self.name} not ready after {timeout}s\n" + "\n".join(why))
            time.sleep(3)

    def delete(self):
        self.cluster.delete(self.docs, self.name)
        (STATE / f"deployed-{self.name}.json").unlink(missing_ok=True)
        log(f"{self.name}: removed")
