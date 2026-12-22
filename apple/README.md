# Altranscribe for macOS

基于 `origin/dev` 的 `e90c412`，独立实现的原生 macOS 应用。界面使用 SwiftUI / AppKit，音频使用 AVFoundation / Core Audio。本地支持 Nemotron 流式识别（sherpa-onnx / CPU）、Whisper（whisper.cpp / Metal）、FluidAudio（Parakeet / Core ML）、Cohere Transcribe 2.0（MLX / GPU，仅文件）和系统 Apple SpeechTranscriber。不包含 Flutter、WebView 或本地 HTTP 推理服务器。

## 界面预览

> 下图是 2.0.0 的 Mac 界面。当前可下载的 1.0.0 仍使用旧版界面。

在「实时转写」页选择音源、识别引擎和翻译语言。点按「最近」中的卡片可以继续阅读已有文稿。

![实时转写首页、最近记录和底部控制栏](../docs/images/macos/home-zh.png)

| 实时转写 | 文件队列 |
| --- | --- |
| [![深色模式下的英文原文、中文译文和输入电平](../docs/images/macos/live-en.png)](../docs/images/macos/live-en.png) | [![队列显示已完成、待处理和缺少翻译与摘要的项目](../docs/images/macos/files-en.png)](../docs/images/macos/files-en.png) |
| 转写时按时间戳对照原文与译文。 | 语音已转写时，可单独重试缺失的翻译和摘要。 |

| 阅读文稿 | 批量导出 |
| --- | --- |
| [![含摘要和双语时间轴的文稿](../docs/images/macos/transcript-zh.png)](../docs/images/macos/transcript-zh.png) | [![批量导出前的记录选择和格式菜单](../docs/images/macos/export-zh.png)](../docs/images/macos/export-zh.png) |
| 打开文稿查看摘要，也可以复制或分享。 | 按 ⇧⌘E 核对选择数量，再选择导出格式。 |

图中为合成示例。点按小图可看原图，也可以查看 [Mac 历史截图](../docs/images/macos/history/README.md)。

## 界面与交互

最低系统 macOS 26；本机使用 Xcode 27、Swift 6.4、macOS 27.0.1 / Apple Silicon 开发。界面按 macOS 26 设计规范实现：侧栏按日期列出全部记录并可搜索，工具栏、表单、菜单、浮窗、对话框和文件选择器均为系统控件；页面底部的控制栏、录音与文件进度控制条以及悬浮字幕使用系统 Liquid Glass。动效遵循同一套规则：新内容由下方升起，原位状态交叉淡化，页面之间淡化并轻微模糊、保持原尺寸（页面上的文本框、分段控件、开关和进度指示由 AppKit 绘制，缩放会每帧改变它们的尺寸），控制栏和录音控制条在各阶段之间交替淡化，完成的任务以绘制的对勾收尾；开启「减弱动态效果」后只保留淡入淡出。Intel Mac 未验证。

当前版本 2.0.0。窗口只有侧栏和内容两栏。侧栏默认 240 pt（可在 200–270 pt 之间拖动），窗口最小 860×560 pt；侧栏取任何宽度，窗口都能缩到最小尺寸，底部控制栏在最窄时也保持一行（选项依次只留图标）。工具栏和控制栏没有自己的底色，正文和文件队列滚到它们下面时逐渐淡出。侧栏的选中项是浅灰色底，悬停时更浅，不用强调色；颜色只表示状态：录音为红色（闪烁的圆点和录音中的「停止」），需要处理为橙色，完成为绿色；「开始」是深色（深色模式下为浅色）的实心按钮，开关和进度条为石墨色。转写失败的记录在侧栏里整行带浅红底和警告三角，中断的记录带橙色警告三角。

