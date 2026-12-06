# amanu 0.6.6

- Added independent real-time dBFS segment level meters for **Microphone** and **Other side** (system audio) in the status window during recording.
- Added opt-in local far-side speaker diarization (`transcription.local_diarization`, Apple Silicon) via FluidAudio’s offline VBx model to split remote speakers into `them A`, `them B`, etc. without leaving the Mac.
- Added unified **Recognition language** controls (**Automatic** vs **Fixed** mode, including custom language codes) across all transcription engines, plus opt-in local Silero VAD (`transcription.whisper.vad`) for Whisper.
- Added `amanu transcribe <file>...` CLI command to transcribe standalone audio/video files to `.txt`, `.srt`, `.vtt`, or `--stdout` using your configured engine and cached by content hash without cluttering `~/Recordings` (with optional `--summary` and `--save-to-recordings`).
- Enabled local Whisper and GigaAM transcription on Intel Macs (CPU), while keeping Parakeet, live transcription, and local diarization gated to Apple Silicon.
- Choose which calendars Amanu watches under **Settings → Setup → Access → Calendar → Choose Calendars…**, and start matching events immediately after granting calendar access without relaunching.
- Automatically detect and follow iPhone calls relayed to your Mac through Apple’s call audio service (`avconferenced`).
- Replace a saved cloud transcription API key (AssemblyAI, OpenAI, or ElevenLabs) directly from Setup/Settings without switching your active provider.
- Allow the Mac to idle-sleep between meetings while keeping App Nap off and holding sleep off during recording and transcription.
- Added **Copy summary** (copies both Markdown and unstyled rich text) in Recordings, refined Russian UI wording, and fixed nested ordered list numbering in Markdown previews.
- Long OpenAI recordings now stream in 5-minute pause-aligned pieces in parallel with voice references carried across pieces, avoiding the 1400-second API limit.
- Improved microphone reliability: moved mid-session rebuilds off the main thread with a signal watchdog (preventing AirPods disconnect freezes), wrapped AVFAudio Objective-C exceptions cleanly, fixed silent capture on multichannel discrete audio interfaces (such as RME Babyface), and fixed route-change deadlocks and restart races.
- Improved local transcription & echo cancellation: gated sub--60 dBFS digital silence in LocalVQE reference tracking, skipped digitally silent tracks before local ASR (preventing Whisper hallucinations on muted system audio), and fixed oversized Parakeet recordings, stereo downmix, live mic relay, and 16 kHz mono AAC extraction.
- Improved post-processing diagnostics and recovery: keep failed CLI stderr tails without echoed prompts, detect signed-out CLIs clearly, and allow retrying failed speaker naming or summaries manually from Recordings or `amanu process`.
- Fixed Recordings window crashes when deleting a session, right-click re-transcription targeting, speaker rename commit on focus loss, and hardened Markdown preview links, Codex MCP config parsing, LaunchServices flag filtering, secret file permissions, and release signing timestamp checks.

## Compatibility

- Universal binary for Apple Silicon and Intel Macs running macOS 14.2 or later. Local Whisper and GigaAM run on both Apple Silicon and Intel CPUs; Parakeet, live transcription, and local speaker diarization require Apple Silicon. Intel support has not been tested on physical hardware.
