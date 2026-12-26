#!/usr/bin/env python3
"""Unit tests for Mac bakery offline preparation scripts."""

import io
import json
import math
import struct
import sys
import tarfile
import tempfile
import threading
import types
import unittest
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

from convert_kokoro_zh_mlx import (
    UPSTREAM_REPO,
    build_manifest,
    convert_kokoro_zh,
    flatten_state_dict,
    mlx_key_and_layout,
)
from encode_voicepack import (
    REQUIRED_EMOTIONS,
    _encode_with_mlx_qwen3_tts,
    build_voicepack,
    encode_voice_tensors,
    upload_voicepack_to_nas,
    validate_wav,
)
from extract_face_anchors import EMBEDDING_DIM, l2_normalize, pack_embedding_f32
from prune_flux2_klein import filter_weight_keys, prune_config
from wechat_coldstart import (
    is_noise_message,
    prepare_coldstart_payload,
    segment_messages,
    upload_coldstart_to_nas,
)


class _FakeArray:
    def __init__(self, shape):
        self.shape = tuple(shape)

    @property
    def ndim(self):
        return len(self.shape)

    def __getitem__(self, index):
        if isinstance(index, tuple):
            dims = []
            for item in index:
                if item is None:
                    dims.append(1)
                elif isinstance(item, slice):
                    dims.append(self.shape[0])
                else:
                    dims.append(1)
            return _FakeArray(dims)
        return _FakeArray((1,))


class _FakeMx:
    float32 = "float32"

    def array(self, values, dtype=None):
        return _FakeArray((len(values),))


class _FakeTokenizer:
    def __init__(self):
        self.inputs = []

    def encode(self, audio):
        self.inputs.append(audio)
        return _FakeArray((1, 16, 4))


class _ExtractTtsModel:
    def __init__(self):
        self.speech_tokenizer = _FakeTokenizer()
        self.extract_calls = []

    def extract_speaker_embedding(self, audio, sr=24000):
        self.extract_calls.append((audio, sr))
        return _FakeArray((1, 256))


class _SpeakerOnlyTtsModel:
    def __init__(self):
        self.speech_tokenizer = _FakeTokenizer()
        self.speaker_inputs = []

    def speaker_encoder(self, mels):
        self.speaker_inputs.append(mels)
        return _FakeArray((1, 256))


