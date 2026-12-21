#!/usr/bin/env python3
"""Long-lived stdio JSON-lines worker for on-device Whisper speech-to-text (faster-whisper)."""

import argparse
import json
import os
import re
import sys
import time
import warnings

warnings.filterwarnings("ignore")
os.environ.setdefault("HF_HUB_DISABLE_IMPLICIT_TOKEN", "1")
os.environ.setdefault("HF_HUB_OFFLINE", "1")

# Keep fd 1 strictly for JSON protocol responses; send any library output to stderr.
_PROTO_FD = os.dup(1)
os.dup2(2, 1)
_PROTO_OUT = os.fdopen(_PROTO_FD, "w", buffering=1)

_BRACKET_ARTIFACT = re.compile(r"\[[^\]]*\]|\([^)]*\)")


def emit(payload: dict) -> None:
    _PROTO_OUT.write(json.dumps(payload, ensure_ascii=False) + "\n")
    _PROTO_OUT.flush()


def clean_text(raw: str) -> str:
    text = _BRACKET_ARTIFACT.sub("", raw or "")
    return " ".join(text.strip().split())


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", default="base.en")
    parser.add_argument("--threads", type=int, default=4)
    args = parser.parse_args()

    emit({"status": "loading"})

    try:
        from faster_whisper import WhisperModel

        model = WhisperModel(
            args.model,
            device="cpu",
            compute_type="int8",
            cpu_threads=args.threads,
        )
    except Exception as exc:
        emit({"status": "error", "error": f"Could not load Whisper model: {exc}"})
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
            segments, _ = model.transcribe(
                audio_path,
                language="en",
                beam_size=1 if is_partial else 3,
                vad_filter=False,
                condition_on_previous_text=False,
                without_timestamps=True,
                initial_prompt="Transcribe quiet whispered English speech accurately.",
            )
            pieces = []
            for seg in segments:
                if getattr(seg, "no_speech_prob", 0.0) > 0.85 and getattr(seg, "avg_logprob", 0.0) < -1.2:
                    continue
                cleaned = clean_text(seg.text)
                if cleaned:
                    pieces.append(cleaned)
            text = " ".join(pieces).strip()
            elapsed = time.monotonic() - t0
            emit({"text": text, "partial": is_partial, "elapsed": round(elapsed, 2)})
        except Exception as exc:
            emit({"error": f"Transcription error: {exc}"})

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
