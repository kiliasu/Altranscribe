import AppIntents
import Foundation

/// Starts a transcription, from the Action button, Siri, Spotlight or Shortcuts. When it can, it starts without
/// opening the app, as Record would, with the Live Activity showing it; a missing key or microphone permission brings
/// the app forward to ask.
struct StartTranscriptionIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "Start Transcription"
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

    @Dependency private var controls: SessionControls

    func perform() async throws -> some IntentResult {
        if await controls.start() { return .result() }
        try await continueInForeground(nil, alwaysConfirm: false)
        await controls.startOnScreen()
        return .result()
    }
}

struct AltranscribeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartTranscriptionIntent(),
                    phrases: ["Start a transcription in \(.applicationName)", "Transcribe with \(.applicationName)"],
                    shortTitle: "Start Transcription",
                    systemImageName: "waveform")
    }
}
