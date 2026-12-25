#!/usr/bin/env python3
"""Unit tests for Mac bakery offline preparation scripts."""

import json
import math
import struct
import tempfile
import unittest
import wave
from pathlib import Path

from convert_kokoro_zh_mlx import UPSTREAM_REPO, convert_kokoro_zh
from encode_voicepack import REQUIRED_EMOTIONS, build_voicepack, validate_wav
from extract_face_anchors import EMBEDDING_DIM, l2_normalize, pack_embedding_f32
from prune_flux2_klein import filter_weight_keys, prune_config
from wechat_coldstart import is_noise_message, segment_messages


def _write_silence_wav(path: Path, duration_sec: float, sr: int = 24000) -> None:
    frames = int(duration_sec * sr)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        wf.writeframes(b"\x00\x00" * frames)


class BakeryTests(unittest.TestCase):
    def test_wechat_segmentation_and_noise(self) -> None:
        self.assertTrue(is_noise_message("哈哈哈"))
        self.assertTrue(is_noise_message("[表情]"))
        self.assertFalse(is_noise_message("宝宝今天换了S码尿不湿"))

        base = 1700000000000
        msgs = [
            {"text": "嗯嗯", "timestamp_ms": base},
            {"text": "买了伊可新", "timestamp_ms": base + 1000},
            {"text": "放客厅抽屉了", "timestamp_ms": base + 5 * 60 * 1000},
            {"text": "晚上八点喂奶120ml", "timestamp_ms": base + 45 * 60 * 1000},
        ]
        segs = segment_messages(msgs)
        self.assertEqual(len(segs), 2)
        self.assertEqual(len(segs[0]), 2)
        self.assertEqual(len(segs[1]), 1)

    def test_voicepack_duration_guard_and_manifest(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            in_dir = Path(tmp) / "wavs"
            out_dir = Path(tmp) / "out"
            in_dir.mkdir()
            for emo in REQUIRED_EMOTIONS:
                _write_silence_wav(in_dir / f"{emo}.wav", 4.0)

            vp = build_voicepack(in_dir, out_dir, "mom", "妈妈", dry_run=True)
            manifest = json.loads((vp / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(manifest["model"], "Qwen3-TTS-12Hz-0.6B")
            self.assertEqual(manifest["sampleRate"], 24000)
            self.assertEqual(len(manifest["emotions"]), 5)

            too_long = in_dir / "bad.wav"
            _write_silence_wav(too_long, 5.2)
            with self.assertRaises(ValueError):
                validate_wav(too_long)

    def test_prune_flux2_klein_layers(self) -> None:
        keys = [
            "model.embed_tokens.weight",
            "model.layers.9.self_attn.q_proj.weight",
            "model.layers.18.mlp.down_proj.weight",
            "model.layers.27.input_layernorm.weight",
            "model.layers.28.self_attn.q_proj.weight",
            "model.layers.35.mlp.up_proj.weight",
            "lm_head.weight",
        ]
        kept = filter_weight_keys(keys)
        self.assertEqual(len(kept), 4)
        self.assertNotIn("lm_head.weight", kept)
        self.assertNotIn("model.layers.28.self_attn.q_proj.weight", kept)

        cfg = prune_config({"num_hidden_layers": 36})
        self.assertEqual(cfg["num_hidden_layers"], 28)
        self.assertEqual(cfg["flux2_tap_layers"], [9, 18, 27])

    def test_face_anchor_l2_pack(self) -> None:
        raw = [3.0, 4.0] + [0.0] * (EMBEDDING_DIM - 2)
        normed = l2_normalize(raw)
        self.assertAlmostEqual(math.sqrt(sum(x * x for x in normed)), 1.0, places=5)
        packed = pack_embedding_f32(raw)
        self.assertEqual(len(packed), EMBEDDING_DIM * 4)
        first, second = struct.unpack("<2f", packed[:8])
        self.assertAlmostEqual(first, 0.6, places=5)
        self.assertAlmostEqual(second, 0.8, places=5)

    def test_convert_kokoro_zh_mlx(self) -> None:
        from convert_kokoro_zh_mlx import flatten_state_dict

        class _FakeTensor:
            shape = (2, 2)

        nested = {
            "bert": {"module.embeddings.weight": _FakeTensor()},
            "decoder": {"conv.weight": _FakeTensor()},
        }
        flat = flatten_state_dict(nested)
        self.assertIn("bert.embeddings.weight", flat)
        self.assertIn("decoder.conv.weight", flat)
        self.assertEqual(len(flat), 2)

        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "src"
            dst = Path(tmp) / "dst"
            src.mkdir()
            (src / "config.json").write_text(json.dumps({"vocab_size": 178}), encoding="utf-8")
            out = convert_kokoro_zh(src, dst, dtype="bf16", dry_run=True)
            manifest = json.loads((out / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(manifest["upstreamRepo"], UPSTREAM_REPO)
            self.assertEqual(manifest["sampleRate"], 24000)
            self.assertEqual(manifest["dtype"], "bf16")


if __name__ == "__main__":
    unittest.main()
