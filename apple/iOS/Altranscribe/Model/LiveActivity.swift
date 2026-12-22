import ActivityKit
import AppIntents
import Foundation

/// What the intents outside the app — the Live Activity's buttons, the App Shortcut — act on. The app gives it its
/// model when it launches, before any intent runs.
@MainActor final class SessionControls: Sendable {
    private weak var model: AppModel?

    init(model: AppModel) { self.model = model }

    func togglePause() { model?.togglePause() }
    func pause() { model?.pause() }
    func resume() { model?.resume() }
    func stop() { model?.stop() }

    /// Starts a session as Record would, and waits until it listens, so the Live Activity is up before the intent ends.
    /// Returns false when the app has to come forward: a key to enter, the microphone to allow, a language to
    /// download, a start that failed or is still getting ready.
    func start() async -> Bool {
        guard let model else { return false }
        guard model.phase == .idle else { return true }
        // A launch out of sight hasn't looked at the keys or Apple Speech yet.
        await model.refreshKeys()
        if model.settings.speechProvider == .appleSpeech { await model.refreshAppleSpeech() }
        guard model.phase == .idle else { return true }
        guard model.canStartUnseen else { return false }
        model.start()
        for _ in 0..<100 where model.phase == .preparing { try? await Task.sleep(for: .milliseconds(100)) }
        // The Live Activity is requested on the turn after the session begins listening.
        await Task.yield()
        return model.isCapturing
    }

    /// A second press of the Action button: the session that runs stops and is saved, as Stop would.
    func stopIfRunning() -> Bool {
        guard let model, model.isCapturing else { return false }
        model.stop()
        return true
    }

    /// With the app on screen: the key sheet when the key is missing, otherwise Record. A session already starting,
    /// or a problem already waiting to be read, is left to show itself.
    func startOnScreen() {
        guard let model, model.phase == .idle, model.alert == nil else { return }
        if model.needsKey { model.requestKey(then: .start) } else { model.start() }
    }
}

/// The running session's Live Activity: shown while the session listens or pauses, gone the moment it stops.
@MainActor final class SessionLiveActivity {
    /// The activity on screen, by its id: the activity itself is reached where it is used, off the main actor.
    private var activityID: String?
    private var shown: SessionActivityAttributes.ContentState?
    /// The last change sent, so the next waits for it: changes reach the screen in the order they were made.
    private var sending: Task<Void, Never>?
    /// Moves the stale date on while the app is alive, so one left behind by an app that died stops looking live.
    private var keepingFresh: Task<Void, Never>?
    /// An activity the app stopped keeping up — it crashed, or the system ended it — stops its clock within half a
    /// minute rather than counting on as if it still recorded; refreshed every ten seconds, two late refreshes in a row
    /// don't make a live one look stopped.
    private static let freshFor: TimeInterval = 30
    private static let refreshEvery: Duration = .seconds(10)

    init() {
        // One left over from a session that ended with the app.
        let leftovers = Activity<SessionActivityAttributes>.activities.map(\.id)
        if !leftovers.isEmpty { Task { await Self.end(leftovers) } }
    }

    func show(clockStart: Date, pausedAt: Date?) {
        let state = SessionActivityAttributes.ContentState(clockStart: clockStart, pausedAt: pausedAt)
        guard state != shown else { return }
        shown = state
        if activityID != nil {
            send(state)
        } else if ActivityAuthorizationInfo().areActivitiesEnabled {
            let content = ActivityContent(state: state, staleDate: .now + Self.freshFor)
            activityID = (try? Activity.request(attributes: SessionActivityAttributes(), content: content, pushType: nil))?.id
            if activityID != nil { keepFresh() }
        }
    }

    private func send(_ state: SessionActivityAttributes.ContentState) {
        guard let activityID else { return }
        let previous = sending
        sending = Task {
            await previous?.value
            await Self.update(activityID, to: state, staleDate: .now + Self.freshFor)
        }
    }

    /// Sends the state again every few seconds: a new stale date, and a fresh look for the clock past the hour.
    private func keepFresh() {
        keepingFresh?.cancel()
        keepingFresh = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.refreshEvery)
                guard !Task.isCancelled, let self, let shown = self.shown else { return }
                self.send(shown)
            }
        }
    }

    func end() {
        shown = nil
        keepingFresh?.cancel(); keepingFresh = nil
        guard let activityID else { return }
        self.activityID = nil
        let previous = sending
        sending = Task {
            await previous?.value
            await Self.end([activityID])
        }
    }

    /// The app is being closed: the activity goes before the app does, waiting a moment at most, so the Dynamic Island
    /// and the Lock Screen don't go on counting a session that has ended.
    func endBeforeQuitting() {
        shown = nil
        keepingFresh?.cancel(); keepingFresh = nil
        guard let activityID else { return }
        self.activityID = nil
        let ended = DispatchSemaphore(value: 0)
        Task.detached {
            await Self.end([activityID])
            ended.signal()
        }
        _ = ended.wait(timeout: .now() + 1)
    }

    private nonisolated static func update(_ id: String, to state: SessionActivityAttributes.ContentState, staleDate: Date) async {
        for activity in Activity<SessionActivityAttributes>.activities where activity.id == id {
            await activity.update(ActivityContent(state: state, staleDate: staleDate))
        }
    }

    private nonisolated static func end(_ ids: [String]) async {
        for activity in Activity<SessionActivityAttributes>.activities where ids.contains(activity.id) {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