class _NoEncoderTtsModel:
    def __init__(self):
        self.speech_tokenizer = _FakeTokenizer()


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

    def test_wechat_coldstart_upload_fills_required_nas_fields(self) -> None:
        merged = {
            "facts": [
                {"title": "宝宝维生素", "body_text": "每天吃伊可新", "quote": "给宝宝吃伊可新"},
                {"card_id": "fixed-card", "kind": "preference", "title": "固定卡片", "body_text": "保留原 id"},
            ],
            "episodes": [
                {"title": "取快递", "body_text": "取件码 8848", "keywords": ["取件码"], "quote": "取件码8848"},
            ],
            "lexicon": [
                {"term": "伊可新", "pinyin": "Yī Kě Xīn", "wrong_aliases": ["一棵心"]},
                {"term": "取件码", "pinyin_norm": "qu jian ma"},
                {"term": "无拼音", "category": "custom"},
            ],
        }
        body = prepare_coldstart_payload(merged)
        self.assertEqual(len(body["cards"]), 3)
        kinds = [c["kind"] for c in body["cards"]]
        self.assertEqual(kinds, ["fact", "preference", "episode"])
        self.assertEqual(body["cards"][1]["card_id"], "fixed-card")
        self.assertTrue(body["cards"][0]["card_id"].startswith("wechat_fact_"))
        self.assertTrue(body["cards"][2]["card_id"].startswith("wechat_episode_"))
        self.assertEqual(body["cards"][0]["evidence_json"], '[{"quote": "给宝宝吃伊可新"}]')
        self.assertEqual(body["cards"][2]["keywords_json"], '["取件码"]')
        # Deterministic across repeated normalization of the same distilled data.
        self.assertEqual(body, prepare_coldstart_payload(merged))

        lex = body["lexicon"]
        self.assertEqual(len(lex), 3)
        self.assertEqual(lex[0]["pinyin_norm"], "yikexin")
        self.assertEqual(lex[0]["wrong_aliases"], '["一棵心"]')
        self.assertEqual(lex[1]["pinyin_norm"], "qujianma")
        self.assertTrue(lex[2]["pinyin_norm"])
        self.assertEqual(lex[2]["pinyin_norm"], prepare_coldstart_payload(merged)["lexicon"][2]["pinyin_norm"])

        sent = {}

        class _Resp:
            status = 200

            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

        resp = _Resp()
        resp.read = lambda: b"{}"
        def fake_urlopen(req, timeout=60):
            sent["url"] = req.full_url
            sent["body"] = json.loads(req.data.decode("utf-8"))
            return resp

        with mock.patch("wechat_coldstart.urllib.request.urlopen", side_effect=fake_urlopen):
            upload_coldstart_to_nas("http://nas.local:8090", "tok", merged)
        self.assertEqual(sent["url"], "http://nas.local:8090/family/v1/admin/import")
        self.assertEqual(len(sent["body"]["cards"]), 3)
        self.assertTrue(all(c["card_id"] and c["kind"] for c in sent["body"]["cards"]))
        self.assertTrue(all(l["pinyin_norm"] for l in sent["body"]["lexicon"]))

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

    def test_kokoro_weight_key_and_layout_conversion(self) -> None:
        self.assertEqual(
            mlx_key_and_layout("text_encoder.lstm.weight_ih_l0_reverse", 2),
            ("text_encoder.lstm.Wx_backward", "keep"),
        )
        self.assertEqual(
            mlx_key_and_layout("text_encoder.lstm.weight_hh_l0", 2),
            ("text_encoder.lstm.Wh_forward", "keep"),
        )
        self.assertEqual(
            mlx_key_and_layout("predictor.lstm.bias_ih_l0_reverse", 1),
            ("predictor.lstm.bias_ih_backward", "keep"),
        )
        self.assertEqual(
            mlx_key_and_layout("text_encoder.cnn.0.0.weight_v", 3),
            ("text_encoder.cnn.0.0.weight_v", "transpose_0_2_1"),
        )
        self.assertEqual(
            mlx_key_and_layout("predictor.F0_proj.weight", 3),
            ("predictor.F0_proj.weight", "transpose_0_2_1"),
        )
        self.assertEqual(
            mlx_key_and_layout("decoder.generator.noise_convs.0.weight", 3),
            ("decoder.generator.noise_convs.0.weight", "transpose_0_2_1"),
        )
        self.assertEqual(
            mlx_key_and_layout("decoder.generator.ups.0.weight_g", 3),
            ("decoder.generator.ups.0.weight_g", "keep"),
        )
        self.assertEqual(
            mlx_key_and_layout("decoder.generator.ups.0.parametrizations.weight.original1", 3),
            ("decoder.generator.ups.0.weight_v", "transpose_0_2_1"),
        )
        self.assertEqual(
            mlx_key_and_layout("text_encoder.cnn.0.1.gamma", 1),
            ("text_encoder.cnn.0.1.weight", "keep"),
        )
        self.assertIsNone(mlx_key_and_layout("bert.embeddings.position_ids", 1))

    def test_kokoro_manifest_includes_voices_subdir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "voices").mkdir()
            (root / "config.json").write_text("{}", encoding="utf-8")
            (root / "voices" / "zf_001.safetensors").write_bytes(b"voice")
            manifest = build_manifest(root, dtype="bf16")
            names = {entry["name"] for entry in manifest["files"]}
            self.assertEqual(names, {"config.json", "voices/zf_001.safetensors"})

    def test_encode_voice_tensors_uses_verified_mlx_audio_entrypoints(self) -> None:
        model = _ExtractTtsModel()
        mx = _FakeMx()
        audio = _FakeArray((24000,))
        tensors = encode_voice_tensors(model, mx, audio)
        self.assertEqual(set(tensors), {"speaker_embedding", "ref_codes"})
        self.assertNotIn("ref_audio", tensors)
        self.assertEqual(len(model.extract_calls), 1)
        self.assertEqual(model.extract_calls[0][1], 24000)
        self.assertEqual(model.speech_tokenizer.inputs[0].shape, (1, 1, 24000))

    def test_encode_voice_tensors_speaker_encoder_requires_3d_mel(self) -> None:
        model = _SpeakerOnlyTtsModel()
        mx = _FakeMx()
        audio = _FakeArray((24000,))
        tensors = encode_voice_tensors(model, mx, audio, mel_fn=lambda a: _FakeArray((1, 10, 128)))
        self.assertEqual(set(tensors), {"speaker_embedding", "ref_codes"})
        self.assertEqual(model.speaker_inputs[0].shape, (1, 10, 128))
        with self.assertRaises(RuntimeError):
            encode_voice_tensors(model, mx, audio, mel_fn=lambda a: _FakeArray((1, 10)))

    def test_encode_voice_tensors_fails_instead_of_storing_raw_audio(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wav = Path(tmp) / "neutral.wav"
            _write_silence_wav(wav, 1.0)
            out = Path(tmp) / "neutral.safetensors"
            fake_core = types.ModuleType("mlx.core")
            fake_core.float32 = "float32"
            fake_core.array = lambda values, dtype=None: _FakeArray((len(values),))
            fake_core.eval = lambda *args: None
            fake_core.save_safetensors = lambda path, tensors: Path(path).write_text(
                json.dumps(sorted(tensors)), encoding="utf-8"
            )
            fake_mlx = types.ModuleType("mlx")
            fake_mlx.core = fake_core
            with mock.patch.dict(sys.modules, {"mlx": fake_mlx, "mlx.core": fake_core}):
                with self.assertRaises(RuntimeError):
                    _encode_with_mlx_qwen3_tts(_NoEncoderTtsModel(), wav, out)
            self.assertFalse(out.exists())
            with mock.patch.dict(sys.modules, {"mlx": fake_mlx, "mlx.core": fake_core}):
                _encode_with_mlx_qwen3_tts(_ExtractTtsModel(), wav, out)
            self.assertEqual(json.loads(out.read_text(encoding="utf-8")), ["ref_codes", "speaker_embedding"])

    def test_upload_voicepack_sends_tar_archive_to_admin_endpoint(self) -> None:
        captured = {}

        class _Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                captured["path"] = self.path
                captured["auth"] = self.headers.get("Authorization")
                captured["content_type"] = self.headers.get("Content-Type")
                captured["body"] = self.rfile.read(length)
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(b'{"ok":true}')

            def log_message(self, format, *args):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                in_dir = Path(tmp) / "wavs"
                out_dir = Path(tmp) / "out"
                in_dir.mkdir()
                for emo in REQUIRED_EMOTIONS:
                    _write_silence_wav(in_dir / f"{emo}.wav", 1.0)
                vp = build_voicepack(in_dir, out_dir, "mom", "妈妈", dry_run=True)
                upload_voicepack_to_nas(vp, "mom", f"http://127.0.0.1:{server.server_port}", "tok-secret")
                self.assertEqual(captured["path"], "/family/v1/admin/voicepacks/mom")
                self.assertEqual(captured["auth"], "Bearer tok-secret")
                self.assertEqual(captured["content_type"], "application/gzip")
                names = {}
                with tarfile.open(fileobj=io.BytesIO(captured["body"]), mode="r:gz") as tar:
                    for member in tar.getmembers():
                        if member.isfile():
                            names[member.name] = tar.extractfile(member).read()
                expected = {p.name: p.read_bytes() for p in vp.iterdir() if p.is_file()}
                self.assertEqual(set(names), set(expected))
                for name, data in expected.items():
                    self.assertEqual(names[name], data)
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=2)


if __name__ == "__main__":
    unittest.main()
