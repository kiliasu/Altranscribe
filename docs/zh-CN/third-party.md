# 第三方组件与许可

[English](../en/third-party.md) | 简体中文 | [首页](../../README.zh-CN.md)

项目原创代码采用 [MIT 许可证](../../LICENSE)，随包组件继续遵循各自的许可证，许可证文本已包含在安装包中。重新分发时保留原始许可证和版权文件。

## 字体

Roboto Flex 使用 SIL OFL 1.1，Material Symbols Rounded 使用 Apache 2.0。转换后的字体和图标子集属于修改版本；Roboto 和 Noto Sans SC 的许可证也保留在字体目录中。详见 [字体来源记录（英文）](../../assets/fonts/README.md)。

## Silero VAD

随包附带的 Silero 模型用于本地 Whisper 的语音检测，并找出切分文件的停顿处，不是转录模型，采用 [MIT 许可证](../../assets/models/Silero-LICENSE.txt)。固定来源与校验值见 [模型来源记录（英文）](../../assets/models/README.md)。

## RNNoise 与 SpeexDSP

RNNoise 用于降噪，SpeexDSP 用于重采样。源码、局部修改及模型校验值见 [原生依赖记录（英文）](../../native/third_party/README.md)。保留 [RNNoise 许可证](../../native/third_party/rnnoise/COPYING)和 [SpeexDSP 许可证](../../native/third_party/speex/COPYING)。

## OpenCC

Android 使用 OpenCC 字典进行简体中文转换，采用 [Apache 2.0 许可证](../../assets/opencc/LICENSE)。详见 [字典来源记录（英文）](../../assets/opencc/README.md)。

## FFmpeg

Windows 和 Android 版随包提供 FFmpeg 8.1.2（LGPL 2.1+），分别是 `ffmpeg.exe` 和共享库，由[官方源码包](https://ffmpeg.org/releases/ffmpeg-8.1.2.tar.xz)通过 `scripts/build-windows-ffmpeg.sh` 和 `scripts/build-android-ffmpeg.sh` 构建，不含 GPL、非自由和网络组件。GitHub 上的每个发布都会附上该源码包和构建脚本；另见[开发说明（英文）](../CONTRIBUTING.md#distribution)。

## 二维码配对

Windows 主机使用 Dart 包 [qr](https://pub.dev/packages/qr)（BSD 3-Clause）绘制配对二维码，其许可文本包含在应用的许可列表中。Android 使用 [ZXing](https://github.com/zxing/zxing) core 和 Jetpack [CameraX](https://developer.android.com/media/camera/camerax) 扫描，两者均为 Apache 2.0，未做修改。

## sherpa-onnx 与 ONNX Runtime

Nemotron 流式识别通过 [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)（Apache 2.0）的 Dart 包实现，其中附带 [ONNX Runtime](https://github.com/microsoft/onnxruntime)（MIT）。模型本身按需下载，不随应用分发：英文模型采用 [NVIDIA Open Model License](https://www.nvidia.com/en-us/agreements/enterprise-software/nvidia-open-model-license/)，3.5 多语言模型采用 [OpenMDW 1.1](https://openmdw.ai/license/1-1/)，见[模型说明](models.md)。

## whisper.cpp

本地 Whisper 在 [whisper.cpp](https://github.com/ggml-org/whisper.cpp)（MIT）中运行，由应用作为本机服务启动。它不随应用分发：Windows 版程序按需从该项目的 GitHub 发布页下载，也可以由用户自备。NVIDIA GPU 版附带 NVIDIA 的 CUDA 运行库，这些库沿用 NVIDIA 的许可。Whisper 模型按需下载，采用 MIT 许可证，见[模型说明](models.md)。

## NeMo-Speech.cpp 与 Nemotron 3.5 Transcribe

Nemotron 3.5 Transcribe 在 NVIDIA 的 [NeMo-Speech.cpp](https://github.com/NVIDIA/NeMo-Speech.cpp)（Apache 2.0）中运行，由应用作为本机服务启动。它不随应用分发：Windows 版程序按需从该项目的 GitHub 发布页下载，附带 NVIDIA 的 CUDA 运行库及其许可，也可以另行安装。模型按需下载，采用 [OpenMDW 1.1](https://openmdw.ai/license/1-1/)，是 AtomicChat 对 NVIDIA 权重的 GGUF 转换，见[模型说明](models.md#nemotron-35-transcribe)。

## CrispASR 与 Cohere Transcribe 2.0

Cohere Transcribe 2.0 在 [CrispASR](https://github.com/CrispStrobe/CrispASR)（MIT）中运行，由应用作为本机服务启动。它不随应用分发：Windows 版程序按需从该项目的 GitHub 发布页下载，也可以由用户自备。NVIDIA GPU 版附带 NVIDIA 的 CUDA 运行库，这些库沿用 NVIDIA 的许可。模型按需下载，采用 [Apache 2.0](https://www.apache.org/licenses/LICENSE-2.0)，是 CrispASR 作者对 Cohere 权重的 GGUF 转换，见[模型说明](models.md#cohere-transcribe-20)。

## Mac 版

Mac 应用随包带有 whisper.cpp（MIT）、sherpa-onnx（Apache 2.0）、ONNX Runtime（MIT）、FluidAudio、mlx-audio-swift 和 mlx-swift，以及它们的 Swift 依赖。许可证文本在应用的 `Contents/Resources/Licenses` 等位置。Parakeet、Cohere Transcribe 和 Nemotron 的模型按需下载，许可见应用设置里对应模型的说明。

## iPhone 和 iPad 版

不带上面这些识别引擎。语音识别使用系统自带的 Apple 语音，或 OpenAI、Gemini。
