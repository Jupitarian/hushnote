# Hushnote

A simple, private, on-device macOS app that turns **quiet whispers** and **silent lip movements** into text using only your Mac's built-in microphone and camera — no cloud, no account, and no extra wearables required.

## Two Modes in One Window

| Mode | Input | How It Works |
| :--- | :--- | :--- |
| **Whisper** | Mac Microphone | Real-time **Whisper Boost** DSP (high-pass filter + adaptive gain up to `+23 dB` + soft limiter) feeding a local on-device **Parakeet TDT 0.6B v2 (`parakeet-mlx` on Apple Silicon GPU)** worker for ultra-instant English dictation, with automatic fallback to **OpenAI Whisper (`faster-whisper` `base.en` int8)**, live partial previews, and auto-commit on pauses. |
| **Silent Lips** | Mac Camera | Mirrored front-camera preview with live Apple Vision **Lips in view** indicator, H.264 25 fps clip capture, and a local on-device **Auto-AVSR (`LRS3_V_WER19.1`)** lip-reading worker with sentence-case formatting. |

Everything runs locally on your Mac. The camera indicator turns off immediately when you switch back to **Whisper** mode, and temporary video/audio clips are deleted right after transcription.

---

## Prerequisites

- **macOS 14.0+** (Apple Silicon Mac recommended)
- **Xcode Command Line Tools** (`xcode-select --install`)
- **`uv`** Python package manager ([astral.sh/uv](https://docs.astral.sh/uv/))
- **`git`** and **`curl`**
- ~5 GB free disk space for the isolated Python environments and local model weights (downloaded once by `./scripts/setup_engines.sh`)

---

## Quick Start

### 1. Clone the repository

```bash
git clone https://github.com/Jupitarian/hushnote.git
cd hushnote
```

### 2. Set up the local Parakeet, Whisper & Lip-Reading engines

This one-time script creates two isolated Python 3.12 environments (`LipEngine/.parakeet-venv` for **Parakeet TDT 0.6B v2** via `parakeet-mlx`, and `LipEngine/.venv` for **Auto-AVSR** + **`faster-whisper` `base.en`**), fetches the Apache-2.0 Auto-AVSR inference modules, and caches the local model checkpoints offline (~2.5 GB for Parakeet + ~1.16 GB for lip reading + ~148 MB for `faster-whisper` `base.en`):

```bash
./scripts/setup_engines.sh
```

> All workers run with `HF_HUB_OFFLINE=1` at runtime, so after setup completes, the app works completely offline.

### 3. Build the native macOS app bundle

No full Xcode app is required — this builds with Swift Package Manager and ad-hoc signs `build/Hushnote.app`:

```bash
./scripts/build_app.sh
```

### 4. Launch

```bash
open "build/Hushnote.app"
```

---

## Using the App

- Switch between **Whisper** and **Silent Lips** using the segmented toggle in the top-right corner.
- **Whisper mode**:
  - Keep **Whisper Boost** ON for quiet whispers (it raises soft speech cleanly without amplifying room noise into fake words).
  - Click **Start Whispering** (or press **Space**) and whisper into your Mac. Live words appear as you speak, finalize automatically after a short pause, and flush when you click **Stop Listening**.
  - **Dictate anywhere with Right Option (`⌥`)**:
    - **Hold Right `⌥`** (≥ 0.38 s) to push-to-talk, then release to stop and auto-paste into the active app.
    - **Quick-tap Right `⌥`** (< 0.38 s) to toggle listening on/off hands-free.
    - Pressing another key while holding Right `⌥` cancels dictation so normal `⌥+key` shortcuts keep working.
    - A compact non-activating **floating HUD pill** appears at the bottom center while dictating in the background, and a **menu bar extra** provides quick Start/Stop, Auto-Paste toggle, Copy Last Transcript, and window access.
  - **Auto-Paste** pastes committed text via clipboard + `⌘V` and restores your prior clipboard contents afterward.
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
- **Accessibility** *(optional)* — needed once so global **Right `⌥`** dictation can auto-paste directly into other apps

You can adjust these anytime in **System Settings → Privacy & Security**.

---

## Running Self-Tests

Verify the Whisper DSP, resampling, WAV writer, sentence formatter, and engine discovery:

```bash
"build/Hushnote.app/Contents/MacOS/Hushnote" self-test
```

*(Note: `LipEngine/.venv`, model weights, and build outputs are intentionally excluded via `.gitignore`.)*

---

## Architecture & Project Layout

```text
hushnote/
├── Package.swift                 # Swift Package Manager manifest (macOS 14+)
├── scripts/
│   ├── setup_engines.sh          # One-time setup for LipEngine/.venv & local models
│   └── build_app.sh              # Release build + ad-hoc signed build/Hushnote.app
├── LipEngine/
│   ├── configs/
│   │   └── LRS3_V_WER19.1.ini    # Auto-AVSR inference config (beam_size=20)
│   ├── parakeet_worker.py        # Persistent stdio JSON-lines worker (parakeet-mlx TDT 0.6B v2)
│   ├── whisper_worker.py         # Persistent stdio JSON-lines fallback worker (faster-whisper)
│   └── lip_worker.py             # Persistent stdio JSON-lines worker (Auto-AVSR)
├── HushnoteObjC/
│   ├── include/
│   │   └── ObjCExceptionCatcher.h # Bridges ObjC NSException into NSError
│   └── ObjCExceptionCatcher.m
└── Hushnote/
    ├── Info.plist                # Bundle metadata & mic/camera usage descriptions
    ├── App/
    │   ├── HushnoteApp.swift     # SwiftUI app entry point, menu bar extra & clean shutdown
    │   ├── AppModel.swift        # Unified Whisper + Silent Lips state, hotkey & auto-paste
    │   ├── GlobalHotkeyService.swift # Smart Right Option (hold/tap/chord-cancel) monitor
    │   ├── TextInjector.swift    # Clipboard-preserving Cmd+V auto-paste helper
    │   └── CLIRunner.swift       # `Hushnote self-test` verification suite
    ├── Audio/
    │   ├── AudioDevices.swift    # Built-in mic preference & device enumeration
    │   ├── AudioService.swift    # AVAudioEngine capture & route/exception safety
    │   ├── WhisperProcessor.swift # High-pass, adaptive Whisper Boost & 7-bar levels
    │   └── MicTranscriber.swift  # 16 kHz resampler, WAV chunker & speech worker bridge
    ├── Camera/
    │   ├── CameraLipService.swift # Front camera preview, Vision lip check & H.264 recorder
    │   └── LipReadingEngine.swift # Persistent lip_worker bridge & sentence formatter
    └── Views/
        ├── ContentView.swift     # Single-window consumer UI
        └── FloatingHUDPanel.swift # Non-activating floating dictation status pill
```

---

## Acknowledgments

- Originally inspired by [`joeblau/subvox`](https://github.com/joeblau/subvox)
- Visual Speech Recognition (Auto-AVSR `LRS3_V_WER19.1`) inference pipeline and checkpoints via [`amanvirparhar/chaplin`](https://github.com/amanvirparhar/chaplin) and Hugging Face ([`Amanvir/LRS3_V_WER19.1`](https://huggingface.co/Amanvir/LRS3_V_WER19.1), [`Amanvir/lm_en_subword`](https://huggingface.co/Amanvir/lm_en_subword))
- Ultra-instant on-device English dictation via [`senstella/parakeet-mlx`](https://github.com/senstella/parakeet-mlx) and [`mlx-community/parakeet-tdt-0.6b-v2`](https://huggingface.co/mlx-community/parakeet-tdt-0.6b-v2) (NVIDIA Parakeet TDT 0.6B v2)
- Fallback on-device Whisper transcription via [`SYSTRAN/faster-whisper`](https://github.com/SYSTRAN/faster-whisper) (`base.en`)
