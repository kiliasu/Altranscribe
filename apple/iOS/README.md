# Altranscribe for iPhone and iPad

原生 iOS / iPadOS 应用，最低系统 iOS 27 / iPadOS 27。界面使用 SwiftUI，按 iOS 27 的 Liquid Glass 规范实现，与桌面版的布局分开设计；非界面逻辑（Gemini 实时连接、句子合并、存储、导出、中英文文案）复用 `apple/Sources/AltranscribeCore`，Mac 应用的行为不变。

当前版本 0.1.0（构建号 1），仍在开发中。

## 界面与交互

- 没有标签栏。iPhone 上是一列：转写记录列表，点开进入文稿；iPad 和宽屏窗口上是两栏：左侧列表，右侧文稿。窗口变窄时两栏自动收成一列，布局只看尺寸类别，不看设备类型。
- 录音控制放在系统底部工具栏：空闲时是「选项」和「开始」；录音时换成红点、计时、输入电平、「暂停」和红色「停止」。控制跟着列表走；列表不在屏幕上时（iPhone 进入文稿、iPad 收起侧栏），控制出现在文稿页底部。
- 文稿页新文字到来时自动跟随最新一行；向上滚动后停止跟随并出现「跳到最新」玻璃按钮。
- 「选项」在 iPhone 上是半高的面板，在 iPad 上是居中的表单：语言、语音模型、保存录音、降低背景噪音，改动立即生效。「设置」里只有 Gemini API 密钥、Apple 语音的语言下载和版本号。
- 玻璃只用在控件层（系统栏、面板、弹出框、菜单、「跳到最新」），内容滚到栏下面时由系统的边缘效果淡出。强调色为近黑 / 近白，选中为灰色；红色只表示录音，橙色表示需要处理。
- 第一次点「开始」时才请求麦克风权限；选的是 Gemini 而没有密钥时，先弹出填写密钥的面板，填好即开始。录音可在后台继续，来电等中断会自动暂停，中断结束后只恢复被它暂停的录音；拔出耳机等线路变化后继续使用剩下的麦克风。保存的录音在「文件」App 的「我的 iPhone / iPad › Altranscribe › Recordings」里。

识别引擎：Gemini 实时模型（`gemini-transcribe-live-1`，可选 `gemini-3.5-transcribe-live`）和本机的 Apple 语音（SpeechAnalyzer）。设备上没有 Apple 语音时（例如模拟器）只提供 Gemini。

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

模拟器没有 Apple 语音，调试版本提供只在本机使用的示例数据，便于检查界面而不用真实密钥：启动参数 `-AltranscribeSampleLibrary YES` 写入一组示例记录，`-AltranscribeDemo YES` 用太阳能讲座示例文本模拟实时会话，`-AltranscribeDemoAutostart YES` 启动后直接开始。正式版本不包含这些代码。
