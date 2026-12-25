# amanu 0.6.8

- Added full-text search across your recordings archive in the **Recordings** window (`⌘F` to focus, live filtering with match highlighting in summaries and transcripts) and on the command line via `amanu search` with `--in`, `--speaker`, `--since`, `--max-hits`, and `--json`.
- Added optional cloud live transcription providers on macOS alongside local NVIDIA Nemotron: **Google Gemini** (`gemini-transcribe-live-1`), **OpenAI** (`gpt-live-transcribe`), and **Deepgram** (`nova-3` and `flux-general-multi`). Local mode remains the default so no audio leaves your Mac unless you explicitly choose a cloud provider.
- Fixed a **GigaAM v4** segment-grouping bug where delayed punctuation emitted after a long pause could merge separate speaker turns and stretch timestamps across silence.
- Improved macOS microphone resilience when a call app (such as Zoom) holds a USB headset whose tap fails to deliver audio buffers: Amanu now verifies real buffer delivery, retreats from a silent non-default device to the system default with exponential retry backoff, and shows a persistent warning in the status window while a track is stalled.
- Fixed **In the Dock** icon hiding: turning it off no longer drops open Amanu windows behind other apps, reopening Amanu from Spotlight or Finder keeps the Dock icon hidden and brings the window forward, and the first Dock click on a fresh install is no longer swallowed.
- Fixed multichannel cloud transcription (AssemblyAI, ElevenLabs) to collapse surviving microphone labels to `me` and skip digitally silent tracks, and reduced idle Core Audio polling overhead.

## Compatibility

- Universal binary for Apple Silicon and Intel Macs running macOS 14.2 or later. Local Whisper and GigaAM run on both Apple Silicon and Intel CPUs, and cloud live transcription works on both; Parakeet, local Nemotron live transcription, and local speaker diarization require Apple Silicon. Intel Macs require a cloud transcription key for cloud engines and have not been tested on physical hardware.
