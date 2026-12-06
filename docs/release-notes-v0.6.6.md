# amanu 0.6.6

- Choose which calendars Amanu watches under **Settings → Setup → Access → Calendar → Choose Calendars…**, and start matching events immediately after granting calendar access without relaunching.
- Automatically detect and follow iPhone calls relayed to your Mac through Apple’s call audio service (`avconferenced`).
- Fixed microphone route-change deadlocks, restart/fallback races, and oversized Parakeet recordings that previously stalled startup or transcription.
- Fixed live transcription dropping raw microphone buffers, interleaved stereo silence/level handling during pause, and stereo right-channel downmix in offline echo cancellation and Whisper/GigaAM.
- Fixed ElevenLabs transcription failing with offline echo cancellation enabled on 16 kHz mono tracks, and adjusted OpenAI slicing bitrate calculation.
- Fixed Recordings window crashes when moving a session to the Trash, right-click re-transcription row targeting, speaker rename commit on focus loss, and clipped summary template editing in Settings.
- Hardened Markdown preview link handling (web links only), Codex CLI MCP config parsing, LaunchServices flag filtering, secret file permissions, and release signing timestamp checks.

## Compatibility

- Universal binary for Apple Silicon and Intel Macs running macOS 14.2 or later. Local transcription requires Apple Silicon; Intel requires a cloud transcription key and has not been tested on physical hardware.
