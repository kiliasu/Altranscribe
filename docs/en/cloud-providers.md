# Cloud services

English | [简体中文](../zh-CN/cloud-providers.md) | [Home](../../README.md)

Every platform supports OpenAI and Google Gemini for speech and text, and Anthropic for text, without downloading cloud models. You need a provider API key, available quota, and access to the required models. Any other service with an OpenAI-compatible API works too; see the last section.

## Setup

Menu names below are the ones on Windows and Android. On a Mac, look under **Speech** and **Text** in Settings; on iPhone and iPad, under **Speech Model** and **LLM**.

1. Open **Settings → Speech model**, select OpenAI or Gemini, and enter and save your API key.
2. Choose live transcription or direct live translation. File transcription uses the file model shown in the panel. Gemini offers two generations for each use, listed below.
3. For text translation, titles, or summaries, choose a provider and text model under **Settings → Text model**: OpenAI, Gemini or Anthropic. The same provider reuses the saved key.
4. Save, return to the home screen, choose your audio sources and languages, and start.

| Gemini use | Default | Also available |
| --- | --- | --- |
| Live transcription | `gemini-transcribe-live-1` | `gemini-3.5-transcribe-live` |
| Direct live translation | `gemini-4-live-translate` | `gemini-3.5-live-translate-preview` |
| Files | `gemini-transcribe-1` | `gemini-3.5-transcribe` |

A use you never changed follows the app's default; one you changed keeps your choice.

Transcription can be followed by a separate text translation step. Direct live translation returns both source text and translation, but titles and summaries still need a text model. Turning translation off switches live audio to transcription mode. Cloud processing detects the source language automatically by default; direct live translation only takes a target language.

Successfully listing models does not mean your account can call every model. For access or quota errors, check your provider account and the model names shown in the panel.

## Usage and charges

- Microphone and system audio use separate connections and are billed separately. Pausing stops new audio uploads. After about 90 seconds of pause the app ends a Gemini connection (the same if the provider closes it first); it reconnects when you resume and also sends what was captured while connecting.
- Direct live translation may generate translated speech. The provider may charge for it even though the app does not play it.
- Long files are submitted in sections; the original file is unchanged. Gemini file transcription temporarily uploads audio. The app attempts to delete it when the task ends and reports deletion failures.
- After **Stop & save**, final text, translations, and summaries continue processing. Wait for them to finish before starting another session.
- A file's lines are translated several at a time: eight with a cloud model, three with a local one, each in order. A request the provider rate-limits or fails on its side is repeated after a pause of a few seconds, up to four times; a refused request is not.
- If the network drops during a live session, recording continues and the app reconnects by itself; the transcript marks where text may be missing. If the key is refused or quota runs out, the session stops and keeps the text it received.
- Translation, titles and cleanup ask each model for the least reasoning it accepts. If the provider refuses a setting, the app moves up one level and remembers it.

## Known limitations

Long Gemini sessions switch to new connections automatically: `gemini-4-live-translate` allows up to 60 minutes per connection, the other live models about 10. Switching can split words, so uninterrupted recognition is not guaranteed. The preview translation API may not send final confirmation.

On Windows, Gemini live translation saves and exports the text it receives even without that confirmation. If audio follows a bilingual passage and the service returns no further text, the saved record may say “Saved, some audio has no text”. Live transcription says the same when speech at the end got no text. Check the end of the transcript. If only one side of a new passage arrives, the app waits longer and reports an incomplete translation if its counterpart never arrives. A response that arrives after the connection closes cannot be recovered.

Timestamps and the grouping of source text and translations may be approximate. Review model output. Long-running capture from both audio sources depends on network stability and service limits.

API keys are encrypted by the operating system (Windows DPAPI, Android Keystore, or the keychain on Apple devices) and are not written to transcripts. Enter them again when changing users or devices. Audio and text are sent to the provider's official endpoints; consult the selected provider for charges and data handling terms.

## Online OpenAI-compatible services

Under **Settings → Text model**, choose **OpenAI compatible**, enter the service's `https://` address including any documented prefix (for example `https://openrouter.ai/api/v1`), then enter its API key. Each address has its own saved key. Saving settings, loading models or testing the connection also saves the key you entered. Select a listed model or enter its name directly; **Test connection** can verify a model even when the service does not provide a model list. Saving settings alone does not call the chat API.

The key is sent only to its associated address. Plain `http://` addresses are accepted only for a server on the same computer; the Mac, iPhone and iPad apps also accept servers on your local network or Tailscale. Android phones can use online services this way, but a server on your computer still needs a Windows host. Requests ask the model not to reason (`reasoning_effort: none`, plus the service's own switch on DeepSeek, Zhipu, Bailian and similar). If the service refuses, the app moves up one level or leaves the setting out. A model that still reasons takes seconds longer per line, and the log says so. If a service explicitly rejects JSON Schema during text cleanup, the app retries once using JSON Object and retains local correction validation. Authentication and rate-limit errors do not trigger this retry.
