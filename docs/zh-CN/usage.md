# 使用说明

[English](../en/usage.md) | 简体中文 | [首页](../../README.zh-CN.md)

## 开始使用

### Windows 和 Android

1. 在「设置 → 转录模型」选择识别方式：本地模型、局域网里的 Windows 主机，或 OpenAI、Gemini。本地模型在同一个面板下载，Windows 上运行它们的程序也在那里。
2. 需要翻译、标题或摘要时，在「设置 → 文字模型」选择一个：本机的 Ollama 等 OpenAI 兼容服务、在线兼容服务，或 OpenAI、Gemini、Anthropic。
3. 回到首页，选麦克风、系统音频或两者，设好源语言和目标语言，点「开始转录」。
4. 点「停止并保存」后，文稿进入「记录」。最后几句、译文和摘要会在后台补齐。

![Windows 版实时转录，每句原文下面是中文译文](../images/windows/live-zh.webp)

手机可以借用电脑上的模型：在电脑的「设备」页开启共享，用手机扫描二维码配对。步骤见[连接 Windows 主机](remote-processing.md)。

### Mac

1. 按 ⌘, 打开设置，在「语音」里下载模型或保存 API 密钥。新安装默认用 Nemotron 英语版，约 662 MB；中文等语言可以下载约 682 MB 的多语言版。
2. 需要翻译或摘要时，在「文本」里选择服务和模型。
3. 在窗口底部的控制栏里选音源、语音模型和语言，按需打开「翻译」和「摘要」，点「开始」。缺少模型、密钥或权限时，「开始」上方会说明，并给出处理它的按钮。
4. 停止后，文稿出现在侧栏里。

![Mac 版实时转录，侧栏列出以前的记录](../images/macos/live-zh.webp)

### iPhone 和 iPad

1. 点底部的红色录音键。第一次会请求麦克风权限；还没有填密钥时，会先弹出填写 API 密钥的面板。
2. 录音键旁边的胶囊写着当前的语音模型。点它可以换模型、选择翻译成哪种语言，或开关「摘要」和「保存录音」。
3. 更细的选择在「设置」的「语音模型」和「LLM」里。
4. 录音可以在锁屏后继续，锁屏和灵动岛上能暂停和停止。

<p>
  <img src="../images/ios/iphone-library-zh.webp" width="24%" alt="iPhone 版的记录列表">
  <img src="../images/ios/iphone-live-zh.webp" width="24%" alt="iPhone 版的录音页">
  <img src="../images/ios/ipad-library-zh.webp" width="36%" alt="iPad 版左边是记录列表，右边是文稿">
</p>

## 字幕

Windows、Mac 和 Android 有悬浮字幕，可以显示双语，也可以只显示译文，字号和显示几句都能调。Windows 和 Android 还能只显示原文，并调整字体和透明度。

![Windows 版悬浮字幕，显示最近两句英文和中文译文](../images/windows/captions-zh.webp)

<p>
  <img src="../images/android/live-zh.webp" width="24%" alt="Android 版实时转录">
  <img src="../images/android/captions-zh.webp" width="24%" alt="Android 版悬浮字幕叠在另一个应用上">
</p>

iPhone 和 iPad 没有悬浮字幕。在录音页点右上角的「字幕」，会切换成黑底大字的全屏字幕。

## 转录文件

切换到「文件」（Mac 上叫「文件转写」），加入一个或多个文件后开始。Mac 可以拖入整个文件夹。iPhone 和 iPad 点右上角的加号，从「文件」或相册导入。

![Windows 版的文件队列，有三个音频文件等待处理](../images/windows/files-zh.webp)

Mac 版的队列会标出缺少译文或摘要的文件，点「重试」只补缺的部分，不会重新转录。

![Mac 版的文件队列，其中一个文件可以重试翻译和摘要](../images/macos/files-zh.webp)

Windows 和 Android 版处理文件时还可以打开「转录优化」，统一人名和术语、修正听错的词，并合并被切断的句子。原文和每处修改都能查看。人名和术语的写法可以自己指定。

这两个平台会让同一个人名前后用同一种译法。对语气或译名有要求时，写在「设置 → 文字模型」的翻译要求里。

## 文稿

文稿可以搜索、复制、改标题和删除。在 Windows、Android 和 Mac 上还能找到对应的原文件。缺少的译文和摘要可以之后再补。

导出格式有 TXT、Markdown、网页（HTML）、SRT 和 WebVTT。可以一次选多份导出；Windows 和 Android 还能同时选几种格式。Windows 和 Android 导出的网页可以带上原来的音视频，播放时高亮当前的句子。

| Windows | Mac |
| --- | --- |
| ![Windows 版的文稿页，上方是摘要，下面是双语正文](../images/windows/record-zh.webp) | ![Mac 版的文稿页，上方是摘要，下面是双语正文](../images/macos/transcript-zh.webp) |

在 Windows 和 Android 上删除文稿不能恢复。Mac 会把文稿和它的录音移到废纸篓。iPhone 和 iPad 会放进「最近删除」，保留 30 天。导入的原文件都不会被删除。

## 各平台的差别

| | Windows | Android | Mac | iPhone、iPad |
| --- | --- | --- | --- | --- |
| 音源 | 麦克风和系统音频，可以同时用 | 麦克风和系统音频，可以同时用 | 麦克风或系统声音，一次一个 | 麦克风 |
| 字幕 | 悬浮 | 悬浮 | 悬浮 | 应用内全屏 |
| 可选语言 | 中、英、日、韩 | 中、英、日、韩 | 12 种 | 12 种 |
| 文件格式 | WAV、MP3、M4A、FLAC、OGG、Opus、AAC、WMA、MP4、MKV、WebM、MOV | 与 Windows 相同 | WAV、M4A、MP3、AAC、AIFF、MP4、MOV | 系统能打开的音频和视频 |
| 保存实时录音 | 不保存 | 不保存 | 默认保存，可关闭 | 默认保存，可关闭 |
| 转录优化 | 有 | 有 | 没有 | 没有 |
| 局域网共享 | 主机或客户端 | 客户端 | 没有 | 没有 |

可选语言指说话的语言和翻译成的语言，12 种是中文、英语、日语、韩语、西班牙语、法语、德语、葡萄牙语、意大利语、俄语、阿拉伯语和印地语。使用 OpenAI 或 Gemini 时，说话的语言可以自动识别。实际能识别哪些语言，还要看所选的模型。

各平台能用哪些识别引擎，见[模型说明](models.md)。所有平台都有简体中文和英文界面，以及浅色和深色外观。Windows 和 Android 还可以在琥珀和基线两种配色之间选择。

## 已知限制

- 识别和翻译会出错。带「≈」的时间是估算值。
- 不区分说话人，应用内也不能回放录音。
- 文件能否读取取决于它的实际编码，扩展名对不代表一定能打开。
- 使用 OpenAI 或 Gemini 实时转录时断网，录音会继续并自动重连。断网太久会有一段缺字，文稿里会标出来。iPhone 和 iPad 版会在恢复后用录下的音频补上这一段。
- 用云端服务直接翻译语音时，原文和译文可能分句不同，对不准的地方会提示你核对。
- Android 无法采集通话和受保护内容的声音。
- Android 只能在本机运行 Nemotron 流式模型。想用 Whisper，要连接一台 Windows 主机。