主界面与悬浮字幕的流式原文、译文使用原生 [TextRenderer](https://developer.apple.com/documentation/swiftui/textrenderer)：新增或改写的后半部分在 0.18 秒内淡入并上移 2 pt，已有前文保持稳定。每次收到的完整内容立即显示，不用逐字播放队列增加延迟；保留原生换行和文字选择。悬浮字幕复用主界面的片段进出、状态切换和自动滚动过渡；「减少动态效果」下文字直接更新，滚动不做位移动画。

实时文稿靠滚动视图的底部锚点停在最新一行：新文字、补上的译文、字号和窗口尺寸的变化都在同一次布局里定好位置，最新一行不动，前文上移。窗口在前台、被其他应用挡住、隐藏或最小化时走同一条路径，不暂存内容，返回时没有需要补播或追赶的滚动。用滚轮、触控板、滚动条或辅助功能离开末尾后停止跟随，原位阅读，并出现「跳到最新」；回到末尾即恢复跟随。会话结束后，停在末尾的文稿仍贴住末尾。

录音期间一直在动的指示不经过 SwiftUI 的逐帧更新：控制条和侧栏的脉冲红点是 Core Animation 图层动画，「聆听」图标的逐层点亮由 AppKit 图像视图运行，输入电平条直接跟随模型并自行调整图层，窗口不可见时不更新。SwiftUI 自己驱动的持续动画每一帧都会让整个窗口重新布局，曾在整个录音期间占用约半个处理器核心。

## 本地构建

需要 Xcode 27 或更新版本、CMake（`brew install cmake`）。所有命令在仓库根目录运行：

```sh
bash apple/scripts/bootstrap-whisper.sh
bash apple/scripts/install-app.sh
open /Applications/Altranscribe.app
```

`install-app.sh` 构建正式版，把它放进「应用程序」并替换原有的一份，`build/` 里不再留副本。macOS 把麦克风、系统录音和钥匙串的授权记在代码签名上，又按应用标识符查找应用：ad-hoc 签名每次构建都不同，授权随之失效，而系统设置里的开关仍显示已打开；同一标识符的应用在磁盘上有两份时，系统设置的「退出并重新打开」也可能打开没有授权的那一份。所以安装时会用钥匙串里第一个 Developer ID Application 或 Apple Development 身份签名，使签名在多次构建之间保持不变；没有这类身份时退回 ad-hoc 并给出提示。用 `ALTRANSCRIBE_SIGN_IDENTITY` 指定身份，设为 `-` 则保持 ad-hoc。安装结束时如果发现 macOS 仍会按标识符打开另一份副本，脚本会列出它的位置，请删掉。签名里带有身份的名称，要分享给别人请用下面 `build-app.sh` 的 ad-hoc 构建，不要拷贝安装好的这一份。

只想构建不安装时运行 `bash apple/scripts/build-app.sh`，应用位于 `build/macos/Altranscribe.app`，默认 ad-hoc 签名，没有发布、公证或上传；它适合临时查看，日常使用请安装，避免留下第二份。

首次会从 whisper.cpp 官方仓库下载固定提交的源代码。Swift Package Manager 下载并校验固定的 sherpa-onnx 1.13.8 和 ONNX Runtime 1.28.1 macOS 静态 XCFramework，并解析固定的 FluidAudio 0.17.7、mlx-audio-swift 0.2.2 和 mlx-swift 0.33.1。构建缓存均放在被 Git 忽略的 `.build` 目录中；依赖齐全后可以离线构建。

MLX 的 Metal 着色器随包一起编译，需要 Xcode 的 Metal 工具链。它是单独下载的 Xcode 组件，与 Xcode 27.0 配套的版本下载 839 MB，安装后约 907 MB：

```sh
xcodebuild -downloadComponent MetalToolchain
```

没有安装时，`swift build`、`swift test` 和 Xcode 都会在着色器处失败，`build-app.sh` 与 `install-app.sh` 会在开始前提示这条命令。SwiftPM 编译着色器时固定使用快速数学，没有可以关闭的设置；MLX 官方构建则始终关闭它，否则 Cohere Transcribe 给出的部分词时间会偏移（[实测](VALIDATION.md)最多 0.32 秒，文字不受影响）。因此 `build-app.sh` 会按 MLX 官方的参数把同样的着色器再编译一次放进应用，约需 4 秒。

可以用 Xcode 打开 `apple/Package.swift` 阅读、编辑和调试。测试可通过 Swift Package 运行；麦克风和系统声音的实际使用请启动打包后的 `.app`，保证权限说明和应用身份完整。

分发包只含引擎，不携带任何模型权重；构建时也会清除旧包中残留的 Tiny。所有模型在设置中按需下载或选择已有文件，本机下载目录不受打包影响。

Whisper 提供 Tiny、Base、Small、Medium、Large v3 Turbo 和完整版 Large v3。完整版约 3.10 GB，Turbo 约 1.62 GB；两者是独立选项，下载使用与 Flutter 相同的固定版本和 SHA-256 校验。

## 保留的功能

| 功能 | macOS 实现 |
| --- | --- |
| 本地语音识别 | 默认 Nemotron 英语版；可选 Nemotron 3.5 多语言、Whisper / Metal、FluidAudio Parakeet v2 / v3 / Ultra、Apple SpeechTranscriber；文件转录另可选 Cohere Transcribe 2.0 / MLX |
| 模型管理 | 设置 → 语音按引擎列出各自的模型：下载（显示进度，可停止）、SHA-256 校验、删除；删除正在使用的模型时改用同一引擎已下载的其他模型；Apple 语音的语言资源在「开始」上方的提示处下载；Whisper 可选择已有 GGML 文件 |
| 麦克风 | AVAudioEngine；默认跟随系统输入，录制时可接续新设备。指定麦克风后只用该设备，支持虚拟麦克风；多声道输入的所有声道混合后识别 |
| 系统声音 | Core Audio 进程音频捕获（process tap）；只需要「仅系统录音」权限，不涉及屏幕画面，排除本应用的声音；没有声音播放时也持续计时，输出设备或采样率改变、睡眠唤醒后自动接续 |
| 实时转写 | Nemotron / Apple / 云端保持连续流；Whisper / Parakeet 默认自动按停顿切片（最长 4 秒），可选固定 2 / 4 / 8 秒；暂停、继续、停止并保存、丢弃 |
| 保留录音 | 开始前在控制栏「选项」的「音频」里切换「保存录音」，默认开启；原生 AAC/M4A 持续写盘，保留输入采样率和通道，暂停部分不录入；文稿中可定位录音文件，删除文稿时文稿和录音一起移到废纸篓 |
| 文件队列 | 原生文件选择与拖放，拖入文件夹时加入其中的音频和视频，也可在访达里用「打开方式」或拖到 Dock 图标；依次处理，20 秒分块增量解码，停止时保留部分记录；处理中显示当前文件、进度、阶段和预计剩余时间，以及实时生成的原文与译文 |
| 语音 API | OpenAI / Gemini 文件转录、实时转录、直接语音翻译；OpenAI 文件模型 / 地址 override |
| 翻译和摘要 | Apple Intelligence 本机模型、本机 Ollama 的 OpenAI 兼容接口、在线兼容服务、OpenAI、Gemini、Anthropic |
| 双语悬浮字幕 | 可移动、可调整大小的原生 NSPanel；字号（16–60 pt）、显示句数（1–8）和只显示译文只在面板的「字幕选项」里调整；原译文逐条配对，只跟随进行中的实时会话 |
| 记录 | 侧栏按日期分组，搜索原文/翻译/摘要，打开搜到的文稿时标出匹配的文字并滚动到第一处；复制、导出、原位重命名、删除、在访达中显示源文件；同样的命令也在「文件」菜单里 |
| 导出 | TXT（标题、日期与段数、可选摘要、文稿，译文和续行缩进）、Markdown、独立 HTML、SRT 与 WebVTT 字幕（带时间的原文按行输出，较长的估时片段会拆成多条字幕，译文在原文下一行。WebVTT 转义 `&`、`<`、`>`）；HTML 内容转义，不执行转写文本；「文件」菜单的「批量导出…」（⇧⌘E）或侧栏右键菜单可勾选多份文稿，按同一格式写入所选文件夹，每份一个文件，内容与单条导出相同。重名时自动编号，不覆盖文件夹中已有的文件，个别失败不影响其余。导出时面板显示进度，可以停止；结束后列出导出了几份、哪些没有导出及原因，可在访达中显示写出的文件。只导出文稿，不复制录音音频 |
| 本地持久化 | 定稿、译文和状态立即原子保存，临时文本最多每秒合并写入一次；重启后未完成记录标记为已中断；设置文件保留其他版本写入的未知项，个别无法读取的值或损坏的行不影响其余内容 |
| 外观与语言 | 跟随系统 / 浅色 / 深色；手动切换外观时淡入淡出，尊重系统「减少动态效果」；跟随系统 / 简体中文 / English；持久保存偏好 |
| 设置与选项 | 只需设置一次的内容在独立的设置窗口（⌘,），分「通用、语音、文本」三个系统标签页：通用是界面语言、外观和文件夹；语音按「本机 / 在线」列出各引擎，展开后下载或删除模型、保存 API 密钥，OpenAI 的服务器地址和自定义模型在「高级」里；文本选择翻译与摘要的服务、模型和密钥。每次转写的选择在页面底部的控制栏里，一行弹出菜单分三组：音源（文件页为「添加文件」）、语音模型和语言、翻译和摘要，最后是「开始」；文本模型、词汇表和音频选项在控制栏的「选项」浮窗里（⇧⌘O）。语音模型菜单按引擎列出已安装或在线可用的模型，一次选择同时确定引擎和模型，最后一项「模型…」打开设置并定位到当前引擎。控制栏始终在页面底部，转写进行时换成同一位置的录音或文件进度控制条；没有转写进行时，实时页和文件页是起始页：大标题下以卡片列出最近的实时记录或文件记录（标题、开头几行或摘要、来源、日期和时长，点开即进入记录），文件页另有可点击的拖放区，还没有记录时实时页列出开始、字幕、选项的快捷键；记录的简介在工具栏的「简介」浮窗里（⌘I）。阻止开始的原因在「开始」上方的小浮层里用一句话说明，附带处理它的那一个操作；界面不再有解释性的说明文字 |

## 使用

1. 新安装默认采用 **Nemotron 英语版**：⌘, 打开设置 → 语音，下载约 662 MB 的英语模型后可离线使用；中文等语言可下载约 682 MB 的多语言版。也可在控制栏的语音模型菜单里改用 Parakeet、Whisper、Cohere Transcribe、Apple 语音或在线服务，升级保留原有引擎选择。缺少模型、文本模型或 API 密钥时，「开始」上方用一句话说明，并给出打开对应设置的操作，开始按钮同时禁用。
2. 实时转写会记住上次选择的麦克风或系统声音。首次开始时由 macOS 弹出授权提示，点「允许」后直接开始，不需要重新打开应用。系统声音使用「隐私与安全 → 录屏与系统录音」里的「仅系统录音」权限，不需要录屏权限；旧版本留在上方「录屏与系统录音」列表里的 Altranscribe 条目已不再使用，可以移除。
   如果曾经点过「不允许」，macOS 不会再次询问：应用会提示缺少的权限，提示里的「打开系统设置」直接进入对应页面，打开开关后回到应用重新开始即可。因权限、网络或取消而没有开始的会话不会在记录里留下空的「处理失败」条目。
   用 ad-hoc 签名的构建每次更新后 macOS 都会重新询问麦克风、系统录音和钥匙串；按上面「本地构建」用 `install-app.sh` 安装则只需授权一次。
3. 文件转写使用 ⌘O 或拖入媒体文件。支持 macOS 可解码的 WAV、M4A、MP3、AAC、AIFF、MP4、MOV 等；实际支持取决于文件编码。MKV、WebM、OGG、WMA 等可能需要先转换。也可从访达一次打开多份文件。同一路径及其符号链接同时只排一个待处理任务，已完成的文件仍可再次加入。多音轨文件优先采用唯一已启用且可解码的音轨。没有启用的可解码音轨时，仍可使用唯一能解码的一轨。若有多种选择，请先单独导出需要的音轨。
   分块识别失败或停止后，可在同一队列项点「重试」。设置不变时，应用在本机核对已完成的音频，从未完成的位置继续写入原记录。换用识别引擎、模型或翻译目标，或删除原记录后，队列会提示「将从头处理」。点「开始」会另建记录，从头发送给所选引擎，云端处理可能再次计费。源文件已变更时请重新导入。移除队列项、退出应用或重新导入会失去续传进度。Nemotron 和 Cohere 依赖连续的识别状态，仍需从头处理。
4. 翻译/摘要默认关闭，在控制栏的「翻译」和「摘要」里开启。OpenAI / Gemini 实时转写时，翻译菜单里的「翻译方式」可选由语音服务直接翻译（只需语音服务密钥）或交给文本模型。文件翻译、交给文本模型的实时翻译及摘要需要文本模型：在设置 → 文本选择 Ollama（默认 `http://127.0.0.1:11434/v1`）、OpenAI、Gemini、Anthropic、Apple 智能或自定义服务器；模型列表在打开页面、切换服务或保存密钥后自动获取，也可点刷新；自定义模型名称在「高级」里。各服务记住上次选择的模型。更改自定义服务器地址会切换到该地址的模型选择，首次使用请先选定模型。
5. 「停止并保存」会等待最后一段语音与文本处理完成。录制时选择「停止并退出」会先处理最后一段语音，把未完成的翻译和摘要留待重试。语音处理完毕后取消翻译或摘要，文稿仍为已完成。在侧栏选择记录后，可在工具栏或「文件」菜单复制、导出，或在「更多」菜单和右侧「简介」中重新翻译、生成摘要；双击标题可直接重命名，并同步修改本应用保存的录音文件名；导入的原始音频或视频文件不改名。
6. 转写完成后若翻译或摘要缺失，文件队列会标记未完成的文本任务。「清除已完成」保留这些行。可在队列或文稿中点「重试翻译或摘要」，使用当前文本服务补齐原目标语言的缺句和所需摘要，保留已完成的译文，无需重新提交音频。第一次给文稿添加译文时逐句保存。已有译文需要重译时，原译文仍可查看和导出，新结果逐句保存到记录中，全部就绪后一起替换。重开文稿也能继续同一目标语言的未完成任务。进度与取消按钮位于正文上方，切换页面后也可以取消。
7. 下载模型时，在「设置 → 语音」底部可单独「停止下载」。同一时间运行的转写会继续。转写时完成的下载不会改变本次模型选择。

Nemotron 英语版固定识别英语；多语言版使用右侧的语言选择。模型使用 dev 分支相同的固定 ONNX 导出和 SHA-256 值，四个文件全部校验后才安装，取消或失败不激活不完整模型。实时采集每 320 ms 送入一次音频，模型采用 560 ms 分块；这两个数字均不是最终字幕延迟。临时文本原位更新，最多每秒写盘一次；实时定稿依据句末标点、系统句子分词与真实音频停顿，短片段和悬空词尾等待更久，无标点连续发言约 18 秒保留一次词边界。已出现的短句和译文可以继续修订，迟到子词不再被拆成新行。停止和文件结尾排空模型尾段；超过一分钟后的自然静音处释放旧识别流。Nemotron 暂不提供词汇提示或 GPU 加速。

FluidAudio 默认提供 Parakeet v2 英语版，使用 Core ML 的 CPU / Neural Engine；可选 v3 和 Ultra 自动识别 25 种欧洲语言，不支持中文。Ultra 是在 v3 基础上继续训练的版本，沿用同一套本地模型管理与转写流程。本应用不启用 FluidAudio 的额外词汇模型，首次请在语音设置里显式下载模型，之后识别只从本地加载。

Cohere Transcribe 2.0 是 2026 年 12 月发布的 20 亿参数开源模型（Apache 2.0），在本机 GPU 上通过 MLX 运行，不调用 Cohere 的云端 API。应用使用 mlx-community 的 8-bit 转换版，固定版本并逐个文件校验 SHA-256，下载约 2.57 GB（设置中显示大小和进度，可随时取消；开始前检查剩余空间，断网、空间不足和服务器错误各有说明），运行时约占 3 GB 内存，需要 Apple 芯片。它只接受完整片段，因此只用于文件转录：实时页不列出它；已选中它时，实时页会提示换用其他引擎。支持阿拉伯语、德语、希腊语、英语、西班牙语、法语、意大利语、日语、韩语、荷兰语、波兰语、葡萄牙语、越南语和中文，可指定或自动检测；不支持词汇提示。文件按最长 35 秒切段，切点取最后 5 秒里最安静的位置。切点仍可能落在一句话中间，所以每段的最后一句先不输出，从句首起与下一段一起重新识别，句子不会在切点处断成两行；文件末尾、媒体有跳变处、这一段只有一句或末句超过 20 秒时不这样做。文稿按句分行，时间来自模型的逐词对齐；对齐器偶尔会把句末的字拉长、盖住后面的静音，所以一行结尾之后若有 0.6 秒以上的明显静音，结尾收回到最后的声音处。个别片段无法对齐时保留文字并标为约值。

Apple 语音（SpeechTranscriber）默认英语（美国），在控制栏的「语言」里从系统实际支持的语言中选择；这种语言需要下载时，「开始」上方提示并可直接下载或取消。模型由 macOS 管理，不放在应用的 `Models/` 目录中；可用性与资产下载取决于设备及系统。没有使用旧的 SFSpeechRecognizer，也不需要语音 API 密钥。Apple 实时使用持续运行的 SpeechAnalyzer 和快速临时结果，停止时排空尾句。Apple、Nemotron 和云端转录的临时文本可以先翻译当前草稿，最多每 4 秒一次；非 Gemini 文本服务才启用此额外请求。暂定译文以更浅的颜色显示，后续原文会触发修订，复制、保存和导出时只将定稿作为译文。Gemini 直译正常停录时，即使没有最终回执，已收到的译文也会随文稿保存、复制和导出。若连接意外中断，文稿仍会保存当前原文对应的已收译文。请检查末段，服务可能只返回了一部分。只显示译文时，下一句尚未译出会继续显示最近的译文。

FluidAudio 的 Parakeet v2 / v3 / Ultra 与 Whisper 使用切片。自动模式在至少 3 秒后寻找短停顿，最长等 4 秒；可选固定 2 / 4 / 8 秒。连续切片在最多 12 秒的音频窗口内重识别，原位修订已有行；明显停顿开始新窗口，短停止尾段带上前文重识别。各引擎的相邻未完成句子会按停顿、标点和时间范围合并，不再仅因超过七个词而强行分行；文字仍即时显示，保留原始片段编号以接收迟到修订。在线直接翻译同时维护原文和译文的对应关系。

语言在控制栏里、词汇表在「选项」浮窗里，按当前任务显示。Nemotron、Parakeet、Cohere Transcribe 不显示词汇表；Whisper 和 Apple 保留已接入的提示接口。OpenAI / Gemini 的实时直接翻译不显示未使用的词汇表和语言；文件页按文件模型的实际能力显示。切换引擎或页面不会删除已填写的词汇。在能使用词汇表的任务中，如需让文本模型也收到词汇，请在「选项」里勾选「本次翻译使用以上词汇」。这项选择仅用于当前配置下的下一次任务。历史重译、重试和摘要均不会附带词汇表。

文件转写的「选项」浮窗「音频」里提供「增强小音量」，仅用于本机引擎，默认关闭。开启后先读完整份文件，取 99.9% 的采样都不超过的电平作为这份录音的语音电平，整份文件用同一个增益把它提到约 −6 dBFS，最多增加 25 dB；本来就在这个电平以上的录音不变。不按单个峰值判断：课堂录音里一次碰桌子或咳嗽就能达到满幅，而语音仍低 40 dB。少数超出的采样平滑收在满幅以内，不削波。分块和时间戳保持不变，原文件不修改。它与实时采集的自适应增益独立，底噪也会一起放大，不能替代降噪；正常音量录音建议关闭。

「设置 → 文本 → 服务 → Apple 智能」使用 Apple 官方 Foundation Models 的设备端文本模型，支持转录后的翻译和摘要，无需密钥、额外服务器或打包模型权重。需要兼容 Apple Intelligence 的 Mac，系统模型已启用并完成准备；Mac 与 Siri 语言须一致。应用读取实际可用状态和语言支持，未就绪时在设置里和「开始」上方说明。它独立于 Apple SpeechTranscriber，不替代语音识别引擎；不会回退到云端。切换前的文本服务和模型会保留。

Apple 本地模型的上下文和能力随系统模型版本变化。请求按系统报告的容量预检，长文分段翻译或逐层汇总，保留末段；旧系统使用保守预算。翻译采用 Apple 官方文本转换模式，结构化摘要保留默认内容检查。模型仍可能拒绝部分内容，或遗漏摘要细节，需要核对重要结果。接口依据 [Foundation Models](https://developer.apple.com/documentation/foundationmodels)、[多语言指南](https://developer.apple.com/documentation/foundationmodels/supporting-languages-and-locales-with-foundation-models)及[文本转换模式](https://developer.apple.com/documentation/foundationmodels/systemlanguagemodel/guardrails/permissivecontenttransformations)。

实时翻译单独排队，不阻塞语音识别；OpenAI / 兼容服务与 Anthropic 最多同时处理两条，Apple 本机和 Gemini 保持单条处理。积压超过 8 个待处理片段时，保留原文并标明可稍后补译。「停止并保存」会等待已排队翻译，取消处理则保留已保存结果。悬浮字幕默认保留最近三个片段，每条原文显示自己的译文与等待状态；旧请求不会覆盖修订后的原文。重新翻译记录时按记录的源语言处理。

在线文本服务逐句翻译时，待译的一句放在 `<source>` 标签里，此前三句原文放在 `<previous>` 标签里仅供理解人名、术语和指代，并要求译文写在 `<translation>` 标签内；应用只取标签内的文字，模型在标签外写的开场白或说明不会进入文稿。回复若包含多段译文、带回请求的标签、长度与原句明显不符或不是目标语言，就不当作译文：先不带前文再请求一次，仍不合格则在该句下标明没有取得译文，原文保留，可从文稿菜单重新翻译。请求失败后不自动重发。文件翻译、整篇重译和补译遇到一次 HTTP 5xx 会保留该句的错误，继续处理后面的句子。连续两次 5xx、限流、鉴权或连接失败会暂停派发剩余的翻译请求。Apple 本机模型沿用自己的提示词。

文件转写中的翻译和历史文稿的重新翻译共用有界并发：OpenAI、Anthropic 和远程兼容服务最多同时处理 4 句；Apple 本机、回环地址的本机服务以及 Gemini 保持单条处理，降低本机推理争用和当前 Gemini 免费层级的限流风险。每句仍携带前面的原文上下文，按原句编号写回，完成顺序不会改变文稿顺序。某句翻译失败时保留其他句子的结果。遇到服务限流、鉴权或服务故障，暂停本批后续请求。

实时转写的「选项」浮窗「音频」里，「增强小音量」是自适应增益（默认开启），提升较轻或较远的声音，同时限制峰值并避免持续放大静音；「降低背景噪音」是 Apple 麦克风语音处理（默认关闭，只在选择麦克风时出现），使用系统噪声抑制与自动增益；不重复叠加软件增益，不应用于系统音频。它可能过滤非人声或影响其他音频的音量，远距离混响和噪声仍可能影响识别。实时任务持有防止 App Nap / 空闲睡眠的活动，并使用明确的实时优先级；停止后释放。

界面支持与原项目一致的简体中文和英语，在设置 → 通用 → 语言切换；另保留 macOS 版的「跟随系统」，系统偏好中没有支持的语言时使用英语。主窗口、设置、悬浮字幕、自定义菜单、状态和应用错误立即切换；macOS 标准菜单与系统对话框在重新打开应用后更新。语言偏好保存在应用自己的 UserDefaults 中。

新的实时记录以音源和开始时间命名（如「系统声音 21:38」），日期见侧栏分组和记录页。标题和摘要使用任务开始时的界面语言，与语音识别和翻译目标语言独立，和原项目行为一致。导出中的说明文字，以及界面日期和文件大小按界面语言显示；已有原文、译文、摘要和用户命名保持原样。应用文案集中在 `Sources/AltranscribeCore/Resources/{en,zh-Hans}.lproj/Localizable.strings`，权限说明位于 `Resources/{en,zh-Hans}.lproj/InfoPlist.strings`，构建脚本会将资源一起打包。

其他可适配 macOS 的转写模型及接入取舍见 [模型备选调研](MODEL_OPTIONS.md)。

语音引擎「OpenAI」的服务器地址在设置 → 语音 → OpenAI → 高级里修改，改为其他地址后在提示中称为「自定义服务器 · 主机名」；文本服务按地址分为 Ollama、OpenAI 和自定义服务器；记录的「简介」浮窗显示该条记录自身的来源、语言、模型与状态，而不是当前设置。语音 API 沿用 Flutter 的协议区分：导入文件使用专用转录接口，最多十分钟一段（16 kHz PCM16 WAV 约 19.2 MB）；云端只返回整段纯文本时，应用按句分行并标明估计时间。服务提供的完整分段时间保持不变。实时采集以 100 ms 音频帧发送 WebSocket。翻译菜单里的「翻译方式」可选由语音服务直接翻译，开启翻译时同时返回原文与译文，不要求文本模型密钥；文件翻译与摘要仍使用文本服务。生成的语音始终丢弃，不播放声音，但服务仍按音频输出计费。直接翻译不保证逐句回执。OpenAI 有 `elapsed_ms` 时按 5 秒窗口归并。原文与译文可以分开到达，Gemini 的结束信号只标记输出轮次。应用结合两边的句末、到达顺序、连续几次回复的节奏和问答变化来判断对应范围。若译文始终慢几句，一时无法区分延迟和合译，文稿会先保留两边的内容。后续回复能区分两种情况时，应用再修订对应段落。确实合译的句子可以共用一条字幕，后面的句子仍能分别显示。

说的话本来就是目标语言时，译文只是重复原文，这一句只显示和导出一份。若同一段话有几种合理的对应方式，短段保留整段原文和译文。较长的段落分别显示原文和译文，避免将无关的两句排在一起。独立译文按接收时间显示。若后文已重新对齐，迟到的独立译文会一起保留在前一个待核对区间的末尾。导出时会加上「未配对译文」标记，即使播放器同时显示了另一句原文，也能看出两者未配对。Gemini 直译的 SRT 和 WebVTT 沿用文稿的分段。录制中的长句会在界面换行，不会因字数被切成多条字幕。付费推理失败不自动重试或重放音频。出错时尽量说清原因：使用中的服务没有保存密钥时，「开始」上方在开始前就提示并停用开始按钮；服务不接受密钥、不向这个密钥开放所选模型（指出是哪个模型）、这台 Mac 没有联网、会话开始前连不上和会话中断网，各有对应的提示。服务关闭实时连接时给出的原因会照录在提示里。

实时默认模型为 OpenAI `gpt-live-transcribe` / `gpt-realtime-translate`，Gemini `gemini-transcribe-live-1` / `gemini-4-live-translate`；Gemini 文件转录默认 `gemini-transcribe-1`，使用 Files + Interactions，上传结束后删除临时文件，取消或失败也执行清理。

Gemini 的文件转录、实时转录和实时翻译各有自己的模型选择，在控制栏的语音模型菜单里切换（实时转写时按「翻译方式」显示转录或翻译模型）；3.5 型号（`gemini-3.5-transcribe`、`gemini-3.5-transcribe-live`、`gemini-3.5-live-translate-preview`）仍可按原名选择。没有选过模型时跟随应用的默认值：1.0.1 及更早版本会把当时的默认型号写进设置文件，这不算用户的选择，升级后改用新默认；选过的型号、以及最早版本里手动填写的其他名称都保留。新型号于 2026-12-11 按官方文档接入。

Gemini Live 或 OpenAI Realtime 录音开始后，断网不会让录音自动结束。应用会在继续采集时尝试重连，重试间隔逐步增加，最长 6 秒。内存最多保留最近 64 秒尚未发送的音频，恢复连接后继续发送。已交给连接或发送结果不明的音频不会重发。超出缓存的声音和可能漏识别的部分会在文稿中标明核对时间。本地录音仍按原来的保存设置处理，应用不会自动上传历史录音。服务明确拒绝密钥、配额或模型时会停止并保留已收到的内容。

Gemini 录音暂停满 90 秒时，应用先排空尾句，主动关闭连接。Mac 进入睡眠也会交还原连接，采集恢复时尝试新建连接。睡眠中没有采集的音频无法补录。仍在采集的安静录音会持续发送静音帧。

`gemini-4-live-translate` 单次会话最长六十分钟，应用在五十五分钟准备下一连接；其余 Gemini 实时型号的连接约十分钟到期：九分钟准备下一连接，在静音处切换，最迟九分三十秒切换；旧连接只接收尾句，每个采集帧只发送到一条连接。服务端 `goAway` 只会收紧切换截止时间：替换连接就绪即切换，不因剩余时间短而直接结束录音。建立替换连接失败时，应用会在旧连接到期前重试。旧连接在排空尾句前被服务端关闭时，录音在新连接上继续。若有声音可能未被识别，文稿会标出对应位置。OpenAI Realtime 的官方时限为六十分钟，本应用在五十五分钟准备续接。暂停时间计入连接寿命。停止时 OpenAI ASR 等待所有提交完成，直接翻译发送 `session.close` 并等到 `session.closed`；Gemini 转录使用手动 `activityStart/activityEnd` 分段：本地静音 0.6 秒结束一段，持续有声最长 30 秒也会结束一段，让定稿文本持续到达；Gemini 只回应听到语音的活动，咳嗽、键盘声等纯噪声活动不会收到任何事件，因此停止与续接不按活动计数等待：最后一段若只有噪声，服务端静默约 5 秒即视为完成；已开始返回文本的活动仍等待其完成信号。独立客户端对照实测发现 Gemini 自动 VAD 在句中结束后会漏掉后半段，手动活动边界保留了完整原文。

连接正常时，停止 Gemini 转录后，应用会立即告诉服务这一段说完了，最后的文字通常半秒内到齐；没有答复时最多等约 3 秒，已显示的文字照常保留。录音中也按同样的规则分段：上一段得到答复后才开始下一段，这期间的声音先留着，随下一段一起发出，不会丢；超过约 5 秒仍没有答复，就按断线处理，换一条连接继续。停止 Gemini 直译后，应用会继续发送静音，直到服务在原文和译文两边都报告没有更多内容，通常约 2 秒；译文始终没有到时最多等约 8 秒，保留原文并提示核对。只有底噪不会触发警告。可在文稿中重试缺失的翻译。

断网重连时点「停止」或确认「停止并退出」，应用会结束重连，按完成保存已识别的内容。收尾时 Mac 进入睡眠或录音中指定的麦克风断开，也会保留已收到的内容。设备断开的位置会标在文稿里，不会擅自换用其他麦克风。保存的译文可以复制和导出。需要补译或生成摘要时，可在文稿中点「重试翻译或摘要」。补译只向文本服务发送待译原文和最多三段上文，不会重传音频。旧记录里的「未确认的译文」仍只供核对，既有段落不会自动重排。

Gemini 的原文和译文可以分别到达。程序会保留两边的顺序和原文时间。译文慢了一句、收到结束回执或两边句数相同，都不足以单独决定配对。讲话停下、最后几句译文到齐后，若每句译文在时间上都离自己的原文最近，就按顺序配对。若后续独立的原译文交换、问答变化、不同的共同数字或代码、分开到达的末尾译句能排除错位，应用会更新对应部分。无法判断的插话、合译或拆译会留在需要核对的段落内，较长的未对齐部分分别保留两侧文字。

译句少于原句时，服务可能已经合译。标有「请核对译文对应关系」的段落不参加自动补译。核对后，在行旁点「标为已核对」或在文稿顶部点「全部标为已核对」，只会更改本地标记。需要翻译独立原文时，可将指针移到该行选择「补译此句」。有多行时也可在「更多」菜单选择「补译所有未配对原文」。补译结果与同一未对齐区间内唯一一条独立译文匹配时，会合并显示。

应用会区分本地保存与服务端确认。此前实测 3.5 预览版和两次使用合成语音的 4 Live Translate 会话都返回了双语文字，未发送最终确认。其他会话的回执行为可能不同。

OpenAI 文件转录提供原生模型预选，默认 `gpt-transcribe`，并保留模型名称与服务地址 override。预选仅包含 `/audio/transcriptions` 支持的文件模型；实时模型由独立的 WebSocket 路径处理。自定义地址必须实现音频转录接口，只有聊天兼容接口的服务不适用；自定义转录地址继续使用分段请求。

按 [2026-10-25 核对的官方文档](https://developers.openai.com/api/docs/guides/speech-to-text)，`gpt-transcribe` 使用 `languages[]` 和逐条 `keywords[]`；旧模型使用 `language`，支持词汇提示时才发送 `prompt`。`gpt-4o-transcribe-diarize` 不发送提示词，使用 `chunking_strategy=auto` 和 JSON 文本结果，本应用不展示其说话人标记。旧模型 `whisper-1`、GPT-4o Transcribe / Mini / Diarize 仍列为兼容选项，界面注明官方计划于 **2027-02-26** 停用。Override 若匹配已知模型，也会采用对应参数；未知名称不发送词汇提示。

翻译与摘要共用一个文本模型选择器，包含按服务划分的预选及独立名称 override。2026-10-25 核对的预选为 [OpenAI](https://developers.openai.com/api/docs/models) 的 GPT-6 Luna / GPT-6.1 Sol / GPT-6 Astra、[Gemini](https://ai.google.dev/gemini-api/docs/models) 的 3.5 Flash-Lite / 3.8 Flash / 4 Argon，以及 [Anthropic](https://platform.claude.com/docs/en/models/overview) 的 Haiku / Sonnet / Opus 5.5。Ollama 和其他自定义端点从「获取模型」列出该服务提供的名称，也可直接 override；不会把 OpenAI 预选套到本机服务。可用性仍取决于服务和账户权限。

新选择在线服务时分别默认 GPT-6.1 Sol、Gemini 3.5 Flash-Lite、Claude Sonnet 5.5。Gemini 默认取当天实际完成请求的型号；官方推荐的 3.8 Flash 当天返回 503 或超时，仍可在列表中选择。官方 OpenAI 使用 Responses，Gemini 使用 Interactions，Anthropic 使用 Messages；本机及其他兼容服务保留 Chat Completions。推理参数按模型能力设置：例如 Sonnet 5.5 使用 `between_tools`，不能用 `disabled`；Gemini 3.8 Flash 使用 `low`，不发送不支持的 `minimal`。Anthropic 使用 Bearer、`anthropic-version: 2026-10-21`，并支持未绑定工作区的个人密钥填写 workspace ID。Responses / Interactions 设置 `store: false`，只解析最终文本，不把推理或截断输出当成完整结果。

协议依据：[OpenAI 实时转录](https://developers.openai.com/api/docs/guides/realtime-transcription)、[实时翻译及收尾](https://developers.openai.com/api/docs/guides/realtime-translation)、[Realtime 时限](https://developers.openai.com/api/docs/guides/realtime-conversations)、[Gemini 专用转录](https://ai.google.dev/gemini-api/docs/transcribe)、[实时转录](https://ai.google.dev/gemini-api/docs/live-api/live-transcribe)、[实时翻译](https://ai.google.dev/gemini-api/docs/live-api/live-translate)、[会话管理](https://ai.google.dev/gemini-api/docs/live-api/session-management)、[Interactions](https://ai.google.dev/gemini-api/docs/interactions-overview)、[Anthropic 认证](https://platform.claude.com/docs/en/manage-claude/authentication)、[按模型配置 thinking](https://platform.claude.com/docs/en/build-with-claude/thinking)。

快捷键：导入 ⌘O；开始 ⇧⌘R（实时页开始采集，文件页处理等待中的文件，查看历史文稿时禁用）；暂停/继续 ⇧⌘P；停止保存 ⇧⌘S；悬浮字幕 ⇧⌘C；实时 / 文件转写 ⌘1 / ⌘2；文字放大 / 缩小 / 默认大小 ⌘+ / ⌘− / ⌘0；会话选项 ⇧⌘O；记录简介 ⌘I；复制文稿 ⌥⌘C；删除所选记录 ⌫。

## 舍弃的范围与限制

- 不迁移远程主机、共享、配对、二维码、局域网发现及 Windows / Android 平台代码。
- 本版不引入 RNNoise、FFmpeg。
- 一次选择一个实时音源，不同时混合麦克风和系统声音。控制栏的音源菜单里可选择具体麦克风、跟随系统默认或系统声音；选择会保存，只影响本应用。设备列表随连接变化和回到应用时刷新，录音中默认输入发生变化时会尝试接续。明确选择的设备断开后，应用会短暂等待原设备返回，无法恢复时提示并保留已收到的内容。
- 不迁移自动术语纠错、整份文稿修订对照和 HTML 媒体播放器；保留词汇提示和双语文本导出。
- 不承诺原 Flutter 记录目录格式兼容；原项目文件不修改，macOS 使用独立数据目录。
- 长时间采集如果推理速度落后超过有界队列容量，会明确报错并保留已完成文本，避免无限占用内存。
- 未做说话人分离。模型结果应人工校对；短分段边界可能切开语句。

## 数据与安全

文稿、模型和设置位于 `~/Library/Application Support/Altranscribe/`：`Records/` 保存 JSON 文稿，`Models/` 保存下载模型，`settings.json` 保存不含密钥的设置。API 密钥只保存在 macOS Keychain，并按完整 API 基地址隔离。删除文稿时，文稿文件、恢复副本和可访问的自有录音一同移到废纸篓。导入的原文件和来源无法确认的音频留在原处。磁盘没有废纸篓或移动失败时会停止删除并尝试还原已移动的项目。若出现恢复提示，请将列出的项目从废纸篓放回原处后再重新打开应用。

录音默认位于 `~/Documents/Altranscribe/Recordings/`，可在「设置 → 通用 → 录音」菜单里选择其他文件夹、在访达中显示或恢复默认文件夹。更改只影响新录音，每份文稿保留自己的录音位置。文件名采用「名称 · 日期 时间 短标识.m4a」；开始时使用音源名称，摘要可更新应用自动生成的标题。手动改名会与录音联动。已有的手动标题和无法判断标题来源的旧稿在重新生成摘要时保持原名。文件名中的不合法字符会清理，超长名称会截短；同名文件不会被覆盖。旧版录音迁移失败时仍可从原位置找到音频。悬浮字幕的新默认字号为 20 pt，已有字号设置不变。

应用、评测与验证共用这一个 `Models/` 目录，不再保留独立的下载权重副本。验证文稿仍保存在各自目录，其 `Models` 仅建立指向标准目录的符号链接；旧评测路径也通过链接兼容。Apple 系统模型继续由 macOS 管理。

macOS 记录格式版本 2 保存可随界面语言切换的应用错误及摘要语言；仍可读取版本 1 记录和旧字符串错误。启动时补齐时长或迁移录音名只填写缺少的字段。对能逐字节重建的正常版本 2 记录，补齐后再次编辑不会额外产生恢复副本。已有的恢复副本会保留。用户后续编辑保存时，若原文件为旧版本、含未知字段、存在损坏行或无法原样编码，应用先将完整原件保存到 `Records/Originals/<文稿 UUID>/<SHA-256>.json`。无法保存原件时会中止覆盖。可通过文稿中的恢复提示在访达查看，建议先将原件复制到资料库外进行比对，避免在 `Records/` 下产生同一标识的两份文稿。

「保存录音」默认开启，用户可在开始前关闭；已有明确关闭的偏好保持不变。开启时录制过程中持续写盘，停止时封装完成，关闭后音频仅在内存中处理。没有音频播放路径，不启动监听端口。使用本地语音引擎和本机文本服务时，不向在线推理服务发送内容。下载模型与显式选择在线 API 需要网络。在线 API 只允许 HTTPS；明文 HTTP 限定本机、局域网地址、只在局域网内有效的主机名（不带点，或以 `.local`、`.home.arpa`、`.internal`、`.lan` 结尾）和 Tailscale 的 ts.net 名字，Tailscale 的数字地址须先在「设置 → 文本 → 高级」中允许。携带密钥的请求不跟随重定向；错误中不显示服务响应正文。

## 验证

OpenAI、Gemini、Anthropic 的真实云端验证、协议依据、十分钟边界及服务可用性限制见 [云服务验证记录](CLOUD_VALIDATION.md)。真实云端测试默认跳过，必须显式提供本地凭据与公开音频才运行。云端会话的无文本活动、活动上限、长静音后的首句、`goAway`、替换连接重试、退役连接失败、密钥被拒绝和连接无应答等路径另有离线回归，使用脚本化的假连接，不访问网络。

```sh
swift test --package-path apple --filter CloudSessionTests
```

系统声音的采集测试需要运行测试的进程本身拥有（或确定没有）「仅系统录音」权限，默认跳过。`allowed` 会以约 −66 dBFS 播放一段听不到的测试音并检查它被采到；`refused` 用于没有该权限、也无法被询问的终端，检查开始时给出权限提示而不是录下静音：

```sh
ALTRANSCRIBE_TEST_SYSTEM_AUDIO=allowed swift test --package-path apple --filter SystemAudioTests
ALTRANSCRIBE_TEST_SYSTEM_AUDIO=refused swift test --package-path apple --filter SystemAudioTests
```

早期 FluidAudio / Apple 组合测试覆盖文件与旧版 8 秒采集分块、停止尾段、取消、文件队列和持久保存；旧设置兼容与 i18n 复用已有测试。只读取公开英语文件，不播放到扬声器，也不采集麦克风：

```sh
mkdir -p "$HOME/Library/Application Support/Altranscribe/Models" .build/additional-speech-validation
[ -e .build/additional-speech-validation/Models ] || ln -s "$HOME/Library/Application Support/Altranscribe/Models" .build/additional-speech-validation/Models
ALTRANSCRIBE_TEST_ADDITIONAL_ROOT="$PWD/.build/additional-speech-validation" \
ALTRANSCRIBE_TEST_AUDIO="$PWD/.build/whisper-src/samples/jfk.wav" \
swift test --package-path apple --filter 'AdditionalSpeechTests|testEnglishDefaultAndExistingSettings|LocalizationTests'
```

该可选测试会复用标准目录中的 FluidAudio v2、v3、Ultra，缺失时下载到同一目录，并为测试进程安装 Apple 英语语言资产。可额外设置 `ALTRANSCRIBE_TEST_QUIET_AUDIO` 指向同一语音的低音量版本，验证开启增强后的文件转写与持久保存。实际执行结果见 [验证记录](VALIDATION.md)。

本轮实时验证使用已安装模型，不下载、不播放声音；组合检查按真实时间输入低音量语音，另检查长静音后的 48 kHz 双声道采集与 Nemotron 首句：

```sh
ALTRANSCRIBE_REALTIME_MODELS="$HOME/Library/Application Support/Altranscribe/Models" \
ALTRANSCRIBE_TEST_AUDIO="$PWD/.build/whisper-src/bindings/go/samples/jfk.wav" \
swift test --package-path apple --filter RealtimeSpeechTests
```

采集与流式实现依据：[SpeechAnalyzer 连续识别](https://developer.apple.com/videos/play/wwdc2025/277/)、[快速临时结果](https://developer.apple.com/documentation/speech/speechtranscriber/reportingoption/fastresults)、[AVAudioEngine 原生语音处理](https://developer.apple.com/documentation/avfaudio/avaudioionode/setvoiceprocessingenabled(_:))。实际虚拟麦克风、暂定翻译及后台检查结果另见 [验证记录](VALIDATION.md)。

i18n 仅新增 2 项测试：双语资源完整性、格式占位符、旧记录兼容和导出；摘要语言不受翻译目标语言影响。复用 3 项工作流回归，共 5 项：

```sh
swift test --package-path apple --filter 'LocalizationTests|testSummaryUsesCapturedInterfaceLanguageInsteadOfTranslationTarget|WorkflowTests'
```

细节修复仅新增 3 项回归测试，覆盖慢翻译与有界队列、补标点保留译文、源语言、重新翻译失败/取消及设置损坏时的记录恢复：

```sh
swift test --package-path apple --filter WorkflowTests
```

Nemotron 接入仅新增两项测试：英语默认值与旧设置兼容；真实模型的流式结果、尾句、文件队列和保存。使用公开 JFK 样本，模型不存在时通过链接下载到标准模型目录：

```sh
mkdir -p "$HOME/Library/Application Support/Altranscribe/Models" .build/nemotron-validation
[ -e .build/nemotron-validation/Models ] || ln -s "$HOME/Library/Application Support/Altranscribe/Models" .build/nemotron-validation/Models
ALTRANSCRIBE_TEST_NEMOTRON_ROOT="$PWD/.build/nemotron-validation" \
ALTRANSCRIBE_TEST_AUDIO="$PWD/.build/whisper-src/samples/jfk.wav" \
ALTRANSCRIBE_TEST_MULTILINGUAL=1 \
swift test --package-path apple --filter NemotronTests
```

以下为原有迁移测试，按需运行；本次 Nemotron 接入不重复运行整套测试：

```sh
swift test --package-path apple

# 包含真实 Metal 推理的集成验证，使用 whisper.cpp 随附的 JFK 测试音频：
ALTRANSCRIBE_TEST_MODEL="$HOME/Library/Application Support/Altranscribe/Models/ggml-tiny.bin" \
ALTRANSCRIBE_TEST_AUDIO="$PWD/.build/whisper-src/samples/jfk.wav" \
swift test --package-path apple
```

测试覆盖端点边界、认证请求、API 结果和错误处理、实时音频重采样、暂停/停止尾段保留、采集队列过载、存储恢复、搜索、HTML 转义、增量媒体解码、延迟音轨对齐与真实 Whisper 推理。没有 API 凭证时使用协议替身验证接口，不进行付费调用。本机已完成静音条件下的实际系统音频转写、暂停/恢复和保存，以及真实麦克风的启动、暂停和停止；麦克风真人语音识别按用户要求留待稍后。此次本地结果见 [验证记录](VALIDATION.md)。

Cohere Transcribe 的真实模型测试需要手动开启。指定一个数据目录（缺少模型时会下载到其中）和用冒号分隔的音频文件：

```sh
ALTRANSCRIBE_TEST_COHERE_ROOT=/path/to/data ALTRANSCRIBE_TEST_COHERE_AUDIO=/path/a.wav:/path/b.m4a \
  swift test --package-path apple --filter CohereQueueTests
```

设计与接口依据：[Apple SwiftUI 新设计](https://developer.apple.com/videos/play/wwdc2025/323/)、[Core Audio 进程音频捕获](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps)、[whisper.cpp](https://github.com/ggml-org/whisper.cpp)、[Cohere Transcribe 2.0](https://huggingface.co/CohereLabs/cohere-transcribe-2.0)、[mlx-audio-swift](https://github.com/Blaizzy/mlx-audio-swift)、[Nemotron / sherpa-onnx](https://k2-fsa.github.io/sherpa/onnx/nemo/nemotron-streaming.html)、[OpenAI 音频 API](https://developers.openai.com/api/reference/resources/audio/subresources/transcriptions/methods/create)、[Gemini 音频](https://ai.google.dev/gemini-api/docs/audio)、[Anthropic Messages](https://platform.claude.com/docs/en/api/messages/create)。应用内附带 Whisper、sherpa-onnx、ONNX Runtime、FluidAudio、MLX 及其 Swift 依赖的许可证及相关第三方声明；模型许可见设置中的对应模型卡。

### 开发时采集与离线回放 Gemini 直译

仅 Debug 构建支持采集，默认关闭。在本地 Git 工作树外新建一个仅当前用户可访问的目录（权限 `0700`），在启动 Debug 进程时用 `ALTRANSCRIBE_GEMINI_SERVER_TRACE` 指向其中尚不存在的绝对路径，例如 `$TRACE_DIR/session.jsonl`。这个进程只采集下一场 Gemini 直译，停止或取消后关闭文件。再次采集须重新启动并指定新文件。请只在单次调试进程中设置，避免写入长期环境或用户偏好。

每行对应一条入站消息，`seq` 是接收序号，`elapsedUs` 是单调相对时间，`audioMs` 是采集进度，`connection` 区分连接，`payloadBase64` 保存服务端原始消息字节。采集不写出站请求、认证头或连接地址。文件以 `0600` 创建，路径不安全、文件已存在或写入失败时录制仍可继续。原始消息可能含音频、文本和会话恢复凭据。**原始文件只留本机，不要提交、上传或转发。** 共享时只用合成语音，按字段白名单清理恢复凭据、标识和音频数据，保留消息的顺序、相对时间和空占位，用 `payload` 存脱敏后的 JSON 对象。

在仓库根目录运行下列命令即可单独回放。`TRACE_DIR` 需指向存放回放文件的专用目录。回放按相对时间驱动同一套消息解包和分段逻辑，不连接云服务。它会在文件旁新建 `replay-…` 私有目录，写入记录，重新读取并导出 `Replay.srt`。请结合合成语音清单核对原译文、分段与时间。回放无法测量真实网络或停录耗时。

```sh
ALTRANSCRIBE_GEMINI_REPLAY="$TRACE_DIR/session.jsonl" \
  swift test --package-path apple --filter GeminiReplayTests/testReplayGeminiServerTrace
```

若为一段合成录音核对过每条双语字幕，可在回放文件旁放置同名的 `session.expected.tsv`。每行按顺序写入原文结束时间（整数毫秒）、原文关键词、译文关键词，三列用制表符分隔，不写表头。同一栏内用 `|` 分隔必须按顺序出现的词。回放时会逐条检查重开记录和字幕的两侧文字与连续时间范围。此参照只用于已人工确认每段范围的样本，不能用句数推断其他录音的配对。没有参照文件时仍可回放，应用不会自动创建参照文件。
