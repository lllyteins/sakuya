#!/usr/bin/env python3
"""Prune FLUX.2 [klein] 4B Qwen3-4B text encoder: drop layers 28-36 & lm_head (keep 0..27 for taps 9, 18, 27)."""

from __future__ import annotations

import argparse
import json
import re
from pathlib import Path
from typing import Iterable

LAYER_RE = re.compile(r"(?:^|\.)layers\.(\d+)\.")
MAX_KEPT_LAYER = 27  # FLUX.2 klein taps hidden states at layers 9, 18, 27 (0-indexed).


def should_keep_weight(key: str) -> bool:
    """Return False for lm_head and transformer layers > 27."""
    if key == "lm_head.weight" or key.startswith("lm_head."):
        return False
    m = LAYER_RE.search(key)
    if m and int(m.group(1)) > MAX_KEPT_LAYER:
        return False
    return True


def filter_weight_keys(keys: Iterable[str]) -> list[str]:
    return [k for k in keys if should_keep_weight(k)]


def prune_config(cfg: dict) -> dict:
    out = dict(cfg)
    out["num_hidden_layers"] = MAX_KEPT_LAYER + 1
    out["flux2_tap_layers"] = [9, 18, 27]
    out["pruned_lm_head"] = True
    return out


def prune_index_json(index_data: dict) -> dict:
    out = dict(index_data)
    wm = out.get("weight_map")
    if isinstance(wm, dict):
        out["weight_map"] = {k: v for k, v in wm.items() if should_keep_weight(k)}
    return out


def prune_model_dir(src_dir: Path, dst_dir: Path, bits: int = 4, group_size: int = 64) -> None:
    dst_dir.mkdir(parents=True, exist_ok=True)
    cfg_path = src_dir / "config.json"
    if cfg_path.exists():
        cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
        pruned_cfg = prune_config(cfg)
        pruned_cfg["quantization"] = {"bits": bits, "group_size": group_size}
        (dst_dir / "config.json").write_text(json.dumps(pruned_cfg, indent=2), encoding="utf-8")

    idx_path = src_dir / "model.safetensors.index.json"
    if idx_path.exists():
        idx = json.loads(idx_path.read_text(encoding="utf-8"))
        (dst_dir / "model.safetensors.index.json").write_text(
            json.dumps(prune_index_json(idx), indent=2), encoding="utf-8"
        )

    # Lazy import MLX so unit tests work on Linux without Apple Silicon.
    import mlx.core as mx  # type: ignore

    for sf in sorted(src_dir.glob("*.safetensors")):
        weights = mx.load(str(sf))
        kept = {}
        for k, v in weights.items():
            if not should_keep_weight(k):
                continue
            if bits in (4, 8) and getattr(v, "ndim", 0) == 2 and v.shape[-1] % group_size == 0:
                wq, scales, biases = mx.quantize(v, group_size=group_size, bits=bits)
                kept[k] = wq
                kept[k.replace(".weight", ".scales")] = scales
                kept[k.replace(".weight", ".biases")] = biases
            else:
                kept[k] = v
        mx.save_safetensors(str(dst_dir / sf.name), kept)

    print(f"Pruned & quantized FLUX.2 klein text encoder -> {dst_dir} (layers=0..{MAX_KEPT_LAYER}, bits={bits})")


def main() -> None:
    parser = argparse.ArgumentParser(description="Prune FLUX.2 klein Qwen3-4B encoder layers 28-36 and lm_head")
    parser.add_argument("--src", required=True, type=Path)
    parser.add_argument("--dst", required=True, type=Path)
    parser.add_argument("--bits", type=int, default=4)
    args = parser.parse_args()
    prune_model_dir(args.src, args.dst, bits=args.bits)


if __name__ == "__main__":
    main()
