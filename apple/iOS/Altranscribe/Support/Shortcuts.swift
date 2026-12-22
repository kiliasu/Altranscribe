import AppIntents
import Foundation

/// Starts a transcription, or stops the one running — the Action button's press and press again, and Siri, Spotlight
/// and Shortcuts. When it can, it starts without opening the app, as Record would, with the Live Activity showing it;
/// a missing key or microphone permission brings the app forward to ask.
struct StartTranscriptionIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "Start or Stop Transcription"
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

    @Dependency private var controls: SessionControls

    func perform() async throws -> some IntentResult {
        if await controls.stopIfRunning() { return .result() }
        if await controls.start() { return .result() }
        try await continueInForeground(nil, alwaysConfirm: false)
        await controls.startOnScreen()
        return .result()
    }
}

struct AltranscribeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartTranscriptionIntent(),
                    phrases: ["Transcribe with \(.applicationName)", "Start or stop a transcription in \(.applicationName)"],
                    shortTitle: "Transcribe",
                    systemImageName: "waveform")
    }
}
