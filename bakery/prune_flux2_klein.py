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


def prune_model_dir(src_dir: Path, dst_dir: Path, bits: int = 4) -> None:
    dst_dir.mkdir(parents=True, exist_ok=True)
    cfg_path = src_dir / "config.json"
    if cfg_path.exists():
        cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
        (dst_dir / "config.json").write_text(json.dumps(prune_config(cfg), indent=2), encoding="utf-8")

    # Lazy import MLX so unit tests work on Linux without Apple Silicon.
    import mlx.core as mx  # type: ignore

    for sf in sorted(src_dir.glob("*.safetensors")):
        weights = mx.load(str(sf))
        kept = {k: v for k, v in weights.items() if should_keep_weight(k)}
        mx.save_safetensors(str(dst_dir / sf.name), kept)

    print(f"Pruned FLUX.2 klein text encoder -> {dst_dir} (layers=0..{MAX_KEPT_LAYER}, bits={bits})")


def main() -> None:
    parser = argparse.ArgumentParser(description="Prune FLUX.2 klein Qwen3-4B encoder layers 28-36 and lm_head")
    parser.add_argument("--src", required=True, type=Path)
    parser.add_argument("--dst", required=True, type=Path)
    parser.add_argument("--bits", type=int, default=4)
    args = parser.parse_args()
    prune_model_dir(args.src, args.dst, bits=args.bits)


if __name__ == "__main__":
    main()
