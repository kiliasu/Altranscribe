# Third-party notices

English | [简体中文](../zh-CN/third-party.md) | [Home](../../README.md)

Original project code uses the [MIT License](../../LICENSE). Bundled components retain their own licenses, and their license texts ship inside the app package. Keep the original license and copyright files when redistributing them.

## Fonts

Roboto Flex uses SIL OFL 1.1; Material Symbols Rounded uses Apache 2.0. Converted fonts and icon subsets are modified files. Roboto and Noto Sans SC include their license files alongside the fonts. See the [font source notes](../../assets/fonts/README.md).

## Silero VAD

The bundled Silero model detects speech for local Whisper and finds the pauses files are cut at; it is not a transcription model. It uses the [MIT License](../../assets/models/Silero-LICENSE.txt). The pinned source and checksum are in the [model source notes](../../assets/models/README.md).

## RNNoise and SpeexDSP

RNNoise provides denoising; SpeexDSP provides resampling. Source code, local modifications, and model checksums are documented in the [native dependency notes](../../native/third_party/README.md). Preserve the [RNNoise license](../../native/third_party/rnnoise/COPYING) and [SpeexDSP license](../../native/third_party/speex/COPYING).

## OpenCC

Android uses OpenCC dictionaries for Simplified Chinese conversion under [Apache 2.0](../../assets/opencc/LICENSE). See the [dictionary source notes](../../assets/opencc/README.md).

## FFmpeg

The Windows and Android apps bundle FFmpeg 8.1.2 under LGPL 2.1+, as `ffmpeg.exe` and as shared libraries. Both are built from the [official source archive](https://ffmpeg.org/releases/ffmpeg-8.1.2.tar.xz) with `scripts/build-windows-ffmpeg.sh` and `scripts/build-android-ffmpeg.sh`, without GPL, non-free or network components. Each release on GitHub attaches that source archive and the build scripts; see also [Distribution](../CONTRIBUTING.md#distribution).

## QR pairing

The Windows host draws pairing QR codes with the [qr](https://pub.dev/packages/qr) Dart package (BSD 3-Clause); its license text is included in the app's license list. Android scans them with [ZXing](https://github.com/zxing/zxing) core and Jetpack [CameraX](https://developer.android.com/media/camera/camerax), both under Apache 2.0 with no modifications.

## sherpa-onnx and ONNX Runtime

Nemotron streaming recognition uses [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) (Apache 2.0) through its Dart package, which bundles [ONNX Runtime](https://github.com/microsoft/onnxruntime) (MIT). The models themselves are downloaded on request and are not part of the app: the English model under the [NVIDIA Open Model License](https://www.nvidia.com/en-us/agreements/enterprise-software/nvidia-open-model-license/) and the 3.5 multilingual model under [OpenMDW 1.1](https://openmdw.ai/license/1-1/), as listed in the [model guide](models.md).

## whisper.cpp

Local Whisper runs in [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (MIT), started by the app as a local server. It is not part of the app: its Windows build is downloaded on request from the project's GitHub release, or supplied by the user. The build for NVIDIA GPUs includes NVIDIA's CUDA runtime libraries, which keep NVIDIA's license. The Whisper models are downloaded on request under the MIT License, as listed in the [model guide](models.md).

## NeMo-Speech.cpp and Nemotron 3.5 Transcribe

Nemotron 3.5 Transcribe runs in NVIDIA's [NeMo-Speech.cpp](https://github.com/NVIDIA/NeMo-Speech.cpp) (Apache 2.0), started by the app as a local server. It is not part of the app: its Windows build is downloaded on request from the project's GitHub release, with NVIDIA's CUDA runtime libraries and their license, or installed separately. The model is downloaded on request under [OpenMDW 1.1](https://openmdw.ai/license/1-1/): AtomicChat's GGUF conversion of NVIDIA's checkpoint, as listed in the [model guide](models.md#nemotron-35-transcribe).

## CrispASR and Cohere Transcribe 2.0

Cohere Transcribe 2.0 runs in [CrispASR](https://github.com/CrispStrobe/CrispASR) (MIT), which the app starts as a local service. It is not distributed with the app: the Windows program is downloaded on request from the project's GitHub releases, or you can supply your own. The build for NVIDIA GPUs includes NVIDIA's CUDA runtime libraries, which keep NVIDIA's license. The models are downloaded on request under [Apache 2.0](https://www.apache.org/licenses/LICENSE-2.0); they are the CrispASR author's GGUF conversions of Cohere's weights, see [Speech models](models.md#cohere-transcribe-20).

## The Mac app

The Mac app bundles whisper.cpp (MIT), sherpa-onnx (Apache 2.0), ONNX Runtime (MIT), FluidAudio, mlx-audio-swift and mlx-swift with their Swift dependencies. Their license texts are inside the app, in `Contents/Resources/Licenses` and next to it. The Parakeet, Cohere Transcribe and Nemotron models are downloaded on request; the app's settings show each model's license.

## The iPhone and iPad app

It contains none of these engines. Speech recognition uses the system's Apple Speech, or OpenAI or Gemini.
