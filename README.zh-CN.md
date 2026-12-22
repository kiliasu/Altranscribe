<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/logo-on-dark.png"><img src="docs/images/logo-on-light.png" width="200" alt="Altranscribe 图标"></picture></p>

# Altranscribe

[English](README.md)

把正在听的内容实时转成文字，同时翻译成你要的语言。声音可以来自麦克风、设备正在播放的内容，也可以是现成的录音和视频。

<p align="center">
  <img src="docs/images/macos/live-zh.webp" width="75%" alt="Mac 版正在转录一段英文讲座，每句原文下面是中文译文">
  <img src="docs/images/ios/iphone-live-zh.webp" width="22%" alt="iPhone 版的录音页，同一段讲座的译文和原文">
</p>

## 功能

- 边听边出文字和译文，两者逐句对照。Windows、Mac 和 Android 上可以打开悬浮字幕，叠在其他窗口上看。
- 一次加入多个录音或视频，依次转成文稿，并按需要翻译、写标题和摘要。
- 每个平台都有能在本机运行的识别模型，也可以填自己的 API Key 使用 OpenAI 或 Gemini。
- 翻译和摘要由你选的文字模型完成，支持 OpenAI、Gemini、Anthropic，以及 Ollama 等 OpenAI 兼容服务。
- 文稿可以搜索，也可以导出为 TXT、Markdown、网页、SRT 或 WebVTT 字幕。

## 平台和下载

| 平台 | 系统要求 | 版本 | 安装 |
| --- | --- | --- | --- |
| Windows | Windows 10 或 11，x64 | 2.0.0 | 下载 zip，解压后运行；转录文件还要装 FFmpeg |
| Mac | macOS 26 及以上，Apple 芯片 | 2.0.0 | 下载 DMG，拖进「应用程序」 |
| Android | Android 10 及以上，ARM64 | 2.0.0 | 下载并安装 APK |
| iPhone、iPad | iOS 27、iPadOS 27 及以上 | 1.0.0 | 没有上架，也没有安装包，需要用 Mac 和 Xcode 自行构建 |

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
