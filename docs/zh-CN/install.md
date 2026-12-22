# 安装说明

[English](../en/install.md) | 简体中文 | [首页](../../README.zh-CN.md)

安装包都在 [Releases](https://github.com/kiliasu/Altranscribe/releases)。iPhone 和 iPad 版没有安装包，见[下文](#iphone-和-ipad)。

## Windows

需要 x64 的 Windows 10 或 11。

1. 下载 `Altranscribe-2.0.0-windows-x64.zip`，解压到一个固定的位置，运行里面的 `Altranscribe.exe`。文件夹里的文件要放在一起，不要单独移走 exe。
2. 程序没有代码签名，首次运行时 Windows 可能提示「已保护你的电脑」。点「更多信息」，再点「仍要运行」。
3. 提示缺少 DLL 时，安装 [Visual C++ x64 运行库](https://aka.ms/vs/17/release/vc_redist.x64.exe)。
4. 要转录音视频文件，还需要安装 [FFmpeg](https://ffmpeg.org/download.html) 并加入 PATH，然后重启应用。只做实时转录不需要它。

## Mac

需要 macOS 26 及以上和 Apple 芯片。

1. 下载 `Altranscribe-2.0.0-macOS-arm64.dmg`，双击打开，在弹出的窗口里把 Altranscribe 拖进「应用程序」。
2. 应用没有经过 Apple 公证，首次打开会被拦下。到「系统设置 → 隐私与安全性」，点「仍要打开」。
3. 第一次使用麦克风或系统声音时，macOS 会分别询问，点「允许」即可。系统声音用的是「仅系统录音」权限，应用不读取屏幕画面。

如果点过「不允许」，macOS 不会再次询问。应用会提示缺少哪项权限，点提示里的「打开系统设置」，打开开关后回到应用重新开始。

## Android

需要 Android 10 及以上的 ARM64 设备。

下载并安装 `Altranscribe-2.0.0-android-arm64.apk`，按提示允许安装来自该来源的应用。麦克风、相机、通知和悬浮窗权限在用到时才会申请，相机只用来扫描电脑上的配对二维码。

## iPhone 和 iPad

需要 iOS 27 或 iPadOS 27。应用没有上架 App Store，也没有可下载的安装包，目前只能从源码装到自己的设备上。你需要一台装有 Xcode 27 的 Mac 和一个 Apple 账户。

1. 安装 XcodeGen：`brew install xcodegen`。
2. 打开 `apple/iOS/project.yml`，找到 `AltranscribeApp` 和 `AltranscribeWidgets` 下的 `PRODUCT_BUNDLE_IDENTIFIER`，把这两行改成你自己的标识符，后者要以前者开头，例如 `com.example.altranscribe` 和 `com.example.altranscribe.widgets`。文件里其他地方的 `app.altranscribe.ios` 保持原样。
3. 在 `apple/iOS` 目录运行：

   ```sh
   xcodegen generate
   open Altranscribe.xcodeproj
   ```

4. 在 Xcode 里给 `AltranscribeApp` 和 `AltranscribeWidgets` 两个目标选择你的签名团队，连接 iPhone 或 iPad 后运行。设备上要先打开开发者模式。

免费的 Apple 账户签出来的应用 7 天后失效，到时重新运行一次即可。

## 从 1.0.0 升级

- Windows：退出旧版，解压新版并运行。文稿、设置和模型不在程序文件夹里，旧文件夹可以删掉。
- Mac：把新版拖进「应用程序」并替换旧版。macOS 会重新询问麦克风和系统声音的权限，也可能询问钥匙串里的 API Key。2.0 不再需要录屏权限，系统设置里旧的 Altranscribe 条目可以移除。
- Android：直接安装新的 APK，覆盖旧版。
- 手机连接电脑使用时，两边都要更新到 2.0.0。

## 从源码构建

### Windows

需要 Flutter 3.47.3，以及安装了「使用 C++ 的桌面开发」的 Visual Studio 2022（或 Build Tools 2022）。

```powershell
./dev.ps1
./dev.ps1 -Build -Release
```

第一条启动应用，第二条构建正式版，输出在 `build/windows/x64/runner/Release/`。Android 构建、测试和代码结构见[开发说明（英文）](../CONTRIBUTING.md)。

### Mac

需要 Apple 芯片的 Mac、macOS 26、Xcode 27 或更新版本，以及 CMake（`brew install cmake`）。Xcode 的 Metal 工具链要另外下载，第一条命令就是下载它。在仓库根目录运行：

```sh
xcodebuild -downloadComponent MetalToolchain
bash apple/scripts/bootstrap-whisper.sh
bash apple/scripts/install-app.sh
open /Applications/Altranscribe.app
```

`install-app.sh` 构建应用并装进「应用程序」，只保留这一份。Mac 上有开发者签名身份时用它签名，这样重新构建后，macOS 仍保留已授予的权限。其余见 [Mac 技术说明](../../apple/README.md)。
