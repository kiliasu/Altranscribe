# Installation

English | [简体中文](../zh-CN/install.md) | [Home](../../README.md)

Downloads are on the [Releases](https://github.com/kiliasu/Altranscribe/releases) page. There is no download for iPhone and iPad; see [below](#iphone-and-ipad).

## Windows

Requires Windows 10 or 11 on x64.

1. Download `Altranscribe-2.0.0-windows-x64.zip`, extract it somewhere it can stay, and run `Altranscribe.exe`. Keep the folder intact; the exe does not run on its own.
2. The app is not code-signed, so Windows may say "Windows protected your PC" on first run. Choose **More info**, then **Run anyway**.
3. If Windows reports missing DLLs, install the [Visual C++ x64 runtime](https://aka.ms/vs/17/release/vc_redist.x64.exe).
4. To transcribe audio and video files, install [FFmpeg](https://ffmpeg.org/download.html), put it on your PATH and restart the app. Live transcription does not need it.

## Mac

Requires macOS 26 or later and Apple silicon.

1. Download `Altranscribe-2.0.0-macOS-arm64.dmg`, open it, and drag Altranscribe into Applications in the window that appears.
2. The app is not notarized by Apple, so macOS refuses to open it the first time. Go to **System Settings → Privacy & Security** and choose **Open Anyway**.
3. macOS asks for the microphone and for system audio the first time each is used. Choose **Allow**. System audio uses the **System Audio Recording Only** permission, so the app never sees your screen.

If you chose **Don't Allow** earlier, macOS does not ask again. The app tells you which permission is missing; use the button in that message to open System Settings, turn the switch on, then start again.

## Android

Requires Android 10 or later on ARM64.

Download and install `Altranscribe-2.0.0-android-arm64.apk`, and allow installs from that source when asked. The app asks for the microphone, camera, notifications and drawing over other apps only when a feature needs them. The camera is used only to scan a computer's pairing code.

## iPhone and iPad

Requires iOS 27 or iPadOS 27. The app is not on the App Store and has no download, so for now you install it from source. You need a Mac with Xcode 27 and an Apple account.

1. Install XcodeGen: `brew install xcodegen`.
2. Open `apple/iOS/project.yml`, find `PRODUCT_BUNDLE_IDENTIFIER` under `AltranscribeApp` and `AltranscribeWidgets`, and change those two lines to identifiers of your own. The second must start with the first, such as `com.example.altranscribe` and `com.example.altranscribe.widgets`. Leave `app.altranscribe.ios` as it is elsewhere in the file.
3. In `apple/iOS`, run:

   ```sh
   xcodegen generate
   open Altranscribe.xcodeproj
   ```

4. In Xcode, choose your signing team for both targets, `AltranscribeApp` and `AltranscribeWidgets`. Connect the iPhone or iPad and run. The device needs Developer Mode turned on.

An app signed with a free Apple account stops opening after 7 days. Run it from Xcode again to renew it.

## Upgrading from 1.0.0

- Windows: quit the old version, extract the new one and run it. Transcripts, settings and models are not kept in the program folder, so you can delete the old folder.
- Mac: drag the new version into Applications and replace the old one. macOS asks again for the microphone and system audio, and may ask about the API keys in your keychain. Version 2.0 no longer needs screen recording, so you can remove the old Altranscribe entry from System Settings.
- Android: install the new APK over the old version.
- If a phone uses your computer's models, update both to 2.0.0.

## Building from source

### Windows

Requires Flutter 3.47.3 and Visual Studio 2022 (or its Build Tools) with "Desktop development with C++".

```powershell
./dev.ps1
./dev.ps1 -Build -Release
```

The first command starts the app; the second builds the release version into `build/windows/x64/runner/Release/`. Android builds, tests and the project layout are in [Contributing](../CONTRIBUTING.md).

### Mac

Requires a Mac with Apple silicon, macOS 26, Xcode 27 or later and CMake (`brew install cmake`). Xcode's Metal toolchain is a separate download, which the first command fetches. From the repository root:

```sh
xcodebuild -downloadComponent MetalToolchain
bash apple/scripts/bootstrap-whisper.sh
bash apple/scripts/install-app.sh
open /Applications/Altranscribe.app
```

`install-app.sh` builds the app and installs it in Applications as the only copy. It signs with your own development identity when the Mac has one, so macOS keeps the permissions you grant across rebuilds. The [Mac technical notes](../../apple/README.md) (in Chinese) have the rest.
