# Streamline

Local voice dictation for macOS. Press a hotkey, speak, and the text is pasted into whatever app you are in. Speech is transcribed on your Mac by NVIDIA's Parakeet model; no audio or text leaves the machine.

## Features

- Global triggers, both always active:
  - **fn**: tap twice to start hands-free and tap once to stop, or hold to talk and release to finish.
  - **Control + Option**: tap together to start and again to stop, or hold to talk and release to finish.
  - Esc cancels a recording.
- On-device transcription with Parakeet TDT 0.6b v2 (English), run through Core ML by [FluidAudio](https://github.com/FluidInference/FluidAudio).
- Filler-word removal and a custom dictionary ("when I say X, write Y").
- Dashboard with total words, average words per minute, day streak, a 14-day chart and history.
- Everything is stored in one SQLite file at `~/Library/Application Support/Streamline/streamline.sqlite`.

## Requirements

- Apple Silicon Mac, macOS 14 or later
- Xcode command line tools (Swift 5.10 or later)

## Build

```sh
./build.sh           # builds build/Streamline.app
./build.sh install   # also copies it to /Applications
```

The first launch downloads the model (about 450 MB) from Hugging Face. After that the app works offline.

## Permissions

Streamline asks for two permissions on first launch:

- **Microphone**, to record while you dictate.
- **Accessibility**, to see the global hotkey and to paste into other apps.

The app is ad-hoc signed, so macOS treats every rebuild as a new app: after rebuilding, switch Streamline back on under System Settings → Privacy & Security → Accessibility (`./build.sh install` clears the stale entry so macOS asks again).

For the fn trigger, set System Settings → Keyboard → "Press 🌐 key to" to "Do Nothing".

## Licence

MIT. FluidAudio is Apache 2.0, and the Parakeet model is released by NVIDIA under CC BY 4.0.
