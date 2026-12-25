#!/usr/bin/env python3
"""Extract 512-d L2-normalized float32 face anchors via InsightFace for FamilyPocket."""

from __future__ import annotations

import argparse
import base64
import json
import math
import struct
import time
from pathlib import Path
from typing import Sequence

EMBEDDING_DIM = 512


def l2_normalize(vec: Sequence[float]) -> list[float]:
    if len(vec) != EMBEDDING_DIM:
        raise ValueError(f"Expected {EMBEDDING_DIM}-d embedding, got {len(vec)}")
    norm = math.sqrt(sum(x * x for x in vec))
    if norm == 0.0:
        raise ValueError("Zero-norm embedding cannot be normalized")
    return [x / norm for x in vec]


def pack_embedding_f32(vec: Sequence[float]) -> bytes:
    normed = l2_normalize(vec)
    return struct.pack(f"<{EMBEDDING_DIM}f", *normed)


def _load_bgr_image(image_path: Path):
    import cv2  # type: ignore
    import numpy as np  # type: ignore

    img = cv2.imread(str(image_path))
    if img is not None:
        return img
    # Fallback for iPhone .heic / .heif images via Pillow + pillow_heif.
    try:
        import pillow_heif  # type: ignore
        pillow_heif.register_heif_opener()
    except ImportError:
        pass
    from PIL import Image  # type: ignore

    rgb = np.asarray(Image.open(image_path).convert("RGB"))
    return cv2.cvtColor(rgb, cv2.COLOR_RGB2BGR)


def extract_embedding_insightface(image_path: Path) -> list[float]:
    from insightface.app import FaceAnalysis  # type: ignore

    app = FaceAnalysis(name="buffalo_sc", providers=["CoreMLExecutionProvider", "CPUExecutionProvider"])
    app.prepare(ctx_id=0, det_size=(640, 640))
    img = _load_bgr_image(image_path)
    faces = app.get(img)
    if not faces:
        raise RuntimeError(f"No face detected in {image_path}")
    # Pick the largest face bounding box.
    best = max(faces, key=lambda f: (f.bbox[2] - f.bbox[0]) * (f.bbox[3] - f.bbox[1]))
    return [float(x) for x in best.embedding]


def pack_anchors_bin(records: Sequence[dict]) -> bytes:
    """Packs multiple anchor records into compact binary face_anchors.bin (<50 KB for a family)."""
    chunks = [b"FPFA", struct.pack("<I", len(records))]
    for rec in records:
        meta = json.dumps({
            "anchor_id": rec["anchor_id"],
            "person_id": rec["person_id"],
            "display_name": rec["display_name"],
            "age_stage_tag": rec.get("age_stage_tag"),
        }, ensure_ascii=False).encode("utf-8")
        emb = base64.b64decode(rec["embedding_f32_b64"])
        chunks.append(struct.pack("<H", len(meta)) + meta + emb)
    return b"".join(chunks)


def unpack_anchors_bin(data: bytes) -> list[dict]:
    """Reads existing FPFA binary records so incremental runs merge instead of overwriting."""
    if len(data) < 8 or data[:4] != b"FPFA":
        return []
    count = struct.unpack("<I", data[4:8])[0]
    offset = 8
    emb_bytes = EMBEDDING_DIM * 4
    records: list[dict] = []
    for _ in range(count):
        if offset + 2 > len(data):
            break
        meta_len = struct.unpack("<H", data[offset : offset + 2])[0]
        offset += 2
        meta = json.loads(data[offset : offset + meta_len].decode("utf-8"))
        offset += meta_len
        emb = data[offset : offset + emb_bytes]
        offset += emb_bytes
        meta["embedding_f32_b64"] = base64.b64encode(emb).decode("ascii")
        records.append(meta)
    return records


def upload_to_nas(nas_url: str, token: str, records: Sequence[dict]) -> None:
    import urllib.request

    req = urllib.request.Request(
        nas_url.rstrip("/") + "/family/v1/admin/import",
        data=json.dumps({"face_anchors": list(records)}).encode("utf-8"),
        headers={"Content-Type": "application/json", "Authorization": f"Bearer {token}"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        if resp.status >= 300:
            raise RuntimeError(f"NAS import failed: HTTP {resp.status}")


def main() -> None:
    parser = argparse.ArgumentParser(description="Extract 512-d L2 float32 face anchor record")
    parser.add_argument("--image", required=True, type=Path)
    parser.add_argument("--person-id", required=True, choices=["husband", "wife", "baby"])
    parser.add_argument("--display-name", required=True)
    parser.add_argument("--age-stage-tag", default=None, help="Baby stage tag, e.g. day_20")
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--pack-bin", type=Path, default=None, help="Optional face_anchors.bin output path (merges if exists)")
    parser.add_argument("--nas-url", default=None, help="Optional NAS hub URL for direct import")
    parser.add_argument("--token", default="", help="Device Bearer token for NAS upload")
    args = parser.parse_args()

    emb = extract_embedding_insightface(args.image)
    raw = pack_embedding_f32(emb)
    record = {
        "anchor_id": f"{args.person_id}_{int(time.time())}",
        "person_id": args.person_id,
        "display_name": args.display_name,
        "age_stage_tag": args.age_stage_tag,
        "embedding_f32_b64": base64.b64encode(raw).decode("ascii"),
        "created_at_ms": int(time.time() * 1000),
        "active": 1,
    }
    args.output.write_text(json.dumps(record, ensure_ascii=False, indent=2), encoding="utf-8")
    if args.pack_bin:
        existing = unpack_anchors_bin(args.pack_bin.read_bytes()) if args.pack_bin.exists() else []
        by_id = {r["anchor_id"]: r for r in existing}
        by_id[record["anchor_id"]] = record
        args.pack_bin.write_bytes(pack_anchors_bin(list(by_id.values())))
    if args.nas_url:
        upload_to_nas(args.nas_url, args.token, [record])
    print(f"Extracted {len(raw)}-byte face anchor -> {args.output}")


if __name__ == "__main__":
    main()
