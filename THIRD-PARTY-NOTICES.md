# Third-party notices

Amanu includes the following open-source components. Exact copies of their
license texts are included in every application bundle under
`Contents/Resources/Licenses`.

| Component | Version | License |
|---|---:|---|
| [TinyASRSwift](https://github.com/cayde-6/TinyASRSwift/tree/v0.1.0) | 0.1.0 | Apache License 2.0 |
| [TinyASR and TinyLID](https://github.com/dkaraush/tinyasr/tree/c2e03f26442ab2e4b9e14c3919a85eede2f86d84) | c2e03f2 | Apache License 2.0 |
| [LocalVQE](https://github.com/localai-org/LocalVQE) (echo canceller) | f53063c | Apache License 2.0 |
| [ggml](https://github.com/ggml-org/ggml), distributed with LocalVQE | c044a8e | MIT |
| [FluidAudio](https://github.com/FluidInference/FluidAudio) | 0.15.5 | Apache License 2.0 |
| fastcluster, distributed with FluidAudio | bundled | BSD 2-Clause |
| vbx, distributed with FluidAudio | bundled | Apache License 2.0 |
| [swift-argument-parser](https://github.com/apple/swift-argument-parser) | 1.8.2 | Apache License 2.0 |
| [Sparkle](https://github.com/sparkle-project/Sparkle) | 2.9.6 | MIT and bundled external notices |
| Ed25519 verification code distributed with Sparkle | bundled | zlib-style license |
| [whisper.cpp](https://github.com/ggml-org/whisper.cpp) | 1.9.4 / b5130 (927cfce) | MIT |
| [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp) | 0.2.0 | MIT |
| ggml, distributed with transcribe.cpp | bundled | MIT |
| miniz, distributed with transcribe.cpp | bundled | MIT |

Amanu itself is available under the [MIT license](LICENSE), retaining the
copyright and license notice of the quill project from which it began.

TinyASR downloads the en-ru-uk recognition model, TinyLID and [Silero VAD](https://github.com/snakers4/silero-vad)
(MIT) from the same pinned revision on demand. Amanu verifies each file by size
and SHA-256 before use.

The optional Whisper speech detector downloads [Silero VAD 6.2.0](https://huggingface.co/ggml-org/whisper-vad)
from whisper.cpp's maintainers. The model is MIT-licensed, revision-pinned,
and verified by size and SHA-256 before use; it is not bundled with the app.

The LocalVQE build uses a small Amanu macOS packaging patch to produce one
self-contained Intel dylib instead of runtime-loaded CPU-variant libraries.
The inference implementation and model are otherwise the pinned upstream work.
