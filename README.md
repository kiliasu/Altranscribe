<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/logo-on-dark.png"><img src="docs/images/logo-on-light.png" width="240" alt="Altranscribe logo"></picture></p>

# Altranscribe

Real-time transcription and translation for Windows, Android and macOS. Microphone input, system audio and media files become transcripts, with floating bilingual captions.

[简体中文](README.zh-CN.md)

![Altranscribe transcribing an English lecture into Chinese](docs/images/live-light-en.png)

<details><summary>Dark theme</summary>

![Altranscribe in the dark theme](docs/images/live-dark-en.png)

</details>

## Download

Get the app from [Releases](https://github.com/kiliasu/Altranscribe/releases):

- **Windows x64**: extract the zip and run `Altranscribe.exe`; keep the folder intact. The app is not code-signed, so Windows may say "Windows protected your PC" on first run; choose "More info → Run anyway". If Windows reports missing DLLs, install the [Visual C++ x64 runtime](https://aka.ms/vs/17/release/vc_redist.x64.exe). Transcribing audio and video files also needs [FFmpeg](https://ffmpeg.org/download.html) on your PATH.
- **Android 10 or later (ARM64)**: install the APK and allow installs from that source when asked. It asks for the microphone, the camera, notifications and drawing over other apps only when a feature needs them.
- **macOS 26 or later (Apple silicon)**: open the DMG and drag Altranscribe into Applications. The app is not notarized by Apple: after macOS refuses to open it the first time, choose **Open Anyway** under System Settings → Privacy & Security.

## Getting started

1. Under **Settings → Speech models**, choose how speech is recognized: a local model, a Windows host on your network, or OpenAI / Gemini. Local models are downloaded in the same panel, and on Windows so are the programs that run them.
2. For translations, titles and summaries, choose a text model under **Settings → Translation & LLM**: a local or online OpenAI-compatible service such as Ollama, or OpenAI, Gemini or Anthropic.
3. Pick the microphone, system audio or both, set the languages and start. For recordings, switch to **Files** and add one or more audio or video files.
4. **Stop & save** moves the transcript to the **Library**; the last sentences, translations and the summary finish in the background.

A phone can use your computer's models: turn on sharing on the computer's **Devices** page and scan its QR code with the phone; see [connecting to a Windows host](docs/en/remote-processing.md). The [model guide](docs/en/models.md) lists what each model needs, and [cloud services](docs/en/cloud-providers.md) covers their setup.

## Features

| Processing | Windows x64 | Android 10+ ARM64 | macOS 26+ (Apple silicon) |
| --- | --- | --- | --- |
| Local Whisper | CPU / NVIDIA GPU | No | Yes |
| Local Nemotron streaming models (CPU) | Yes | Yes | Yes |
| Local Nemotron 3.5 Transcribe | A 32 GB GPU such as the RTX 5090 | No | No |
| Local Parakeet, Apple SpeechTranscriber | No | No | Yes |
| Local Ollama or another OpenAI-compatible text service | Yes | Through a Windows host | Yes |
| Apple Intelligence text model on the device | No | No | Yes |
| Local network sharing | Host or client | Client | No |
| OpenAI / Gemini (speech and text), Anthropic and online OpenAI-compatible services (text) | Yes | Yes | Yes |

- Transcribe the microphone and system audio separately or together, with live translation.
- Floating captions show the original, the translation or both, with adjustable font, size, opacity and number of sentences.
- Queue WAV, MP3, M4A, FLAC, OGG, Opus, AAC, WMA, MP4, MKV, WebM and MOV files for transcripts, translations, titles and summaries.
- Search, copy, rename and delete transcripts; export them as TXT, Markdown, SRT subtitles or an HTML page, and jump to the source file. An HTML page with the file's audio or video highlights the sentence being played and follows playback.
- Names are translated the same way throughout. Add your own translation requirements, such as tone or preferred names, under Settings → Translation & LLM.
- File processing can correct names, terms and misheard words and join sentences that recognition split. The originals and each change stay viewable.
- English and Simplified Chinese interface, light and dark themes, amber or baseline colors.

![Floating bilingual captions](docs/images/captions-en.png)

![A saved transcript with its AI title and summary](docs/images/record-en.png)

Recognition and translation can contain errors, timestamps marked "≈" are estimates, and whether a file opens depends on its actual encoding. Speaker labels, WebVTT export and playback inside the app are not available.

## macOS

> The `devMacAstra` development build (1.4.5) uses the Mac interface shown here. The current download (1.0.0) uses the earlier interface.

Altranscribe for Mac is a native app with live transcription, translation, floating captions and a searchable library. Follow each line as it arrives, then open a recent transcript to review its summary or export subtitles.

![Live English transcription with Chinese translations, timestamps and input levels in dark mode](docs/images/macos/live-en.png)

The file queue shows which transcripts are ready to open. If a translation or summary is missing, choose **Retry** to finish it without transcribing the audio again.

![File queue with five files waiting and a Retry button for an incomplete translation and summary](docs/images/macos/files-en.png)

- Choose Nemotron streaming models (the default), Whisper, Parakeet (English or 25 European languages), Apple SpeechTranscriber, OpenAI or Gemini. Cohere Transcribe 2.0 is available for files. Download local models in Settings.
- Use Apple Intelligence on the device for translation and summaries.
- Capture the microphone or system audio, one source at a time.
- Drop in WAV, M4A, MP3, AAC, AIFF, MP4 or MOV files, or a whole folder.
- Local network sharing, automatic term correction and the HTML player are unavailable on Mac.

The screenshots use synthetic examples. See the [macOS guide and more screenshots](apple/README.md) in Chinese or browse the [earlier Mac screenshots](docs/images/macos/history/README.md).

## Privacy

- **Audio**: on Windows and Android, live audio is processed in memory and never saved as a recording. The Mac app keeps a recording of each live session in `~/Documents/Altranscribe/Recordings/` unless **Save Recording** is off.
- **Transcripts**: they stay on the device that started the task, in `%LOCALAPPDATA%\Altranscribe\` on Windows, the app's private storage on Android and `~/Library/Application Support/Altranscribe/` on the Mac. Deleting a transcript keeps the imported files.
- **Uploads**: fully local processing uploads nothing. With a cloud service, audio and the related text go to that provider, which may charge for usage; work handed to a host goes to that host.
- **Credentials**: API keys and host credentials are encrypted by the operating system, so enter them again on a new device.
- **Network sharing**: it uses unencrypted HTTP; use it only on networks you trust. Cloud services always use HTTPS.
- **Logs**: they hold no transcripts or keys; **Settings → Logs** opens or shares them.

## Build from source

**Windows**: requires Flutter 3.47.3 and Visual Studio 2022 (or its Build Tools) with "Desktop development with C++".

```powershell
./dev.ps1
./dev.ps1 -Build -Release
```

The first command starts the app; the second builds the release version into `build/windows/x64/runner/Release/`. Android builds, tests and the project layout are in [Contributing](docs/CONTRIBUTING.md).

**macOS**: requires a Mac with Apple silicon, macOS 26, Xcode 27 or later and CMake (`brew install cmake`). From the repository root:

```sh
bash apple/scripts/bootstrap-whisper.sh
bash apple/scripts/install-app.sh
open /Applications/Altranscribe.app
```

The second command builds the app and installs it in Applications as the only copy, signed with your own development identity when the Mac has one, so macOS keeps the permissions you grant across rebuilds. macOS asks for the microphone, and for **System Audio Recording Only** when you capture system audio, the first time each is used; the [macOS guide](apple/README.md) (in Chinese) has the rest.

## License

Application code: [MIT](LICENSE). Third-party components keep their own licenses, listed in the [third-party notices](docs/en/third-party.md); the Android app includes FFmpeg under LGPL 2.1+.
