#!/usr/bin/env python3
"""Pre-encode 5 emotion reference WAVs (<= 4.5s, 24kHz mono) into a .voicepack bundle."""

from __future__ import annotations

import argparse
import json
import struct
import wave
from pathlib import Path

REQUIRED_EMOTIONS = ("neutral", "gentle_whisper", "cheerful", "teasing", "emotional")
MAX_DURATION_SEC = 4.5
TARGET_SAMPLE_RATE = 24000


def validate_wav(path: Path) -> tuple[int, float]:
    """Validate WAV is 24kHz mono PCM with duration in (0.5s, 4.5s]."""
    with wave.open(str(path), "rb") as wf:
        channels = wf.getnchannels()
        sr = wf.getframerate()
        frames = wf.getnframes()
        dur = frames / float(sr)
    if channels != 1:
        raise ValueError(f"{path.name}: expected mono (1 ch), got {channels}")
    if sr != TARGET_SAMPLE_RATE:
        raise ValueError(f"{path.name}: expected {TARGET_SAMPLE_RATE} Hz, got {sr} Hz")
    if dur <= 0.5 or dur > MAX_DURATION_SEC:
        raise ValueError(f"{path.name}: duration {dur:.2f}s outside (0.5s, {MAX_DURATION_SEC}s]")
    return sr, dur


def build_voicepack(input_dir: Path, output_dir: Path, speaker_id: str, display_name: str, dry_run: bool = False) -> Path:
    vp_dir = output_dir / f"{speaker_id}.voicepack"
    vp_dir.mkdir(parents=True, exist_ok=True)

    model = None
    if not dry_run:
        from mlx_audio.tts.utils import load_model  # type: ignore

        model = load_model("mlx-community/Qwen3-TTS-12Hz-0.6B-Base-5bit")

    emotions_found: list[str] = []
    for emo in REQUIRED_EMOTIONS:
        wav_path = input_dir / f"{emo}.wav"
        if not wav_path.exists():
            raise FileNotFoundError(f"Missing required emotion reference: {wav_path}")
        validate_wav(wav_path)
        emotions_found.append(emo)

        out_tensor = vp_dir / f"{emo}.safetensors"
        if dry_run:
            header = json.dumps({"emotion": {"dtype": "F32", "shape": [1], "data_offsets": [0, 4]}}).encode("utf-8")
            out_tensor.write_bytes(struct.pack("<Q", len(header)) + header + struct.pack("<f", 0.0))
        else:
            _encode_with_mlx_qwen3_tts(model, wav_path, out_tensor)

    # Export neutral reference as preview.wav for the NAS :8090 audition micro-page.
    neutral_wav = input_dir / "neutral.wav"
    (vp_dir / "preview.wav").write_bytes(neutral_wav.read_bytes())

    manifest = {
        "speakerId": speaker_id,
        "displayName": display_name,
        "model": "Qwen3-TTS-12Hz-0.6B",
        "sampleRate": TARGET_SAMPLE_RATE,
        "emotions": emotions_found,
    }
    (vp_dir / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
    return vp_dir


def read_wav_mono_f32(path: Path) -> list[float]:
    with wave.open(str(path), "rb") as wf:
        raw = wf.readframes(wf.getnframes())
    count = len(raw) // 2
    samples = struct.unpack(f"<{count}h", raw)
    return [s / 32768.0 for s in samples]


def _encode_with_mlx_qwen3_tts(model: object, wav_path: Path, out_safetensors: Path) -> None:
    import mlx.core as mx  # type: ignore

    audio = mx.array(read_wav_mono_f32(wav_path), dtype=mx.float32)
    tensors: dict[str, object] = {"ref_audio": audio}
    # mlx_audio Qwen3TTSModel exposes speaker_encoder / extract_speaker_embedding depending on version.
    if hasattr(model, "extract_speaker_embedding"):
        tensors["speaker_embedding"] = model.extract_speaker_embedding(audio)  # type: ignore[attr-defined]
    elif hasattr(model, "speaker_encoder") and callable(getattr(model, "speaker_encoder")):
        tensors["speaker_embedding"] = model.speaker_encoder(audio[None, :])  # type: ignore[attr-defined]
    if hasattr(model, "speech_tokenizer") and hasattr(model.speech_tokenizer, "encode"):  # type: ignore[attr-defined]
        tensors["ref_codes"] = model.speech_tokenizer.encode(audio[None, :])  # type: ignore[attr-defined]
    mx.save_safetensors(str(out_safetensors), tensors)


def upload_voicepack_to_nas(vp_dir: Path, nas_url: str, token: str) -> None:
    import hashlib
    import urllib.request

    for p in sorted(vp_dir.iterdir()):
        if not p.is_file():
            continue
        data = p.read_bytes()
        sha = hashlib.sha256(data).hexdigest()
        req = urllib.request.Request(
            f"{nas_url.rstrip('/')}/family/v1/assets/{sha}",
            data=data,
            headers={"Authorization": f"Bearer {token}", "Content-Type": "application/octet-stream"},
            method="PUT",
        )
        with urllib.request.urlopen(req, timeout=60) as resp:
            if resp.status >= 300:
                raise RuntimeError(f"Failed uploading {p.name}: HTTP {resp.status}")


def main() -> None:
    parser = argparse.ArgumentParser(description="Encode 5 emotion WAVs into a Qwen3-TTS .voicepack")
    parser.add_argument("--input-dir", required=True, type=Path)
    parser.add_argument("--output-dir", required=True, type=Path)
    parser.add_argument("--speaker-id", required=True)
    parser.add_argument("--display-name", required=True)
    parser.add_argument("--nas-url", default=None, help="Optional NAS hub URL to upload .voicepack assets via CAS")
    parser.add_argument("--token", default="", help="Device Bearer token for NAS upload")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    vp = build_voicepack(args.input_dir, args.output_dir, args.speaker_id, args.display_name, dry_run=args.dry_run)
    if args.nas_url:
        upload_voicepack_to_nas(vp, args.nas_url, args.token)
    print(f"Created voicepack: {vp}")


if __name__ == "__main__":
    main()
