"""The out-of-tree replacement for vLLM's RMSNorm layer.

CustomOp.__new__ instantiates LabRMSNorm wherever a model builds RMSNorm(...) (the exact class; vLLM
subclasses such as GemmaRMSNorm keep their own kernels). Qwen3 uses it for input_layernorm,
post_attention_layernorm (both with the fused residual add), q_norm, k_norm and the final norm.

Why forward_native: in vLLM 0.33 RMSNorm.forward_cuda just calls self.forward_native (unless
VLLM_BATCH_INVARIANT), and forward_native is also what runs when the op is disabled, which is the
default under Inductor (custom_ops=["none"]). Overriding it covers both, so no --compilation-config
"custom_ops" entry is needed. This body is traced by torch.compile: no logging or Python state here.
"""

import torch
from vllm import envs
from vllm.model_executor.layers.layernorm import RMSNorm
from vllm.platforms import current_platform

from . import log
from . import ops

_init_logged = False


class LabRMSNorm(RMSNorm):
    def __init__(self, *args, **kwargs):
        global _init_logged
        super().__init__(*args, **kwargs)
        # Decide once, outside the traced forward: cases the kernel does not cover go to vLLM's path.
        self.lab_triton = (
            current_platform.is_cuda()
            and self.variance_size_override is None
            and not envs.VLLM_BATCH_INVARIANT
            and self.hidden_size <= ops.MAX_HIDDEN
        )
        if not _init_logged:
            _init_logged = True
            log(f"LabRMSNorm in use (hidden_size={self.hidden_size}, eps={self.variance_epsilon}, "
                f"triton={self.lab_triton})")

    def forward_native(self, x: torch.Tensor, residual: torch.Tensor | None = None):
        if not self.lab_triton:
            return super().forward_native(x, residual)
        if residual is None:
            w = self.weight.data if self.pass_weight else None
            return torch.ops.dynamo_lab.rms_norm(x, w, self.variance_epsilon)
        w = self.weight.data if self.pass_weight_add else None
        return torch.ops.dynamo_lab.fused_add_rms_norm(x, residual, w, self.variance_epsilon)
