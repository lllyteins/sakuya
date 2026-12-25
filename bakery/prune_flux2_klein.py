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


def should_quantize_weight(key: str, ndim: int, last_dim: int, bits: int, group_size: int) -> bool:
    """Only quantize 2D linear projection weights; skip embed_tokens and norm layers."""
    if bits not in (4, 8) or ndim != 2 or last_dim % group_size != 0:
        return False
    if "embed_tokens" in key or "norm" in key or not key.endswith(".weight"):
        return False
    return True


def prune_index_json(index_data: dict, quantized_keys: Iterable[str] = ()) -> dict:
    out = dict(index_data)
    wm = out.get("weight_map")
    qset = set(quantized_keys)
    if isinstance(wm, dict):
        new_wm: dict[str, str] = {}
        for k, shard in wm.items():
            if not should_keep_weight(k):
                continue
            new_wm[k] = shard
            if k in qset and k.endswith(".weight"):
                new_wm[k[:-len(".weight")] + ".scales"] = shard
                new_wm[k[:-len(".weight")] + ".biases"] = shard
        out["weight_map"] = new_wm
    return out


def prune_model_dir(src_dir: Path, dst_dir: Path, bits: int = 4, group_size: int = 64) -> None:
    if not list(src_dir.glob("*.safetensors")) and (src_dir / "text_encoder").is_dir():
        src_dir = src_dir / "text_encoder"
    dst_dir.mkdir(parents=True, exist_ok=True)
    cfg_path = src_dir / "config.json"
    if cfg_path.exists():
        cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
        pruned_cfg = prune_config(cfg)
        pruned_cfg["quantization"] = {"bits": bits, "group_size": group_size}
        (dst_dir / "config.json").write_text(json.dumps(pruned_cfg, indent=2), encoding="utf-8")

    # Lazy import MLX so unit tests work on Linux without Apple Silicon.
    import mlx.core as mx  # type: ignore

    quantized_keys: list[str] = []
    for sf in sorted(src_dir.glob("*.safetensors")):
        weights = mx.load(str(sf))
        kept = {}
        for k, v in weights.items():
            if not should_keep_weight(k):
                continue
            ndim = getattr(v, "ndim", 0)
            last_dim = v.shape[-1] if ndim > 0 else 0
            if should_quantize_weight(k, ndim, last_dim, bits, group_size):
                wq, scales, biases = mx.quantize(v, group_size=group_size, bits=bits)
                kept[k] = wq
                kept[k[:-len(".weight")] + ".scales"] = scales
                kept[k[:-len(".weight")] + ".biases"] = biases
                quantized_keys.append(k)
            else:
                kept[k] = v
        mx.save_safetensors(str(dst_dir / sf.name), kept)

    idx_path = src_dir / "model.safetensors.index.json"
    if idx_path.exists():
        idx = json.loads(idx_path.read_text(encoding="utf-8"))
        (dst_dir / "model.safetensors.index.json").write_text(
            json.dumps(prune_index_json(idx, quantized_keys=quantized_keys), indent=2), encoding="utf-8"
        )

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
