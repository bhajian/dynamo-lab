"""Triton RMSNorm (plain and fused residual-add), wrapped as opaque torch custom ops.

torch.compile only sees the custom op (shapes come from register_fake), so the op survives vLLM's
piecewise compilation, the AOT compile cache and CUDA-graph capture. The Python body below runs
whenever the op actually executes eagerly or is captured; CUDA-graph replays do not re-enter Python.

Numerics follow vllm/ir/ops/layernorm.py: fp32 accumulate, (x + residual) rounded to the input dtype
as the new residual, normalised value cast to the weight dtype before the weight multiply.
"""

import torch
import triton
import triton.language as tl

from . import log

MAX_HIDDEN = 32768  # one row per program, held in registers; wider rows use vLLM's own path (oot.py)

_calls = {"rms_norm": 0, "fused_add_rms_norm": 0}
_checked = set()


@triton.jit
def _rms_norm_fwd(
    X, R, W, Y, RO,
    stride_xa, stride_xb, B, stride_r, stride_y, stride_ro,
    N, eps,
    HAS_RESIDUAL: tl.constexpr,
    HAS_WEIGHT: tl.constexpr,
    BLOCK_N: tl.constexpr,
):
    row = tl.program_id(0).to(tl.int64)
    cols = tl.arange(0, BLOCK_N)
    mask = cols < N
    # x may be a strided (tokens, heads, head_dim) view (Qwen3 q_norm/k_norm on a slice of qkv): row r is
    # (r // B, r % B), so no copy is needed. Outputs are contiguous.
    x_ptr = X + (row // B) * stride_xa + (row % B) * stride_xb
    x = tl.load(x_ptr + cols, mask=mask, other=0.0).to(tl.float32)
    if HAS_RESIDUAL:
        r = tl.load(R + row * stride_r + cols, mask=mask, other=0.0).to(tl.float32)
        x = x + r
        tl.store(RO + row * stride_ro + cols, x.to(RO.dtype.element_ty), mask=mask)
    var = tl.sum(x * x, axis=0) / N
    y = x * tl.rsqrt(var + eps)
    if HAS_WEIGHT:
        w = tl.load(W + cols, mask=mask, other=0.0)
        # torch's x.to(w.dtype) * w: round to the weight dtype, multiply in fp32, round again
        y = (y.to(w.dtype).to(tl.float32) * w.to(tl.float32)).to(w.dtype)
    tl.store(Y + row * stride_y + cols, y.to(Y.dtype.element_ty), mask=mask)


def _rows(t: torch.Tensor, n: int) -> torch.Tensor:
    t2 = t.reshape(-1, n)
    return t2 if t2.stride(-1) == 1 else t2.contiguous()


def _rows3(t: torch.Tensor, n: int) -> torch.Tensor:
    """(A, B, n) view of t with unit last stride: (tokens, heads, head_dim) stays a view."""
    t3 = t.reshape(-1, t.shape[-2] if t.dim() >= 3 else 1, n)
    return t3 if t3.stride(-1) == 1 else t3.contiguous()


def reference(x, residual, weight, eps):
    """vLLM's native math (vllm/ir/ops/layernorm.py), used for the one-time self-check."""
    xf = x.float()
    res_out = None
    if residual is not None:
        xf = xf + residual.float()
        res_out = xf.to(x.dtype)
    y = xf * torch.rsqrt(xf.pow(2).mean(dim=-1, keepdim=True) + eps)
    if weight is not None:
        y = y.to(weight.dtype) * weight
    return y.to(x.dtype), res_out


def _self_check(name, x, residual, weight, eps, y, ro):
    """First real call of each op: compare (up to 64 tokens) with the reference and log the error once."""
    shape = tuple(x.shape)
    x, y = x[:64], y[:64]
    residual = residual[:64] if residual is not None else None
    ro = ro[:64] if ro is not None else None
    ref_y, ref_ro = reference(x, residual, weight, eps)
    err = (y.float() - ref_y.float()).abs().max().item()
    ok = torch.allclose(y.float(), ref_y.float(), atol=2e-2, rtol=2e-2)
    if ro is not None:
        err = max(err, (ro.float() - ref_ro.float()).abs().max().item())
        ok = ok and torch.allclose(ro.float(), ref_ro.float(), atol=2e-2, rtol=2e-2)
    log(f"triton {name} first call: shape={shape} dtype={x.dtype} "
        f"max_abs_err_vs_native={err:.3g} {'OK' if ok else 'MISMATCH'}")


def _launch(name, x, residual, weight, eps):
    n = x.shape[-1]
    x3 = _rows3(x, n)
    rows = x3.shape[0] * x3.shape[1]
    y = torch.empty(x.shape, dtype=x.dtype, device=x.device)
    ro = torch.empty(x.shape, dtype=x.dtype, device=x.device) if residual is not None else None
    if rows > 0:
        y2 = y.view(-1, n)
        r2 = _rows(residual, n) if residual is not None else y2
        ro2 = ro.view(-1, n) if ro is not None else y2
        block_n = triton.next_power_of_2(n)
        _rms_norm_fwd[(rows,)](
            x3, r2, weight if weight is not None else y2, y2, ro2,
            x3.stride(0), x3.stride(1), x3.shape[1], r2.stride(0), y2.stride(0), ro2.stride(0),
            n, eps,
            HAS_RESIDUAL=residual is not None,
            HAS_WEIGHT=weight is not None,
            BLOCK_N=block_n,
            num_warps=min(max(block_n // 256, 1), 16),
        )
        _calls[name] += 1
        c = _calls[name]
        capturing = x.is_cuda and torch.cuda.is_current_stream_capturing()
        if name not in _checked and not capturing:  # .item() is not allowed during graph capture
            _checked.add(name)
            _self_check(name, x, residual, weight, eps, y, ro)
        elif c in (10, 100, 1000, 10000, 100000, 1000000):
            log(f"triton {name} calls={c} (eager + graph-capture calls; CUDA-graph replays are not counted)")
    return y, ro


@torch.library.custom_op("dynamo_lab::rms_norm", mutates_args=())
def rms_norm(x: torch.Tensor, weight: torch.Tensor | None, epsilon: float) -> torch.Tensor:
    return _launch("rms_norm", x, None, weight, epsilon)[0]


@rms_norm.register_fake
def _(x, weight, epsilon):
    return torch.empty_like(x, memory_format=torch.contiguous_format)


@torch.library.custom_op("dynamo_lab::fused_add_rms_norm", mutates_args=())
def fused_add_rms_norm(
    x: torch.Tensor, residual: torch.Tensor, weight: torch.Tensor | None, epsilon: float
) -> tuple[torch.Tensor, torch.Tensor]:
    return _launch("fused_add_rms_norm", x, residual, weight, epsilon)


@fused_add_rms_norm.register_fake
def _(x, residual, weight, epsilon):
    return (torch.empty_like(x, memory_format=torch.contiguous_format),
            torch.empty_like(x, memory_format=torch.contiguous_format))
