"""Lab: what the notebook calls. Checks GPUs and permissions, runs experiments, saves results, always cleans up."""
import inspect
import json
import time
import traceback
from datetime import datetime

import matplotlib.pyplot as plt
import pandas as pd
from IPython.display import Markdown, display

from . import charts, experiments
from .cluster import STATE, Cluster, LabBusy, log, only_user

# feature: (GPUs needed, changes the Dynamo platform)
FEATURES = {
    "kv-routing": (2, False),
    "disagg": (2, False),
    "kv-offload": (1, False),
    "model-express": (2, False),
    "custom-kernels": (1, False),
    "snapshot": (1, True),
    "grove": (2, True),
}


class Skip(Exception):
    """The feature cannot run now; the message says why."""


class Lab:
    """
    model                   the model every section uses (default: MODEL_NAME in config.env)
    stop_served_models      take down models started with dynamo/serve.sh when a section needs their GPU
                            (they stay offline until restore_served_models())
    allow_platform_changes  let snapshot and grove upgrade the platform's Helm release
    settings                any other setting from config.env or a feature.env, for example {"WORKER_GPU_MEM_UTIL": 0.6}
    """

    def __init__(self, model=None, stop_served_models=False, allow_platform_changes=False, settings=None):
        self.cluster = Cluster({**({"MODEL_NAME": model} if model else {}), **(settings or {})})
        self.stop_served, self.allow_platform_changes = stop_served_models, allow_platform_changes
        self.status = {}
        plt.rcParams.update(charts.STYLE)

    def info(self):
        """Show the settings and what is using the GPUs."""
        cfg, (total, held) = self.cluster.cfg, self.cluster.gpus()
        users = f", in use by {', '.join(held)}" if held else ""
        display(Markdown(f"**Model** {cfg['MODEL_NAME']} · **Dynamo** {cfg['DYNAMO_VERSION']} · **NIXL** {cfg['NIXL_PROFILE']} · "
                         f"**GPUs** {total - sum(held.values())} of {total} free{users}"))

    def run(self, feature, **parameters):
        """Run one feature's experiment and save the result. Errors are shown, not raised, so later cells (and the
        restore cell) still run. The parameters are those of the function in experiments.py."""
        try:
            with only_user(feature):
                self._run(feature, parameters)
        except LabBusy as e:
            self.status[feature] = f"skipped: {e}"
            print(f"{feature} skipped: {e}.")

    def _run(self, feature, parameters):
        gpus, platform = FEATURES[feature]
        experiment = getattr(experiments, feature.replace("-", "_"))
        try:
            if platform and not self.allow_platform_changes:
                raise Skip("it changes the Dynamo platform. Create the Lab with allow_platform_changes=True to allow that")
            self.cluster.cleanup()                     # left over from an interrupted run
            if others := self.cluster.lab_deployments():   # checked before a served model is stopped for nothing
                raise Skip(f"{', '.join(others)} is running already. Remove it first with ./lab.sh down <feature>")
            self.make_room(gpus)
            start = time.time()
            data = experiment(self.cluster, **parameters)
            minutes = round((time.time() - start) / 60, 1)
            used = inspect.signature(experiment).bind(self.cluster, **parameters)
            used.apply_defaults()
            data["meta"] = {"model": self.cluster.cfg["MODEL_NAME"], "finished": f"{datetime.now():%Y-%m-%d %H:%M}", "minutes": minutes,
                            "parameters": dict(list(used.arguments.items())[1:])}   # without the cluster
            self.file(feature).write_text(json.dumps(data, indent=1))
            self.status[feature] = "done"
            log(f"{feature}: finished in {minutes} min")
        except Skip as e:
            self.status[feature] = f"skipped: {e}"
            print(f"{feature} skipped: {e}.")
        except Exception as e:
            self.status[feature] = f"FAILED: {(str(e).splitlines() or [type(e).__name__])[0][:200]}"
            traceback.print_exc()
        finally:
            self.cluster.cleanup()

    def make_room(self, gpus):
        """Check that enough GPUs are free; stop served models if that is allowed and would be enough."""
        free = self.cluster.free_gpus()
        if free >= gpus:
            return
        total, held = self.cluster.gpus()
        served = self.cluster.served_models()
        if free + sum(served.values()) >= gpus:
            if self.stop_served:
                return self.cluster.stop_served_models()
            hint = f". Create the Lab with stop_served_models=True to pause {', '.join(served)}"
        else:
            hint = ""
        raise Skip(f"it needs {gpus} free GPUs, and {free} of {total} are free (in use by {', '.join(held) or 'nothing'}){hint}")

    @staticmethod
    def file(feature):
        return STATE / f"{feature}.json"

    def load(self, feature):
        """The last saved result as a dict, or None."""
        return json.loads(self.file(feature).read_text()) if self.file(feature).exists() else None

    def show(self, feature):
        """Draw the last saved result."""
        data = self.load(feature)
        if not data:
            return print(f"No result for {feature} yet.")
        note = "" if self.status.get(feature) == "done" else " (saved earlier, not from this run)"
        settings = ", ".join(f"{k}={v}" for k, v in data["meta"].get("parameters", {}).items())
        print(f"{data['meta']['model']}, measured {data['meta']['finished']}{note}" + (f"\nparameters: {settings}" if settings else ""))
        getattr(charts, feature.replace("-", "_"))(data)

    def cleanup(self):
        """Remove anything this package deployed and did not remove."""
        with only_user("cleanup"):
            self.cluster.cleanup()

    def restore_served_models(self):
        """Clean up, then bring back the models that were stopped to free GPUs."""
        with only_user("restoring the served models"):
            self.cluster.cleanup()
            try:
                self.cluster.grove_off()               # only acts if section 7 was cut short
            except Exception as e:
                print(f"could not switch Grove off: {e}")
            self.cluster.restore_served_models()

    def summary(self):
        """What ran, and one line per measured number."""
        rows = []
        for feature in FEATURES:
            data = self.load(feature)
            for what, base, feat, unit, lower in charts.headline(feature, data) if data else ():
                if base is None or feat is None:
                    continue
                better = (base / feat if lower else feat / base) if base and feat else None
                rows.append({"feature": feature, "measured": what, "baseline": f"{base:,.1f}{unit}", "with the feature": f"{feat:,.1f}{unit}",
                             "result": ("down to none" if lower and base and feat == 0 else "") if better is None else "about the same" if 0.95 < better < 1.05
                             else f"{better:.1f}x better" if better > 1 else f"{1 / better:.1f}x worse",
                             "model": data["meta"]["model"], "when": data["meta"]["finished"]})
        with pd.option_context("display.max_colwidth", None, "display.width", 250):
            display(pd.DataFrame([{"feature": f, "this run": self.status.get(f, "not run")} for f in FEATURES]))
            display(pd.DataFrame(rows) if rows else Markdown("No results yet."))
