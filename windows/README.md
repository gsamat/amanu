# Amanu for Windows

The public Windows release is **0.6.8**, for Windows 11 24H2 or later on x64. It uses a native
C#/.NET 10 and WPF application, a separate core library, WASAPI capture, and
Velopack packaging. The installer and application are signed as **Fands
Software LLC** through Microsoft Artifact Signing.

[Installer](https://amanu.me/win.exe) ·
[Portable ZIP](https://github.com/gsamat/amanu/releases/download/windows-v0.6.8/Amanu-stable-Portable.zip) ·
[Release notes](https://github.com/gsamat/amanu/releases/tag/windows-v0.6.8)

The [main README](../README.md) covers installation, requirements, and
configuration. The [hardware checklist](https://github.com/gsamat/amanu/blob/windows-v0.6.8/windows/BETA.md) covers manual testing.
The original [design](https://github.com/gsamat/amanu/blob/windows-v0.6.8/docs/specs/2026-09-20-windows-app-design.md) records the
architecture decisions; its beta distribution gates describe the original
plan, rather than the current signed release.

## Get the source

Windows currently has a separate development branch. The repository's default
branch does not yet contain the released Windows implementation. To reproduce
0.6.8, use the release tag:

```powershell
git clone --branch windows-v0.6.8 https://github.com/gsamat/amanu.git amanu-windows
cd amanu-windows\windows
```

The commands below run from that `windows` directory. They describe the public
release source, which is newer than the earlier beta tree in some checkouts.

## Build and test

Install Git, the .NET 10 SDK, CMake, and Visual Studio 2022 C++ Build Tools with
Desktop development with C++ and a Windows 11 SDK. Use a developer PowerShell
with CMake and the MSVC toolchain available. Install the
[Vulkan SDK](https://vulkan.lunarg.com/sdk/home#windows) as well to build GPU
support into the final-transcript runtime; without it the build warns and
produces a processor-only runtime.

For managed-code development:

```powershell
dotnet restore Amanu.Windows.slnx
dotnet build Amanu.Windows.slnx -c Release --no-restore
dotnet test tests\Amanu.Core.Tests\Amanu.Core.Tests.csproj -c Release --no-restore
dotnet test tests\Amanu.Audio.Tests\Amanu.Audio.Tests.csproj -c Release --no-restore
dotnet test tests\Amanu.Live.Tests\Amanu.Live.Tests.csproj -c Release --no-restore
dotnet run --project src\Amanu.App\Amanu.App.csproj -c Release
```

A managed build alone does not bundle the native transcription runtimes. To
exercise local and live recognition and create a complete package, run:

```powershell
.\scripts\Build-Release.ps1 -Version 0.6.8
.\artifacts\publish\Amanu.exe
```

The release script restores packages, runs both test projects, publishes a
self-contained x64 app, builds the pinned final-transcript CLI and streaming
runtime, and packages the installer, portable ZIP, and stable update feed in
`artifacts\release`. Users of the finished package need no .NET SDK, CMake,
Python, or separate native runtime installation. Models download from Settings.

Both native builds use portable CPU variants rather than the build computer's
CPU features. When the Vulkan SDK is present, the final-transcript build also
produces `local-runtime-gpu`: the same CLI plus ggml's Vulkan module, kept out
of `local-runtime` so that a broken Vulkan driver cannot affect the processor
runtime. With `transcription.local_device` at `auto` (the default), final
transcripts run through `local-runtime-gpu`, which uses a GPU when Vulkan offers
one, and are retried on `local-runtime` if that fails; `cpu` always uses
`local-runtime`. Live recognition always uses the processor. Both directories
get the CPU discovery/startup check.
It also runs `tests/Test-NativeUnicodePaths.ps1`: the CLI, model, WAV and batch
list are exercised on paths containing Cyrillic, CJK, accented characters,
spaces and emoji. This smoke test uses a generated WAV and deliberately short
model file, so no model download or inference is required. It can also run
against an existing `local-runtime` directory with `-RuntimeDirectory`.
Live recognition uses a separate local Nemotron streaming model; see
[Windows live transcription](https://github.com/gsamat/amanu/blob/windows-v0.6.8/windows/LIVE_TRANSCRIPTION.md)
for the real-time audio harness and CPU/memory behavior.

Builds, tests, and audio/device checks must run on Windows. Cross-compiling on
macOS or a green CI build does not replace testing the actual Windows recording
flow. The release notes record the checks performed for each shipped version.

## Choosing audio devices

The main window shows a microphone selector and a call-audio output selector,
each followed by a test button and measured sound level. **Same as Windows**
follows the Windows default device; a specific device stays selected when it is
disconnected. Selecting a replacement during a recording keeps the same meeting
and the audio already saved. Silence alone does not report a device failure.

Microphone checking creates no meeting or audio file. Output checking plays a
short test signal through the selected device. Checking ends when the window
is hidden. During a meeting, meters normally use the recording's own packets.
The output test temporarily measures the selected endpoint without changing the
scope of the meeting recording.

The settings `microphone_device` and `output_device` are stable WASAPI endpoint
IDs; an empty value means Windows defaults. An existing `system_audio=app`
setting is preserved. Choosing an output for automatic endpoint recording asks
explicitly before including music and notifications from that device.
Device interruptions are recorded locally as timeline events in
`audio-events.jsonl` next to the meeting's audio; missing audio is not recovered.

## Signing and release packaging

Local builds are unsigned by default. `Build-Release.ps1` accepts
the shared version from `VERSION`. After Velopack packaging, both the local
script and the release workflow run `Set-ReleaseInstallerName.ps1` to produce
`Amanu-<version>-Setup.exe`, update `assets.stable.json`, and generate
`SHA256SUMS` for the final filenames. Renaming preserves the installer's signed
bytes. Use a clean release output directory for a new build; an existing
versioned installer is never overwritten. The published 0.6.3 installer retains
its original filename; future releases use the versioned name.

`Build-Release.ps1` also accepts
`-CertificatePath` and `-CertificatePassword` for local certificate signing.
Do not put signing credentials in the repository or public logs.

The **Windows release** GitHub Actions workflow (`windows-beta.yml`, retaining
its historical filename) signs through Azure Artifact Signing with OIDC and
the `windows-signing` GitHub Environment. Its configuration uses
`AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_ARTIFACT_SIGNING_ENDPOINT`,
`AZURE_ARTIFACT_SIGNING_ACCOUNT`, and `AZURE_ARTIFACT_SIGNING_PROFILE`.
The Azure login is tenant-only (`allow-no-subscriptions: true`); the signing
identity needs the Certificate Profile Signer role on the profile.

The workflow signs first-party payloads and the generated launcher/updater,
then verifies signatures, publisher, and timestamp for Setup and files
extracted from the update package and portable ZIP. DLLs with valid signatures keep them. The workflow
signs unsigned DLLs before packaging. Downloadable workflow artifacts require Azure
signing. An optional PFX configuration remains available through
`WINDOWS_BETA_CERTIFICATE_BASE64` and `WINDOWS_BETA_CERTIFICATE_PASSWORD`.
See the [released workflow](https://github.com/gsamat/amanu/blob/windows-v0.6.8/.github/workflows/windows-beta.yml)
for the exact gates.

The current Windows release branch also validates the installed payload
and silent installation/removal for Microsoft Store after packaging. See
[Store staging and submission](https://github.com/gsamat/amanu/blob/master/docs/releasing.md#microsoft-store-exe-x64).
The Store can lag behind [direct downloads](https://amanu.me/win.exe) during review.

For a signed test build, select the Windows branch and package version in
Actions. Keep `publish_release` disabled and `upload_artifact` enabled. This
produces a downloadable signed artifact without publishing an automatic update.
Enabling `publish_release` creates a Windows GitHub release with the complete
stable Velopack feed. Windows tags use `windows-v<version>`; macOS uses the same version number;
its Sparkle feed remains separate.

## Command-line components

Windows has no public Amanu CLI. Recording, import, retry, retranscription,
speaker renaming, and Settings are available in the app and system tray.
`transcribe-cli.exe` and the streaming worker are internal components bundled
with Amanu.

Claude Code and Codex are optional summary backends. Settings detects supported
standalone and desktop-bundled installations, including Claude Desktop from
the Microsoft Store. Use Settings to install or sign in to the selected CLI;
its subscription login can be separate from the desktop chat app's login.
These backends receive transcripts for cloud processing.

## Scoop package

The repository includes a [Scoop manifest](packaging/scoop/amanu.json) for the
public portable ZIP. Save it as `amanu.json` and, with Scoop already installed,
run from the folder containing that file:

```powershell
scoop install .\amanu.json
```

This installs Windows 0.6.8 with a pinned SHA-256 and Start menu shortcut.
It has no built-in updater. When preparing a newer manifest, update both the
version-specific URL and SHA-256 from the new release's `SHA256SUMS`; validate
the archive layout and the launcher's signature on Windows. To upgrade, quit Amanu, run
`scoop uninstall amanu`, then install the updated manifest. Its recordings, models, credentials, and settings are outside the
Scoop package directory.

The Scoop manifest has not been submitted to Scoop Extras.

## WinGet package

Windows 0.6.6 is submitted in [draft PR #447426](https://github.com/microsoft/winget-pkgs/pull/447426).
Its manifest and signed public installer were verified on Windows. Isolated installation,
upgrade and uninstall were not tested for this version; catalog validation remains pending.

`FandsSoftware.Amanu` 0.6.1 is submitted in
[Microsoft's package repository PR](https://github.com/microsoft/winget-pkgs/pull/445053).
Microsoft's validation checks have passed; it is awaiting review. A public
`winget install` command is not available yet. The
[manifest set and maintenance instructions](packaging/winget/README.md)
are kept here for subsequent Windows releases. Amanu has no published
Chocolatey package yet.

The signed 0.6.5 installer is submitted in [PR #445793](https://github.com/microsoft/winget-pkgs/pull/445793).
Local manifest validation and all Microsoft validation checks passed. Clean installation,
native upgrade from 0.6.4, and uninstall were verified in a temporary Windows profile.
The PR is ready for review;
WinGet availability will be confirmed after the catalog PR is merged.
