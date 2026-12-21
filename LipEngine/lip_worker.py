#!/usr/bin/env python3
"""Long-lived stdio JSON-lines worker for on-device Auto-AVSR lip reading."""

import argparse
import json
import os
import re
import sys
import time
import warnings

warnings.filterwarnings("ignore")
os.environ.setdefault("TF_CPP_MIN_LOG_LEVEL", "3")
os.environ.setdefault("GLOG_minloglevel", "3")

# Keep fd 1 strictly for JSON protocol responses; send any library output to stderr.
_PROTO_FD = os.dup(1)
os.dup2(2, 1)
_PROTO_OUT = os.fdopen(_PROTO_FD, "w", buffering=1)


def emit(payload: dict) -> None:
    _PROTO_OUT.write(json.dumps(payload, ensure_ascii=False) + "\n")
    _PROTO_OUT.flush()


def format_sentence(raw: str) -> str:
    s = " ".join((raw or "").replace("<eos>", "").replace("▁", " ").strip().split())
    if not s:
        return ""
    lowered = s.lower()
    chars = list(lowered)
    for i, c in enumerate(chars):
        if c.isalpha():
            chars[i] = c.upper()
            break
    text = "".join(chars)
    text = re.sub(r"\bi(?=(?:'(?:m|ve|ll|d))?\b)", "I", text)
    return text


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", default="configs/LRS3_V_WER19.1.ini")
    parser.add_argument("--beam-size", type=int, default=None)
    args = parser.parse_args()

    engine_dir = os.path.dirname(os.path.abspath(__file__))
    os.chdir(engine_dir)
    if engine_dir not in sys.path:
        sys.path.insert(0, engine_dir)

    emit({"status": "loading"})

    try:
        import torch

        # PyTorch 2.6 defaults weights_only=True; Auto-AVSR checkpoints store legacy pickled args.
        _orig_torch_load = torch.load

        def _compat_load(*largs, **lkwargs):
            lkwargs.setdefault("weights_only", False)
            return _orig_torch_load(*largs, **lkwargs)

        torch.load = _compat_load

        from pipelines.pipeline import InferencePipeline

        pipeline = InferencePipeline(
            args.config,
            detector="mediapipe",
            face_track=True,
            device=torch.device("cpu"),
        )
        if args.beam_size is not None and hasattr(pipeline, "model") and hasattr(pipeline.model, "beam_search"):
            pipeline.model.beam_search.beam_size = args.beam_size
    except Exception as exc:
        emit({"status": "error", "error": f"Could not load lip-reading model: {exc}"})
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

        video_path = req.get("video")
        if not video_path:
            emit({"error": "Missing video path."})
            continue
        if not os.path.isfile(video_path):
            emit({"error": "Recorded video clip could not be found."})
            continue

        t0 = time.monotonic()
        try:
            raw = pipeline(video_path)
            elapsed = time.monotonic() - t0
            formatted = format_sentence(raw)
            if not formatted:
                emit({"error": "No words were detected — try moving your lips slightly more clearly."})
            else:
                emit({"text": formatted, "raw": raw, "elapsed": round(elapsed, 2)})
        except AssertionError as exc:
            msg = str(exc)
            if "Cannot detect any frames" in msg:
                emit({"error": "No face was visible in the video — keep your face centered and well lit."})
            else:
                emit({"error": msg or "Could not read your lips from that clip."})
        except Exception as exc:
            msg = str(exc)
            if "Cannot detect any frames" in msg:
                emit({"error": "No face was visible in the video — keep your face centered and well lit."})
            else:
                emit({"error": f"Could not transcribe clip: {msg}"})

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
