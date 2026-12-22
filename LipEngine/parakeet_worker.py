#!/usr/bin/env python3
"""Long-lived stdio JSON-lines worker for ultra-instant on-device English dictation
using NVIDIA Parakeet TDT 0.6B v2 via MLX on Apple Silicon GPU (zero ffmpeg required)."""

import argparse
import json
import os
import sys
import time
import warnings
import wave

warnings.filterwarnings("ignore")
os.environ.setdefault("HF_HUB_DISABLE_IMPLICIT_TOKEN", "1")
os.environ.setdefault("HF_HUB_OFFLINE", "1")

# Keep fd 1 strictly for JSON protocol responses; send any library output to stderr.
_PROTO_FD = os.dup(1)
os.dup2(2, 1)
_PROTO_OUT = os.fdopen(_PROTO_FD, "w", buffering=1)


def emit(payload: dict) -> None:
    _PROTO_OUT.write(json.dumps(payload, ensure_ascii=False) + "\n")
    _PROTO_OUT.flush()


def read_wav_float32(path: str):
    import numpy as np

    with wave.open(path, "rb") as wf:
        channels = wf.getnchannels()
        sampwidth = wf.getsampwidth()
        raw = wf.readframes(wf.getnframes())

    if sampwidth == 2:
        audio = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0
    elif sampwidth == 4:
        audio = np.frombuffer(raw, dtype="<i4").astype(np.float32) / 2147483648.0
    else:
        raise ValueError(f"Unsupported WAV sample width: {sampwidth} bytes")

    if channels > 1:
        audio = audio.reshape(-1, channels).mean(axis=1)
    return audio


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", default="mlx-community/parakeet-tdt-0.6b-v2")
    args = parser.parse_args()

    emit({"status": "loading"})

    try:
        import mlx.core as mx
        import numpy as np
        from parakeet_mlx import from_pretrained
        from parakeet_mlx.audio import get_logmel

        model = from_pretrained(args.model)
        # Warm up Metal shaders with a tiny 0.25 s silent buffer so the first real utterance is instant.
        silent = mx.zeros((4000,), dtype=mx.float32)
        mel = get_logmel(silent, model.preprocessor_config)
        _ = model.generate(mel)
        mx.eval(mel)
    except Exception as exc:
        emit({"status": "error", "error": f"Could not load Parakeet model: {exc}"})
        return 1

    emit({"status": "ready"})

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError as exc:
            emit({"error": f"Invalid request: {exc}"})
            continue

        cmd = req.get("cmd")
        if cmd == "ping":
            emit({"status": "pong"})
            continue
        if cmd == "quit":
            emit({"status": "bye"})
            break

        audio_path = req.get("audio")
        if not audio_path:
            emit({"error": "Missing audio path."})
            continue
        if not os.path.isfile(audio_path):
            emit({"error": "Audio buffer file not found."})
            continue

        is_partial = bool(req.get("partial", False))
        t0 = time.monotonic()
        try:
            wav_np = read_wav_float32(audio_path)
            if wav_np.size < 1600:
                emit({"text": "", "partial": is_partial, "elapsed": 0.0})
                continue
            wav_mx = mx.array(wav_np, dtype=mx.float32)
            mel = get_logmel(wav_mx, model.preprocessor_config)
            results = model.generate(mel)
            text = " ".join(r.text.strip() for r in results if getattr(r, "text", "").strip()).strip()
            elapsed = time.monotonic() - t0
            emit({"text": text, "partial": is_partial, "elapsed": round(elapsed, 3)})
        except Exception as exc:
            emit({"error": f"Transcription error: {exc}"})

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
