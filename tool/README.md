# Gemini direct translation on Windows

## Replay one synthetic conversation offline

Use the Flutter SDK listed in [Contributing](../docs/CONTRIBUTING.md) with the project dependencies already installed. In a private test directory **outside the checkout**, put a mono 16 kHz signed PCM16 WAV with a standard 44-byte header and its matching inbound messages side by side. In this example the files are `talk.wav` and `talk.jsonl`. Point to the common name without the extension.

```powershell
$env:ALTRANSCRIBE_GEMINI_REPLAY = Join-Path $env:LOCALAPPDATA 'AltranscribeLab\talk'
try {
  flutter test --no-pub tool/gemini_replay_test.dart
} finally {
  Remove-Item -LiteralPath Env:\ALTRANSCRIBE_GEMINI_REPLAY
}
```

The test substitutes the audio input and WebSocket transport. It uses the regular decoder, controller, record store and WebVTT exporter. It sends nothing to a provider and uses no saved credentials. The conversation advances in 100 ms audio blocks. Stop, trailing silence and late replies run at normal speed. Use a single connection with a setup response and a continuous input clock. A reconnect or a manual pause needs its own session driver. The app closes the socket once the service reports that it has no words left, so playback and empty reports can remain. Replay checks every remaining frame and fails if one has words.

Replay checks the original order and content of both text streams, ignoring whitespace, and verifies the saved cues against the exported subtitles. To check **which** source goes with each translation, supply a separately checked `talk.expected.json` file. Each row gives start and end in milliseconds, source text, target text and the stored translation status.

```json
{"status":"completed","lines":[[200,1800,"Open the gate.","请开门。","streamed"]]}
```

Without that file, inspect the pairings independently. A successful text comparison alone cannot detect a one-line shift.

## Capture one source in a debug build

The ordinary app and Release builds do not install a recorder. Only use a test profile and synthetic speech. A live run uses the account and quota selected in the debug app. Use the offline command above when you do not have permission for a live call.

In PowerShell, choose `system` or `microphone` and a **new** file in an existing, private local NTFS directory. Keep it out of repositories, shared folders and cloud sync. Use a dedicated audio source with other apps muted. The example creates a fresh directory for this run.

```powershell
$lab = Join-Path $env:LOCALAPPDATA ('AltranscribeLab-' + [guid]::NewGuid())
New-Item -ItemType Directory -Path $lab | Out-Null
$env:ALTRANSCRIBE_GEMINI_TRACE = Join-Path $lab 'talk.jsonl'
$env:ALTRANSCRIBE_GEMINI_TRACE_SOURCE = 'system'
try {
  ./dev.ps1 -Target tool/gemini_debug.dart
} finally {
  Remove-Item -LiteralPath Env:\ALTRANSCRIBE_GEMINI_TRACE,Env:\ALTRANSCRIBE_GEMINI_TRACE_SOURCE
}
```

Start Gemini direct translation with the chosen source. The first matching recording claims the destination until the process exits. Stop normally to flush it. To exercise capture without a live call, run the offline command in the same process environment with a separate, unused trace path. A refused or stalled write disables tracing and may leave an incomplete file. It does not stop the recording.

Each JSONL line has a sequence number `seq`, monotonic milliseconds `tMs` since capture opened, a connection index and the replay position `audioMs`. The latter includes the silent flush and elapsed time after end of stream. Other capture clients can omit it and use time relative to `setupComplete`. Text WebSocket messages are in `payload`. Binary messages use `payloadBase64` for the original UTF-8 bytes. Messages are recorded before decoding, including events that the app ignores.

Replay also accepts `elapsedUs` (monotonic microseconds) or `elapsedMs` in place of `tMs`, and a decoded JSON object in `payload` with `kind` set to `text` or `binary`. A binary review packet is re-encoded as UTF-8. When the sender freezes `audioMs` at the length of the WAV, replay continues on the relative receive clock after the last audio sample.

## Prepare a review copy

**Keep the original local.** It can contain generated audio, transcript text, session identifiers and resumption credentials. The recorder does not collect outgoing setup, URLs or authentication headers. It gives file access only to the current Windows account.

```powershell
dart tool/share_gemini_trace.dart --synthetic (Join-Path $lab 'talk.jsonl')
```

The command writes a separate `talk.review.jsonl` without any upload. It retains the packet order, clocks, transcription fields and completion signals. The review copy stores decoded objects. Audio becomes empty placeholders with type and size when available. Event IDs are relabeled. Session updates and unknown fields are dropped, retaining their packet slots. Pair the copy with `talk.review.wav` containing the same synthetic input. Read all retained text and check the decoded packets before transferring the review copy. This tool cannot anonymize speech. Never commit either trace, test transcripts or audio files.
