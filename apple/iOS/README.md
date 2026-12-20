# Altranscribe for iPhone and iPad

原生 iOS / iPadOS 应用，最低系统 iOS 27 / iPadOS 27。界面使用 SwiftUI，按 iOS 27 的 Liquid Glass 规范，从手机和平板的用法出发单独设计，不沿用桌面版的布局；非界面逻辑（Gemini 实时连接、句子合并、存储、导出、中英文文案）复用 `apple/Sources/AltranscribeCore`，Mac 应用的行为不变。

当前版本 0.2.0（构建号 2），仍在开发中。

## 界面与交互

- 打开就是转写记录列表，底部正中是红色录音键，上方一枚胶囊写着这次要听的语言和翻译目标（如「自动 → 中文」）。点胶囊打开「选项」：翻译为、语言、语音模型、保存录音、降低背景噪音，改动立即生效。设置在右上角齿轮里，只有 Gemini API 密钥、Apple 语音的语言下载和版本号。
- 录音是一个专注的页面：正文按段落排，字号放大；直译时译文在前、原文灰色在上。底部左边是红点、计时和电平，正中是停止键（就在录音键原来的位置），右边是暂停。新文字到来时自动跟随，向上滚动后出现「跳到最新」。
- 下滑录音页收起成底部的一条录音条（红点、计时、最新一句、停止），可以继续翻看列表或读别的文稿；点它回到录音页。
- 停止后落到这份文稿的阅读页：标题、日期和时长，然后是段落；时间戳默认不显示，可在「更多」里打开。分享菜单可拷贝全文，或导出 TXT、Markdown、HTML、SRT、WebVTT。
- iPad 用系统分栏：左边列表，右边阅读；开始录音时侧栏让开，录音页占满窗口，停止后回来。侧栏收起时，详情页底部有一个小号录音键。正文宽度限制在约七十个字符以内，宽窗口里居中。
- 断网不会停止录音：计时旁出现断网图标，恢复后自动接着转写；断网那段在文中标出时间范围，用录下的音频补转，失败时可以重试。
- 第一次点录音键时才请求麦克风权限；选的是 Gemini 而没有密钥时，先弹出填写密钥的面板，填好即开始。录音可在后台继续，来电等中断会自动暂停，中断结束后只恢复被它暂停的录音；拔出耳机等线路变化后继续使用剩下的麦克风。保存的录音在「文件」App 的「我的 iPhone / iPad › Altranscribe › Recordings」里。
- 玻璃只用在控件层，内容滚到控件下面时由系统的边缘效果淡出。强调色为近黑 / 近白，选中为灰色；红色只表示录音，橙色表示需要处理。界面里的间距只取 `Design/Metrics.swift` 中的一套刻度（4、8、12、16、20、24、32、44），页边距和可读宽度从系统读取。

识别引擎：Gemini 实时模型（`gemini-transcribe-live-1`，可选 `gemini-3.5-transcribe-live`）、Gemini 实时直译（`gemini-4-live-translate`），以及本机的 Apple 语音（SpeechAnalyzer）。设备上没有 Apple 语音时（例如模拟器）只提供 Gemini。

## 本地构建

需要 Xcode 27 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）。工程文件由 `project.yml` 生成，在本目录运行：

```bash
xcodegen generate
open Altranscribe.xcodeproj
```

在 Xcode 中选择 `AltranscribeApp` 方案和一台 iPhone 或 iPad 模拟器运行。命令行测试：

```bash
xcodebuild -project Altranscribe.xcodeproj -scheme AltranscribeApp -destination 'platform=iOS Simulator,name=iPhone 18 Pro' test
```

检查界面里没有写死的间距数值：

```bash
./Scripts/check-metrics.sh
```

模拟器没有 Apple 语音，调试版本提供只在本机使用的示例数据，便于检查界面而不用真实密钥：`-AltranscribeSampleLibrary YES` 写入一组示例记录，`-AltranscribeDemo YES` 用太阳能讲座示例文本模拟实时会话，`-AltranscribeDemoAutostart YES` 启动后直接开始，`-AltranscribeDemoTranslate zh` 模拟译成中文的直译，`-AltranscribeDemoOffline YES` 在第四句时模拟断网。正式版本不包含这些代码。
