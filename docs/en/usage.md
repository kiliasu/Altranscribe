# User guide

English | [简体中文](../zh-CN/usage.md) | [Home](../../README.md)

## Getting started

### Windows and Android

1. Under **Settings → Speech model**, choose how speech is recognized: a local model, a Windows host on your network, or OpenAI or Gemini. Local models download in the same panel, and on Windows so do the programs that run them.
2. If you want translations, titles or summaries, pick a model under **Settings → Text model**: Ollama or another OpenAI-compatible service on the computer, an online compatible service, or OpenAI, Gemini or Anthropic.
3. On the home page, choose the microphone, system audio or both, set the source and target languages, and press **Start transcription**.
4. **Stop & save** moves the transcript to the **Library**. The last few lines, translations and the summary finish in the background.

![The Windows app transcribing live, with a Chinese translation under each line](../images/windows/live-en.webp)

A phone can borrow your computer's models: turn on sharing on the computer's **Devices** page and scan the QR code with the phone. See [connecting to a Windows host](remote-processing.md).

### Mac

1. Press ⌘, to open Settings. Under **Speech**, download a model or save an API key. New installs use the English Nemotron model, about 662 MB; for Chinese and other languages there is a multilingual one of about 682 MB.
2. If you want translations or summaries, choose a service and model under **Text**.
3. In the bar at the bottom of the window, choose the source, speech model and language, turn on translation and summary if you want them, and press **Start**. If a model, key or permission is missing, a note above **Start** says so and has a button to fix it.
4. When you stop, the transcript appears in the sidebar.

![The Mac app transcribing live, with earlier transcripts in the sidebar](../images/macos/live-en.webp)

### iPhone and iPad

1. Tap the red record button at the bottom. The first time, the app asks for the microphone; if there is no API key yet, it asks for one first.
2. The capsule beside the button names the current speech model. Tap it to change the model, choose a language to translate into, or turn **Summary** and **Save Recording** on or off.
3. More choices are in **Settings**, under **Speech Model** and **LLM**.
4. Recording continues when the screen is locked. You can pause and stop from the Lock Screen and the Dynamic Island.

<p>
  <img src="../images/ios/iphone-library-en.webp" width="24%" alt="The list of transcripts on iPhone">
  <img src="../images/ios/iphone-live-en.webp" width="24%" alt="The recording screen on iPhone">
  <img src="../images/ios/ipad-library-en.webp" width="36%" alt="The iPad app, with the list on the left and a transcript on the right">
</p>

## Captions

Windows, Mac and Android have floating captions. They show both languages or only the translation, and you can set the text size and how many sentences stay on screen. Windows and Android can also show only the original, and let you change the font and opacity.

![Floating captions on Windows with the last two English sentences and their Chinese translations](../images/windows/captions-en.webp)

<p>
  <img src="../images/android/live-en.webp" width="24%" alt="The Android app transcribing live">
  <img src="../images/android/captions-en.webp" width="24%" alt="Floating captions on Android over another app">
</p>

iPhone and iPad have no floating captions. Tap **Captions** at the top right of the recording screen for large full-screen text on black.

## Transcribing files

Switch to **Files**, add one or more files and start. On a Mac you can drop in a whole folder. On iPhone and iPad, tap the plus button at the top right to import from Files or Photos.

![The Windows file queue with three audio files waiting](../images/windows/files-en.webp)

The Mac queue marks files that are missing a translation or summary. **Retry** fills in only what is missing and does not transcribe the audio again.

![The Mac file queue, with one file that can retry its translation and summary](../images/macos/files-en.webp)

On Windows and Android, **Refine transcript** can make names and terms consistent, fix misheard words and join sentences that recognition split. The original and every change stay viewable, and you can say how names and terms should be written.

These two apps also translate a person's name the same way throughout. If you care about tone or particular names, write it in the translation requirements under **Settings → Text model**.

## Transcripts

You can search, copy, rename and delete transcripts. On Windows, Android and Mac you can also open the source file from its transcript. Missing translations and summaries can be filled in later.

Export formats are TXT, Markdown, a web page (HTML), SRT and WebVTT. You can export several transcripts at once, and on Windows and Android in several formats at once. Web pages exported from Windows and Android can include the original audio or video, and highlight the sentence being played.

| Windows | Mac |
| --- | --- |
| ![A transcript on Windows with its summary above the bilingual text](../images/windows/record-en.webp) | ![A transcript on Mac with its summary above the bilingual text](../images/macos/transcript-en.webp) |

On Windows and Android, deleting a transcript is permanent. A Mac moves the transcript and its recording to the Trash. iPhone and iPad keep them in **Recently Deleted** for 30 days. None of them delete the files you imported.

## Differences between platforms

| | Windows | Android | Mac | iPhone, iPad |
| --- | --- | --- | --- | --- |
| Audio sources | Microphone and system audio, together if you like | Microphone and system audio, together if you like | Microphone or system audio, one at a time | Microphone |
| Captions | Floating | Floating | Floating | Full screen in the app |
| Languages to choose from | Chinese, English, Japanese, Korean | Chinese, English, Japanese, Korean | 12 | 12 |
| File formats | WAV, MP3, M4A, FLAC, OGG, Opus, AAC, WMA, MP4, MKV, WebM, MOV | Same as Windows | WAV, M4A, MP3, AAC, AIFF, MP4, MOV | Audio and video the system can open |
| Saves live recordings | No | No | Yes, unless turned off | Yes, unless turned off |
| Refine transcript | Yes | Yes | No | No |
| Local network sharing | Host or client | Client | No | No |

These are the languages you can set as spoken or translate into. The 12 are Chinese, English, Japanese, Korean, Spanish, French, German, Portuguese, Italian, Russian, Arabic and Hindi. OpenAI and Gemini can detect the spoken language by themselves. What is actually recognized also depends on the model you choose.

The [model guide](models.md) lists the speech engines on each platform. All of the apps come in English and Simplified Chinese, with light and dark appearance. Windows and Android also have a choice of amber or baseline colors.

## Known limitations

- Recognition and translation make mistakes. Times marked "≈" are estimates.
- Speakers are not told apart, and recordings can't be played back inside the app.
- Whether a file opens depends on how it is encoded, not only on its extension.
- If the connection drops while you transcribe live with OpenAI or Gemini, recording continues and the app reconnects by itself. A long outage leaves a gap, which the transcript marks. The iPhone and iPad apps fill the gap afterwards from the audio they recorded.
- When a cloud service translates speech directly, the original and the translation may break into sentences differently. The app points out passages to check.
- Android can't capture calls or protected content.
- On Android, only the Nemotron streaming models run on the phone. To use Whisper, connect to a Windows host.
