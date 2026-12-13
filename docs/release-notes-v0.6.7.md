# amanu 0.6.7

- Upgraded local Russian transcription to **GigaAM v4** (`gigaam-v4-e2e-rnnt-Q8_0.gguf`, ~243 MiB) on `transcribe.cpp` 0.6.0, with automatic cleanup of leftover GigaAM v3 weights on upgrade or deletion.
- Enabled native long-form transcription for GigaAM (`TRANSCRIBE_FEATURE_LONG_FORM`): recordings are passed whole instead of split into blind 20-second chunks, removing garbled words at chunk seams and failures on sub-20 ms trailing tails, while grouping token-level timestamps into timed segments for accurate two-track speaker interleaving.
- Fixed calendar matching for back-to-back calls: ended events are no longer matched to newly started recordings, overlapping ties prefer non-declined, accepted, and confirmed calls, and a fresh microphone-triggered recording starting up to 3 minutes early hands off from an already-handled call to the next back-to-back slot.
- Added **Command-Delete** (`⌘⌫` and forward delete) in the **Recordings** window while the list holds focus (keeping speaker-name text editing untouched), with Trash confirmation, double-delete protection, and selection preserved at the same row position after removal.
- Added optional **Claude Code** and **Codex** CLI model and reasoning effort overrides under **Settings → Advanced** (`summary.claude_cli_model`, `summary.claude_cli_effort`, `summary.codex_cli_model`, `summary.codex_cli_effort`), keeping Setup uncluttered and preserving backwards-compatible fallback from `summary.model`.

## Compatibility

- Universal binary for Apple Silicon and Intel Macs running macOS 14.2 or later. Local Whisper and GigaAM run on both Apple Silicon and Intel CPUs; Parakeet, live transcription, and local speaker diarization require Apple Silicon. Intel support has not been tested on physical hardware.
