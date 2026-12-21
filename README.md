# Hushnote (Subvox)

A simple, private, on-device macOS app that turns **quiet whispers** and **silent lip movements** into text using only your Mac's built-in microphone and camera — no cloud, no account, and no extra wearables required.

## Two Modes in One Window

| Mode | Input | How It Works |
| :--- | :--- | :--- |
| **Whisper** | Mac Microphone | Real-time **Whisper Boost** DSP (high-pass filter + adaptive gain up to `+23 dB` + soft limiter) feeding a local on-device **OpenAI Whisper (`faster-whisper` `base.en` int8)** worker with live partial previews and auto-commit on pauses. |
| **Silent Lips** | Mac Camera | Mirrored front-camera preview with live Apple Vision **Lips in view** indicator, H.264 25 fps clip capture, and a local on-device **Auto-AVSR (`LRS3_V_WER19.1`)** lip-reading worker with sentence-case formatting. |

Everything runs locally on your Mac. The camera indicator turns off immediately when you switch back to **Whisper** mode, and temporary video/audio clips are deleted right after transcription.

---

## Prerequisites

- **macOS 14.0+** (Apple Silicon Mac recommended)
- **Xcode Command Line Tools** (`xcode-select --install`)
- **`uv`** Python package manager ([astral.sh/uv](https://docs.astral.sh/uv/))
- **`git`** and **`curl`**
- ~2.5 GB free disk space for the Python environment and local model weights (downloaded once by `./scripts/setup_engines.sh`)

---

## Quick Start

### 1. Clone the repository

```bash
git clone https://github.com/Jupitarian/hushnote.git
cd hushnote
```

### 2. Set up the local Whisper & Lip-Reading engines

This one-time script creates an isolated Python 3.12 environment at `LipEngine/.venv`, fetches the Apache-2.0 Auto-AVSR inference modules, and downloads the local model checkpoints (~1.16 GB for lip reading + ~148 MB for `faster-whisper` `base.en`):

```bash
./scripts/setup_engines.sh
```

> Both workers run with `HF_HUB_OFFLINE=1` at runtime, so after setup completes, the app works completely offline.

### 3. Build the native macOS app bundle

No full Xcode app is required — this builds with Swift Package Manager and ad-hoc signs `build/Subvox.app`:

```bash
./scripts/build_app.sh
```

### 4. Launch

```bash
open "build/Subvox.app"
```

---

## Using the App

- Switch between **Whisper** and **Silent Lips** using the segmented toggle in the top-right corner.
- **Whisper mode**:
  - Keep **Whisper Boost** ON for quiet whispers (it raises soft speech cleanly without amplifying room noise into fake words).
  - Click **Start Whispering** (or press **Space**) and whisper into your Mac. Live words appear as you speak, finalize automatically after a short pause, and flush when you click **Stop Listening**.
  - Use the microphone menu to switch input devices (defaults to your built-in Mac microphone).
- **Silent Lips mode**:
  - Wait a few seconds on first switch for **Ready · On-device**.
  - Center your face in decent lighting until the pill turns green (**Lips in view**).
  - Click **Start Lip Reading** (or press **Space**), silently mouth a short sentence facing the screen, and click **Stop & Transcribe**.
- Both modes append into the same selectable transcript card with **Clear**, **Copy**, and a live word count.

### Privacy Permissions

macOS will prompt you for:
- **Microphone** (used only in **Whisper** mode)
- **Camera** (used only in **Silent Lips** mode)

You can adjust these anytime in **System Settings → Privacy & Security**.

---

## Running Self-Tests

Verify the Whisper DSP, resampling, WAV writer, sentence formatter, and engine discovery:

```bash
"build/Subvox.app/Contents/MacOS/Subvox" self-test
```

*(Note: `LipEngine/.venv`, model weights, and build outputs are intentionally excluded via `.gitignore`.)*

---

## Architecture & Project Layout

```text
hushnote/
├── Package.swift                 # Swift Package Manager manifest (macOS 14+)
├── scripts/
│   ├── setup_engines.sh          # One-time setup for LipEngine/.venv & local models
│   └── build_app.sh              # Release build + ad-hoc signed build/Subvox.app
├── LipEngine/
│   ├── configs/
│   │   └── LRS3_V_WER19.1.ini    # Auto-AVSR inference config (beam_size=20)
│   ├── whisper_worker.py         # Persistent stdio JSON-lines worker (faster-whisper)
│   └── lip_worker.py             # Persistent stdio JSON-lines worker (Auto-AVSR)
└── Subvox/
    ├── Info.plist                # Bundle metadata & mic/camera usage descriptions
    ├── App/
    │   ├── SubvoxApp.swift       # SwiftUI app entry point & clean shutdown
    │   ├── AppModel.swift        # Unified Whisper + Silent Lips state & Space shortcut
    │   └── CLIRunner.swift       # `Subvox self-test` verification suite
    ├── Audio/
    │   ├── AudioDevices.swift    # Built-in mic preference & device enumeration
    │   ├── AudioService.swift    # AVAudioEngine capture & disconnect handling
    │   ├── WhisperProcessor.swift # High-pass, adaptive Whisper Boost & 7-bar levels
    │   └── MicTranscriber.swift  # 16 kHz resampler, WAV chunker & whisper_worker bridge
    ├── Camera/
    │   ├── CameraLipService.swift # Front camera preview, Vision lip check & H.264 recorder
    │   └── LipReadingEngine.swift # Persistent lip_worker bridge & sentence formatter
    └── Views/
        └── ContentView.swift     # Single-window consumer UI
```

---

## Acknowledgments

- Originally inspired by [`joeblau/subvox`](https://github.com/joeblau/subvox)
- Visual Speech Recognition (Auto-AVSR `LRS3_V_WER19.1`) inference pipeline and checkpoints via [`amanvirparhar/chaplin`](https://github.com/amanvirparhar/chaplin) and Hugging Face ([`Amanvir/LRS3_V_WER19.1`](https://huggingface.co/Amanvir/LRS3_V_WER19.1), [`Amanvir/lm_en_subword`](https://huggingface.co/Amanvir/lm_en_subword))
- On-device Whisper transcription via [`SYSTRAN/faster-whisper`](https://github.com/SYSTRAN/faster-whisper) (`base.en`)
