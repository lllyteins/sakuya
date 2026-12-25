#!/usr/bin/env python3
"""Convert official hexgrad/Kokoro-82M-v1.1-zh weights into MLX format for NAS distribution."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path

UPSTREAM_REPO = "hexgrad/Kokoro-82M-v1.1-zh"
DEFAULT_OUTPUT_SUBDIR = "kokoro-82m-v1.1-zh"


def build_manifest(model_dir: Path, dtype: str = "bf16") -> dict:
    files = []
    for p in sorted(model_dir.iterdir()):
        if not p.is_file() or p.name == "manifest.json":
            continue
        h = hashlib.sha256(p.read_bytes()).hexdigest()
        files.append({"name": p.name, "size": p.stat().st_size, "sha256": h})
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
        for pt_file in sorted(src_dir.glob("*.pth")) + sorted(src_dir.glob("*.pt")):
            state = torch.load(str(pt_file), map_location="cpu", weights_only=True)
            if not isinstance(state, dict):
                raise RuntimeError(f"Unexpected checkpoint format in {pt_file}")
            flat = flatten_state_dict(state)
            mlx_weights = {}
            for k, v in flat.items():
                np_arr = v.detach().cpu().numpy() if hasattr(v, "detach") else v
                arr = mx.array(np_arr)
                mlx_weights[k] = arr.astype(target_dtype) if arr.dtype == mx.float32 else arr
            if not mlx_weights:
                raise RuntimeError(f"No tensor weights extracted from {pt_file}")
            mx.save_safetensors(str(dst_dir / f"{pt_file.stem}.safetensors"), mlx_weights)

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
