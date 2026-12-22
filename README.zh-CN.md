<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/logo-on-dark.png"><img src="docs/images/logo-on-light.png" width="200" alt="Altranscribe 图标"></picture></p>

# Altranscribe

[English](README.md)

把正在听的内容实时转成文字，同时翻译成你要的语言。声音可以来自麦克风、设备正在播放的内容，也可以是现成的录音和视频。

听外语讲座、开会、看没有字幕的视频时，可以边听边看双语文字。结束后会得到一份文稿，可以搜索和导出，也可以附上标题和摘要。

<p align="center">
  <img src="docs/images/macos/live-zh.webp" width="75%" alt="Mac 版正在转录一段英文讲座，每句原文下面是中文译文">
  <img src="docs/images/ios/iphone-live-zh.webp" width="22%" alt="iPhone 版的录音页，同一段讲座的译文和原文">
</p>

## 功能

### 实时转录和翻译

边听边出文字和译文，原文和译文逐句对照。Windows 和 Android 可以同时收麦克风和系统声音，Mac 一次选其中一个，iPhone 和 iPad 收麦克风的声音，锁屏后继续录。使用云端服务时断网，会话不会结束，网络恢复后自动接上。

<p align="center">
  <img src="docs/images/windows/live-zh.webp" width="70%" alt="Windows 版实时转录，每句英文下面是中文译文">
  <img src="docs/images/android/live-zh.webp" width="25%" alt="Android 版实时转录，每句英文下面是中文译文">
</p>

### 悬浮字幕

在 Windows、Mac 和 Android 上，字幕可以叠在其他窗口上，看视频或开会时不用来回切换。可以显示双语，也可以只看译文，字号和句数都能调。iPhone 和 iPad 上是应用内的全屏字幕。

<p align="center">
  <img src="docs/images/windows/captions-zh.webp" width="60%" alt="Windows 版悬浮字幕，显示最近两句英文和中文译文">
</p>

### 转录文件

一次加入多个录音或视频，依次转成文稿，并按需要翻译、写标题和摘要。Windows 和 Android 版还可以统一人名和术语，修正听错的词。

<p align="center">
  <img src="docs/images/macos/files-zh.webp" width="53%" alt="Mac 版的文件队列，有完成的、等待的和可以重试的文件">
  <img src="docs/images/windows/files-zh.webp" width="42%" alt="Windows 版的文件页，三个音频文件等待处理">
</p>

### 文稿

每次转录都会存成一份文稿，可以搜索、复制和改标题，缺少的译文和摘要之后也能补上。导出格式有 TXT、Markdown、网页、SRT 和 WebVTT。

<p align="center">
  <img src="docs/images/windows/record-zh.webp" width="64%" alt="Windows 版的文稿页，上方是摘要，下面是双语正文">
  <img src="docs/images/ios/ipad-library-zh.webp" width="30%" alt="iPad 版左边是记录列表，右边是文稿">
</p>

### 模型

每个平台都有能在本机运行的识别模型，也可以填自己的 API Key，用 OpenAI 或 Gemini 识别。翻译和摘要由你选的文字模型完成，支持 OpenAI、Gemini、Anthropic，以及 Ollama 等 OpenAI 兼容服务。Android 手机还可以[使用 Windows 电脑上的模型](docs/zh-CN/remote-processing.md)。

| 平台 | 在本机运行的识别模型 |
| --- | --- |
| Windows | Whisper、Nemotron、Cohere Transcribe |
| Mac | Whisper、Nemotron、Parakeet、Cohere Transcribe、Apple 语音 |
| Android | Nemotron |
| iPhone、iPad | Apple 语音 |

语言、大小和硬件要求见[模型说明](docs/zh-CN/models.md)。

## 平台和下载

| 平台 | 系统要求 | 版本 | 安装 |
| --- | --- | --- | --- |
| Windows | Windows 10 或 11，x64 | 2.0.0 | 下载 zip，解压后运行；转录文件还要装 FFmpeg |
| Mac | macOS 26 及以上，Apple 芯片 | 2.0.0 | 下载 DMG，双击打开，在弹出的窗口里把应用拖进「应用程序」 |
| Android | Android 10 及以上，ARM64 | 2.0.0 | 下载并安装 APK |
| iPhone、iPad | iOS 27、iPadOS 27 及以上 | 1.0.0 | 需[自行构建](docs/zh-CN/install.md#iphone-和-ipad) |

安装包都在 [Releases](https://github.com/kiliasu/Altranscribe/releases)。Windows 版没有代码签名，Mac 版没有经过 Apple 公证，第一次打开会被系统拦下，放行方法见[安装说明](docs/zh-CN/install.md)。iPhone 和 iPad 版只能收麦克风的声音，收不到其他应用正在播放的内容。

装好后先下载一个本地模型，或者填入 API Key，然后就能开始。步骤见[使用说明](docs/zh-CN/usage.md)。

## 隐私

- 应用没有账号，也不收集使用数据。文稿保存在你自己的设备上。
- 识别和文字处理均使用本地模型时，内容不会离开设备。使用云端服务时，音频和相关文字会发送给所选的提供商，费用由该提供商收取。
- Windows 和 Android 版不保存实时录音。Mac、iPhone 和 iPad 版默认保存，可以关闭。

数据放在哪里、密钥怎么保存，见[隐私说明](docs/zh-CN/privacy.md)。

识别和翻译都会出错，重要内容请对照原声核对。

## 文档

- [安装说明](docs/zh-CN/install.md)，包括从 1.0.0 升级和从源码构建
- [使用说明](docs/zh-CN/usage.md)，包括各平台的差别
- [模型说明](docs/zh-CN/models.md)和[云端服务](docs/zh-CN/cloud-providers.md)
- [让手机使用电脑上的模型](docs/zh-CN/remote-processing.md)（Android 和 Windows）
- 技术说明：[Mac](apple/README.md)、[iPhone 和 iPad](apple/iOS/README.md)、[参与开发（英文）](docs/CONTRIBUTING.md)

## 许可证

应用代码采用 [MIT](LICENSE) 许可证。第三方组件和模型各有自己的许可证，见[第三方组件与许可](docs/zh-CN/third-party.md)。
