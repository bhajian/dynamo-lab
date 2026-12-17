"""dynamo-lab-kernels: a vLLM general plugin that swaps vLLM's RMSNorm for a Triton kernel.

Shipped as plain source in a ConfigMap (features/custom-kernels/00-kernel-plugin.yaml) together with a
minimal dynamo_lab_kernels-0.1.0.dist-info, mounted on PYTHONPATH. importlib.metadata finds the
dist-info there, so vLLM discovers the entry point (group vllm.general_plugins) without a pip install.

vllm.plugins.load_general_plugins() calls register() once in every vLLM process: the dynamo.vllm
process (while it builds its argument parser), the EngineCore process and every GPU worker.
"""

import os
import sys

TAG = "[dynamo-lab-kernels]"
_registered = False


def log(msg: str) -> None:
    # Plain stderr + flush, so the line shows in `kubectl logs` whatever logging config vLLM/Dynamo use.
    print(f"{TAG} {msg} pid={os.getpid()}", file=sys.stderr, flush=True)


def register() -> None:
    global _registered
    if _registered:
        return
    _registered = True
    try:
        from vllm.model_executor.custom_op import op_registry_oot
        from vllm.model_executor.layers.layernorm import RMSNorm

        from .oot import LabRMSNorm  # also registers torch.ops.dynamo_lab.* (ops.py)

        if "RMSNorm" not in op_registry_oot:
            # Registry key = the in-tree class name "RMSNorm": CustomOp.__new__ looks up cls.__name__.
            # (Passing name="rms_norm" would register a key nothing ever looks up.)
            RMSNorm.register_oot(LabRMSNorm)
        log("registered OOT RMSNorm -> dynamo_lab_kernels.oot.LabRMSNorm (Triton)")
    except Exception as e:  # keep serving with vLLM's own kernels; the test reports the missing kernel
        log(f"FAILED to register: {type(e).__name__}: {e}")
        import traceback

        traceback.print_exc()
