#!/usr/bin/env python3
"""Pre-encode 5 emotion reference WAVs (<= 4.5s, 24kHz mono) into a .voicepack bundle."""

from __future__ import annotations

import argparse
import json
import os
import re
import struct
import wave
from pathlib import Path

REQUIRED_EMOTIONS = ("neutral", "gentle_whisper", "cheerful", "teasing", "emotional")
MAX_DURATION_SEC = 4.5
TARGET_SAMPLE_RATE = 24000
_SAFE_SPEAKER_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$")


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
    if not _SAFE_SPEAKER_ID.fullmatch(speaker_id):
        raise ValueError(f"invalid speaker_id: {speaker_id!r}")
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


def _encode_with_mlx_qwen3_tts(
    model: object, wav_path: Path, out_safetensors: Path, *, mel_fn=None
) -> None:
    import mlx.core as mx  # type: ignore

    audio = mx.array(read_wav_mono_f32(wav_path), dtype=mx.float32)
    tensors = encode_voice_tensors(model, mx, audio, mel_fn=mel_fn)
    eval_fn = getattr(mx, "eval", None)
    if callable(eval_fn):
        eval_fn(*tensors.values())
    # Write atomically so a failed encode never leaves a half-written .safetensors.
    tmp_path = out_safetensors.with_name(out_safetensors.name + ".tmp")
    mx.save_safetensors(str(tmp_path), tensors)
    os.replace(tmp_path, out_safetensors)


def encode_voice_tensors(model: object, mx: object, audio: object, *, mel_fn=None) -> dict[str, object]:
    """Pre-encode one reference waveform with mlx-audio's verified Qwen3-TTS entry points.

    Returns tensors with keys ``speaker_embedding`` and ``ref_codes``. Raw PCM is
    never stored in place of features: missing encoder APIs raise RuntimeError.
    """
    speaker_embedding = _extract_speaker_embedding(model, mx, audio, mel_fn=mel_fn)
    tokenizer = getattr(model, "speech_tokenizer", None)
    encode = getattr(tokenizer, "encode", None)
    if tokenizer is None or not callable(encode):
        raise RuntimeError("Qwen3-TTS model has no speech_tokenizer.encode; cannot encode ref_codes")
    try:
        # Qwen3TTSSpeechTokenizer.encode requires [batch, 1, samples].
        ref_codes = encode(audio[None, None, :])  # type: ignore[index]
    except RuntimeError:
        raise
    except Exception as exc:  # noqa: BLE001 - surface a clear encoding failure
        raise RuntimeError(f"Qwen3-TTS speech_tokenizer.encode failed: {exc}") from exc
    if ref_codes is None:
        raise RuntimeError("Qwen3-TTS speech_tokenizer.encode returned no ref_codes")
    return {"speaker_embedding": speaker_embedding, "ref_codes": ref_codes}


def _extract_speaker_embedding(model: object, mx: object, audio: object, *, mel_fn=None) -> object:
    extract = getattr(model, "extract_speaker_embedding", None)
    if callable(extract):
        try:
            embedding = extract(audio, sr=TARGET_SAMPLE_RATE)
        except RuntimeError:
            raise
        except Exception as exc:  # noqa: BLE001
            raise RuntimeError(f"Qwen3-TTS extract_speaker_embedding failed: {exc}") from exc
    else:
        speaker_encoder = getattr(model, "speaker_encoder", None)
        if not callable(speaker_encoder):
            raise RuntimeError(
                "Qwen3-TTS model exposes neither extract_speaker_embedding nor speaker_encoder"
            )
        if mel_fn is None:
            try:
                from mlx_audio.tts.models.qwen3_tts.qwen3_tts import mel_spectrogram as mel_fn  # type: ignore
            except Exception as exc:  # noqa: BLE001
                raise RuntimeError("mlx-audio Qwen3-TTS mel_spectrogram helper is unavailable") from exc
        # Qwen3TTSSpeakerEncoder expects [batch, time, 128] log-Mel features (not raw PCM).
        mels = mel_fn(audio)
        if getattr(mels, "ndim", 0) != 3:
            raise RuntimeError(
                f"Qwen3-TTS speaker_encoder requires 3D mel features [batch, time, 128], got shape {getattr(mels, 'shape', None)}"
            )
        embedding = speaker_encoder(mels)
    if embedding is None:
        raise RuntimeError("Qwen3-TTS speaker encoder returned no speaker_embedding")
    return embedding


def upload_voicepack_to_nas(vp_dir: Path, speaker_id: str, nas_url: str, token: str) -> None:
    """Upload the complete .voicepack directory as one gzipped tar to NAS hot SSD."""
    import io
    import tarfile
    import urllib.error
    import urllib.parse
    import urllib.request

    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tar:
        for p in sorted(vp_dir.iterdir()):
            if not p.is_file():
                continue
            info = tar.gettarinfo(str(p), arcname=p.name)
            info.uid = 0
            info.gid = 0
            info.uname = ""
            info.gname = ""
            with p.open("rb") as fh:
                tar.addfile(info, fh)
    data = buf.getvalue()
    req = urllib.request.Request(
        f"{nas_url.rstrip('/')}/family/v1/admin/voicepacks/{urllib.parse.quote(speaker_id, safe='')}",
        data=data,
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/gzip"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=120) as resp:
            if resp.status >= 300:
                raise RuntimeError(f"Failed uploading voicepack {speaker_id}: HTTP {resp.status}")
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", "replace")[:300]
        raise RuntimeError(f"Failed uploading voicepack {speaker_id}: HTTP {exc.code} {detail}") from exc


def main() -> None:
    parser = argparse.ArgumentParser(description="Encode 5 emotion WAVs into a Qwen3-TTS .voicepack")
    parser.add_argument("--input-dir", required=True, type=Path)
    parser.add_argument("--output-dir", required=True, type=Path)
    parser.add_argument("--speaker-id", required=True)
    parser.add_argument("--display-name", required=True)
    parser.add_argument("--nas-url", default=None, help="Optional NAS hub URL to upload the .voicepack archive")
    parser.add_argument("--token", default="", help="Device Bearer token for NAS upload")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    vp = build_voicepack(args.input_dir, args.output_dir, args.speaker_id, args.display_name, dry_run=args.dry_run)
    if args.nas_url:
        upload_voicepack_to_nas(vp, args.speaker_id, args.nas_url, args.token)
    print(f"Created voicepack: {vp}")


if __name__ == "__main__":
    main()
