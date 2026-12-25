#!/usr/bin/env python3
"""Convert official hexgrad/Kokoro-82M-v1.1-zh weights into MLX format for NAS distribution."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path

UPSTREAM_REPO = "hexgrad/Kokoro-82M-v1.1-zh"
DEFAULT_OUTPUT_SUBDIR = "kokoro-82m-v1.1-zh"

# PyTorch nn.LSTM state_dict suffixes -> MLX Kokoro LSTM parameter names.
LSTM_KEY_MAP = {
    "weight_ih_l0_reverse": "Wx_backward",
    "weight_hh_l0_reverse": "Wh_backward",
    "bias_ih_l0_reverse": "bias_ih_backward",
    "bias_hh_l0_reverse": "bias_hh_backward",
    "weight_ih_l0": "Wx_forward",
    "weight_hh_l0": "Wh_forward",
    "bias_ih_l0": "bias_ih_forward",
    "bias_hh_l0": "bias_hh_forward",
}


def build_manifest(model_dir: Path, dtype: str = "bf16") -> dict:
    files = []
    for p in sorted(model_dir.rglob("*")):
        if not p.is_file() or p.name == "manifest.json":
            continue
        rel = p.relative_to(model_dir).as_posix()
        h = hashlib.sha256(p.read_bytes()).hexdigest()
        files.append({"name": rel, "size": p.stat().st_size, "sha256": h})
    return {
        "modelId": DEFAULT_OUTPUT_SUBDIR,
        "upstreamRepo": UPSTREAM_REPO,
        "runtime": "mlx",
        "dtype": dtype,
        "sampleRate": 24000,
        "files": files,
    }


def flatten_state_dict(state: dict, prefix: str = "") -> dict:
    """Recursively flatten nested Kokoro PyTorch checkpoints (bert/predictor/decoder/text_encoder)."""
    out: dict = {}
    root = state.get("net", state) if (prefix == "" and isinstance(state.get("net"), dict)) else state
    for k, v in root.items():
        clean_k = k[len("module."):] if k.startswith("module.") else k
        full_k = f"{prefix}.{clean_k}" if prefix else clean_k
        if isinstance(v, dict):
            out.update(flatten_state_dict(v, prefix=full_k))
        elif hasattr(v, "detach") or hasattr(v, "shape"):
            out[full_k] = v
    return out


def mlx_key_and_layout(key: str, ndim: int) -> tuple[str, str] | None:
    """Map one PyTorch Kokoro state-dict entry to its MLX name and memory layout.

    Returns ``(mlx_key, layout)`` where layout is ``"keep"`` or ``"transpose_0_2_1"``;
    ``None`` drops tensors unused by the MLX model (e.g. ``position_ids``).
    """
    if "position_ids" in key:
        return None
    new_key = key[len("module."):] if key.startswith("module.") else key
    if new_key.endswith(".parametrizations.weight.original0"):
        new_key = new_key[: -len(".parametrizations.weight.original0")] + ".weight_g"
    elif new_key.endswith(".parametrizations.weight.original1"):
        new_key = new_key[: -len(".parametrizations.weight.original1")] + ".weight_v"
    if new_key.startswith("text_encoder"):
        if new_key.endswith(".gamma"):
            new_key = new_key[: -len(".gamma")] + ".weight"
        elif new_key.endswith(".beta"):
            new_key = new_key[: -len(".beta")] + ".bias"
    base, dot, suffix = new_key.rpartition(".")
    if dot and suffix in LSTM_KEY_MAP:
        new_key = f"{base}.{LSTM_KEY_MAP[suffix]}"
    layout = "keep"
    if ndim == 3 and (new_key.endswith("weight_v") or new_key.endswith(".weight")):
        # PyTorch Conv1d/ConvWeighted weight_v is (Out, In, Kernel); MLX nn.Conv1d /
        # Kokoro ConvWeighted expects (Out, Kernel, In).
        layout = "transpose_0_2_1"
    return new_key, layout


def convert_kokoro_zh(src_dir: Path, dst_dir: Path, dtype: str = "bf16", dry_run: bool = False) -> Path:
    dst_dir.mkdir(parents=True, exist_ok=True)
    cfg_src = src_dir / "config.json"
    if cfg_src.exists():
        cfg = json.loads(cfg_src.read_text(encoding="utf-8"))
        cfg["mlx_dtype"] = dtype
        cfg["upstream_repo"] = UPSTREAM_REPO
        (dst_dir / "config.json").write_text(json.dumps(cfg, ensure_ascii=False, indent=2), encoding="utf-8")

    if not dry_run:
        # Lazy imports so Linux CI runs validation/unit tests without Apple Silicon MLX/PyTorch.
        import mlx.core as mx  # type: ignore
        import torch  # type: ignore

        target_dtype = mx.bfloat16 if dtype == "bf16" else mx.float16

        def to_mlx(value: object):
            np_arr = value.detach().cpu().numpy() if hasattr(value, "detach") else value
            return mx.array(np_arr)

        def cast(arr):
            return arr.astype(target_dtype) if arr.dtype == mx.float32 else arr

        checkpoints = sorted(
            p for p in src_dir.rglob("*") if p.is_file() and p.suffix in {".pt", ".pth"}
        )
        if not checkpoints:
            raise RuntimeError(f"No .pt/.pth checkpoints found in {src_dir}")
        for pt_file in checkpoints:
            state = torch.load(str(pt_file), map_location="cpu", weights_only=True)
            rel = pt_file.relative_to(src_dir)
            out_path = dst_dir / rel.with_suffix(".safetensors")
            out_path.parent.mkdir(parents=True, exist_ok=True)
            mlx_weights = {}
            if isinstance(state, dict):
                flat = flatten_state_dict(state)
                if not flat:
                    raise RuntimeError(f"No tensor weights extracted from {pt_file}")
                for k, v in flat.items():
                    mapped = mlx_key_and_layout(k, len(getattr(v, "shape", ())))
                    if mapped is None:
                        continue
                    new_key, layout = mapped
                    arr = to_mlx(v)
                    if layout == "transpose_0_2_1":
                        arr = mx.transpose(arr, (0, 2, 1))
                    mlx_weights[new_key] = cast(arr)
                if not mlx_weights:
                    raise RuntimeError(f"No tensor weights extracted from {pt_file}")
            elif hasattr(state, "detach") or hasattr(state, "shape"):
                # voices/*.pt is a bare style Tensor; mlx-audio expects {"voice": tensor}.
                mlx_weights["voice"] = cast(to_mlx(state))
            else:
                raise RuntimeError(f"Unexpected checkpoint format in {pt_file}")
            mx.save_safetensors(str(out_path), mlx_weights)

    manifest = build_manifest(dst_dir, dtype=dtype)
    (dst_dir / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
    return dst_dir


def main() -> None:
    parser = argparse.ArgumentParser(description="Convert hexgrad/Kokoro-82M-v1.1-zh to MLX weights for NAS")
    parser.add_argument("--src", required=True, type=Path, help="Local checkout of hexgrad/Kokoro-82M-v1.1-zh")
    parser.add_argument("--dst", required=True, type=Path, help="Output dir (e.g. /volume_hdd/family_ai/models/kokoro-82m-v1.1-zh)")
    parser.add_argument("--dtype", default="bf16", choices=["bf16", "fp16"])
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    out = convert_kokoro_zh(args.src, args.dst, dtype=args.dtype, dry_run=args.dry_run)
    print(f"Converted Kokoro-82M-v1.1-zh -> {out}")


if __name__ == "__main__":
    main()
