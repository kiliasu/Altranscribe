<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/logo-on-dark.png"><img src="docs/images/logo-on-light.png" width="200" alt="Altranscribe logo"></picture></p>

# Altranscribe

[简体中文](README.zh-CN.md)

Altranscribe turns speech into text as you hear it, and translates it along the way. It listens to the microphone or to whatever your device is playing, and it also takes audio and video files.

Follow a lecture in another language, a meeting, or a video that has no subtitles, with both languages in front of you. Afterwards you have a transcript you can search and export, with a title and summary if you want them.

<p align="center">
  <img src="docs/images/macos/live-en.webp" width="75%" alt="The Mac app transcribing an English lecture, with a Chinese translation under each line">
  <img src="docs/images/ios/iphone-live-en.webp" width="22%" alt="The recording screen on iPhone, showing the same lecture with its translation">
</p>

## Features

### Live transcription and translation

Text and translation appear while people are still talking, matched line by line. Windows and Android can listen to the microphone and system audio together, a Mac to one of them at a time. iPhone and iPad use the microphone and keep recording when the screen is locked. If the connection drops while you use a cloud service, the session stays open and picks up again by itself.

<p align="center">
  <img src="docs/images/windows/live-en.webp" width="70%" alt="The Windows app transcribing live, with a Chinese translation under each English line">
  <img src="docs/images/android/live-en.webp" width="25%" alt="The Android app transcribing live, with a Chinese translation under each English line">
</p>

### Floating captions

On Windows, Mac and Android, captions can sit on top of other windows, so you can keep watching the video or the meeting. Show both languages or only the translation, and choose the text size and how many sentences stay on screen. iPhone and iPad have full-screen captions inside the app.

<p align="center">
  <img src="docs/images/windows/captions-en.webp" width="60%" alt="Floating captions on Windows with the last two English sentences and their Chinese translations">
</p>

### Audio and video files

Add several recordings or videos at once. Each becomes a transcript, with a translation, title and summary if you want them. On Windows and Android the app can also make names and terms consistent and fix misheard words.

<p align="center">
  <img src="docs/images/macos/files-en.webp" width="53%" alt="The Mac file queue, with finished files, waiting files and one that can be retried">
  <img src="docs/images/windows/files-en.webp" width="42%" alt="The Windows file page with three audio files waiting">
</p>

### Transcripts

Every session is saved as a transcript that you can search, copy and rename. A missing translation or summary can be added later. Export as TXT, Markdown, a web page, or SRT or WebVTT subtitles.

<p align="center">
  <img src="docs/images/windows/record-en.webp" width="64%" alt="A transcript on Windows with its summary above the bilingual text">
  <img src="docs/images/ios/ipad-library-en.webp" width="30%" alt="The iPad app, with the list on the left and a transcript on the right">
</p>

### Models

Every platform has a speech model that runs on the device. You can also use OpenAI or Gemini with your own API key. Translations and summaries come from a text model you choose: OpenAI, Gemini, Anthropic, or an OpenAI-compatible service such as Ollama. An Android phone can also [use the models on a Windows computer](docs/en/remote-processing.md).

| Platform | Speech models that run on the device |
| --- | --- |
| Windows | Whisper, Nemotron, Cohere Transcribe |
| Mac | Whisper, Nemotron, Parakeet, Cohere Transcribe, Apple Speech |
| Android | Nemotron |
| iPhone and iPad | Apple Speech |

The [model guide](docs/en/models.md) has languages, sizes and hardware requirements.

## Platforms and download

| Platform | Requires | Version | Install |
| --- | --- | --- | --- |
| Windows | Windows 10 or 11, x64 | 2.0.0 | Download the zip, extract it and run the app; transcribing files also needs FFmpeg |
| Mac | macOS 26 or later, Apple silicon | 2.0.0 | Download and open the DMG, then drag the app into Applications in the window that appears |
| Android | Android 10 or later, ARM64 | 2.0.0 | Download and install the APK |
| iPhone and iPad | iOS 27 or iPadOS 27, or later | 1.0.0 | [Build it yourself](docs/en/install.md#iphone-and-ipad) |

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
