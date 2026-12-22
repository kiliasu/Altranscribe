<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/logo-on-dark.png"><img src="docs/images/logo-on-light.png" width="200" alt="Altranscribe logo"></picture></p>

# Altranscribe

[简体中文](README.zh-CN.md)

Altranscribe turns speech into text as you hear it, and translates it along the way. It listens to the microphone or to whatever your device is playing, and it also takes audio and video files.

<p align="center">
  <img src="docs/images/macos/live-en.webp" width="75%" alt="The Mac app transcribing an English lecture, with a Chinese translation under each line">
  <img src="docs/images/ios/iphone-live-en.webp" width="22%" alt="The recording screen on iPhone, showing the same lecture with its translation">
</p>

## Features

- Text and translation appear while people are still talking, matched line by line. On Windows, Mac and Android, floating captions can sit on top of other windows.
- Add several recordings or videos at once. Each becomes a transcript, with a translation, title and summary if you want them.
- Every platform has a speech model that runs on the device. You can also use OpenAI or Gemini with your own API key.
- Translations and summaries come from a text model you choose: OpenAI, Gemini, Anthropic, or an OpenAI-compatible service such as Ollama.
- Search your transcripts and export them as TXT, Markdown, a web page, or SRT or WebVTT subtitles.

## Platforms and download

| Platform | Requires | Version | Install |
| --- | --- | --- | --- |
| Windows | Windows 10 or 11, x64 | 2.0.0 | Download the zip, extract it and run the app; transcribing files also needs FFmpeg |
| Mac | macOS 26 or later, Apple silicon | 2.0.0 | Download the DMG and drag the app into Applications |
| Android | Android 10 or later, ARM64 | 2.0.0 | Download and install the APK |
| iPhone and iPad | iOS 27 or iPadOS 27, or later | 1.0.0 | Not on the App Store and no download; build it yourself with a Mac and Xcode |

Downloads are on the [Releases](https://github.com/kiliasu/Altranscribe/releases) page. The Windows app is not code-signed and the Mac app is not notarized by Apple, so both systems block the first launch. The [installation guide](docs/en/install.md) shows how to allow it. On iPhone and iPad the app hears only the microphone, not what other apps are playing.

Before the first session, download a local model or enter an API key. The [user guide](docs/en/usage.md) walks through it.

## Privacy

- There is no account, and the app collects no usage data. Transcripts stay on your device.
- If both the speech model and the text model are local, nothing leaves the device. With a cloud service, audio and related text are sent to the selected provider, which may charge for its use.
- The Windows and Android apps never save live audio. The Mac, iPhone and iPad apps keep a recording by default, and you can turn that off.

The [privacy notes](docs/en/privacy.md) say where files are kept and how keys are stored.

Recognition and translation make mistakes. Check anything important against the original audio.

## Documentation

- [Installation](docs/en/install.md), with upgrading from 1.0.0 and building from source
- [User guide](docs/en/usage.md), with the differences between platforms
- [Speech models](docs/en/models.md) and [cloud services](docs/en/cloud-providers.md)
- [Using a computer's models from a phone](docs/en/remote-processing.md) (Android and Windows)
- Technical notes: [Mac](apple/README.md) and [iPhone and iPad](apple/iOS/README.md), both in Chinese, and [Contributing](docs/CONTRIBUTING.md)

## License

The application code is under the [MIT License](LICENSE). Third-party components and models keep their own licenses, listed in the [third-party notices](docs/en/third-party.md).
