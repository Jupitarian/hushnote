#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)/LipEngine"

for cmd in uv git curl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Error: '$cmd' is required. Install it and re-run ./scripts/setup_engines.sh" >&2
        exit 1
    fi
done

mkdir -p \
    "$ROOT/benchmarks/LRS3/models/LRS3_V_WER19.1" \
    "$ROOT/benchmarks/LRS3/language_models/lm_en_subword" \
    "$ROOT/configs"

# 1. Fetch Apache-2.0 Auto-AVSR inference modules (espnet/ and pipelines/) if missing
if [ ! -d "$ROOT/espnet" ] || [ ! -d "$ROOT/pipelines" ]; then
    echo "==> Fetching Auto-AVSR inference modules (espnet/ and pipelines/)..."
    TMP_CLONE="$(mktemp -d)"
    trap 'rm -rf "$TMP_CLONE"' EXIT
    git clone --depth 1 https://github.com/amanvirparhar/chaplin "$TMP_CLONE"
    rm -rf "$ROOT/espnet" "$ROOT/pipelines"
    cp -R "$TMP_CLONE/espnet" "$ROOT/espnet"
    cp -R "$TMP_CLONE/pipelines" "$ROOT/pipelines"
    rm -rf "$TMP_CLONE"
    trap - EXIT
else
    echo "==> Auto-AVSR inference modules already present."
fi

# 2. Download lip-reading checkpoints (skip if already downloaded)
download_if_missing() {
    local url="$1"
    local dest="$2"
    if [ -s "$dest" ]; then
        echo "==> Already present: $dest"
    else
        echo "==> Downloading $(basename "$(dirname "$dest")")/$(basename "$dest")..."
        curl -fSL "$url" -o "$dest"
    fi
}

download_if_missing \
    "https://huggingface.co/Amanvir/LRS3_V_WER19.1/resolve/main/model.json" \
    "$ROOT/benchmarks/LRS3/models/LRS3_V_WER19.1/model.json"
download_if_missing \
    "https://huggingface.co/Amanvir/LRS3_V_WER19.1/resolve/main/model.pth" \
    "$ROOT/benchmarks/LRS3/models/LRS3_V_WER19.1/model.pth"
download_if_missing \
    "https://huggingface.co/Amanvir/lm_en_subword/resolve/main/model.json" \
    "$ROOT/benchmarks/LRS3/language_models/lm_en_subword/model.json"
download_if_missing \
    "https://huggingface.co/Amanvir/lm_en_subword/resolve/main/model.pth" \
    "$ROOT/benchmarks/LRS3/language_models/lm_en_subword/model.pth"

# 3. Create isolated Python 3.12 virtualenv and install pinned dependencies
if [ ! -x "$ROOT/.venv/bin/python" ]; then
    echo "==> Creating Python 3.12 virtual environment at LipEngine/.venv..."
    uv venv --python 3.12 "$ROOT/.venv"
fi

echo "==> Installing Python dependencies for Whisper & Silent Lips..."
uv pip install --python "$ROOT/.venv/bin/python" --only-binary av \
    "torch>=2.2,<2.7" \
    "torchvision>=0.17,<0.22" \
    "torchaudio>=2.2,<2.7" \
    "numpy<2.0" \
    "mediapipe==0.10.21" \
    "opencv-python-headless>=4.8" \
    "scipy>=1.10" \
    "scikit-image>=0.21" \
    "av>=10.0,<16" \
    "six" \
    "sentencepiece" \
    "faster-whisper"

# 4. Pre-download faster-whisper base.en anonymously so runtime works completely offline
echo "==> Caching faster-whisper base.en model for offline fallback..."
HF_HUB_DISABLE_IMPLICIT_TOKEN=1 "$ROOT/.venv/bin/python" -c '
from huggingface_hub import snapshot_download
from faster_whisper import WhisperModel
path = snapshot_download("Systran/faster-whisper-base.en", token=False)
WhisperModel(path, device="cpu", compute_type="int8", cpu_threads=4)
print("Whisper base.en ready at:", path)
'

# 5. Create isolated Python 3.12 virtualenv for Parakeet TDT 0.6B v2 (MLX GPU)
if [ ! -x "$ROOT/.parakeet-venv/bin/python" ]; then
    echo "==> Creating Python 3.12 virtual environment at LipEngine/.parakeet-venv..."
    uv venv --python 3.12 "$ROOT/.parakeet-venv"
fi

echo "==> Installing parakeet-mlx for ultra-instant English dictation..."
uv pip install --python "$ROOT/.parakeet-venv/bin/python" parakeet-mlx

echo "==> Caching mlx-community/parakeet-tdt-0.6b-v2 for offline dictation..."
HF_HUB_DISABLE_IMPLICIT_TOKEN=1 "$ROOT/.parakeet-venv/bin/python" -c '
from huggingface_hub import snapshot_download
from parakeet_mlx import from_pretrained
path = snapshot_download("mlx-community/parakeet-tdt-0.6b-v2", token=False)
from_pretrained(path)
print("Parakeet TDT 0.6B v2 ready at:", path)
'

echo "==> Engine setup complete!"
echo "    Next step: ./scripts/build_app.sh && open \"build/Hushnote.app\""
