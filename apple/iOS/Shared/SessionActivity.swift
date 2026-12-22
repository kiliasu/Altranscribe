import ActivityKit
import AppIntents
import Foundation

/// A running session as the Lock Screen and the Dynamic Island show it: a red dot, the time, Pause and Stop.
struct SessionActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// When the clock would have started had it never paused, so the time shown is now less this.
        var clockStart: Date
        /// When the session paused, or nil while it listens.
        var pausedAt: Date?

        /// Whether the clock reads an hour or more, so it needs room for "1:00:00". Looked at whenever the app sends
        /// the state again, every few minutes.
        var runsPastTheHour: Bool { (pausedAt ?? .now).timeIntervalSince(clockStart) >= 55 * 60 }
    }
}

/// Where a tap on the Live Activity goes: the running session.
enum SessionLink {
    static let url = URL(string: "altranscribe://session")!
}

/// Pause, from the Lock Screen or the Dynamic Island. It runs in the app, which holds the session.
struct PauseSessionIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause"
    static let isDiscoverable = false

    #if !WIDGET_EXTENSION
    @Dependency private var controls: SessionControls
    #endif

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await controls.pause()
        #endif
        return .result()
    }
}

/// Resume, from the Lock Screen or the Dynamic Island: an audio-recording intent, so the microphone may start again with
/// the app out of sight — after a call, say.
struct ResumeSessionIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Resume"
    static let isDiscoverable = false

    #if !WIDGET_EXTENSION
    @Dependency private var controls: SessionControls
    #endif

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await controls.resume()
        #endif
        return .result()
    }
}

/// Stop, from the Lock Screen or the Dynamic Island: the transcript is saved as it would be from the app.
struct StopSessionIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop"
    static let isDiscoverable = false

    #if !WIDGET_EXTENSION
    @Dependency private var controls: SessionControls
    #endif

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await controls.stop()
        #endif
        return .result()
    }
}
