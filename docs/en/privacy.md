# Privacy

English | [简体中文](../zh-CN/privacy.md) | [Home](../../README.md)

Altranscribe has no account and no server of its own, and it collects no usage data. It goes online to download models and the programs that run them, and when you choose a cloud service or a host computer.

## Audio

The Windows and Android apps keep live audio in memory only and never write it to a file.

The Mac, iPhone and iPad apps save a recording of each live session by default. Turn off **Save Recording** before you start if you don't want one.

- On a Mac, recordings are in `~/Documents/Altranscribe/Recordings/`. You can choose another folder in Settings.
- On iPhone and iPad they are in the Files app, in `Altranscribe/Recordings` under **On My iPhone** or **On My iPad**.

If an iPhone or iPad loses its connection during a session, the audio from that stretch is stored on the device so the missing text can be filled in later.

## Transcripts and settings

| Platform | Location |
| --- | --- |
| Windows | `%LOCALAPPDATA%\Altranscribe\` |
| Android | the app's private storage |
| Mac | `~/Library/Application Support/Altranscribe/` |
| iPhone, iPad | the app's private storage |

Transcripts stay on the device that made them and do not sync between devices. Deleting a transcript does not delete the audio or video file you imported.

## What leaves the device

- With a local speech model and a local text model, no audio or text is uploaded.
- With a cloud service, audio and the text needed for the task are sent to the selected provider. How they are stored, used and charged for is set by that provider's terms.
- When Gemini transcribes a file, the audio is uploaded to Google temporarily and the app deletes it when the task ends. If the app can't confirm the deletion it tells you; the temporary files expire after 48 hours.
- When an Android phone or another Windows computer uses a host's models, the content goes to that host. The host does not keep the client's transcripts or recordings.

## API keys and credentials

API keys and host credentials are encrypted by the operating system: DPAPI on Windows, Keystore on Android, and the keychain on Mac, iPhone and iPad. They are never written to transcripts, and you enter them again on a new device.

## Network connections

Cloud services always use HTTPS.

Sharing from a Windows host uses plain HTTP without encryption, so turn it on only on networks you trust. It is off by default.

A text service you run yourself can be reached over HTTP on the same computer. The Mac, iPhone and iPad apps can also reach servers on your local network or Tailscale that way. Public addresses must use HTTPS.

## Logs

The Windows and Android apps write a diagnostic log that contains no transcripts or API keys. **Settings → Logs** opens it, or shares the latest one on Android. Logs stay on the device unless you send them to someone.
