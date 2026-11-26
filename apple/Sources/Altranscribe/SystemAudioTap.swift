@preconcurrency import AVFoundation
import CoreAudio
import Synchronization
import AltranscribeCore

/// A permission a live session needs before it can hear anything, and where macOS lets the person grant it.
enum CapturePermission: CaseIterable {
    case microphone, systemAudio

    var message: LocalizedText {
        let names = Self.settingsNames
        return switch self {
        case .microphone: LocalizedText("Allow Altranscribe in System Settings → %@ → %@.", names.privacy, names.microphone)
        case .systemAudio: LocalizedText("Allow Altranscribe in System Settings → %@ → %@, under %@.", names.privacy, names.recording, names.audioOnly)
        }
    }
    var error: AppError { AppError(message) }
    /// The pane of System Settings that lists the app for this permission.
    var settings: URL {
        switch self {
        case .microphone: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        case .systemAudio: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!
        }
    }
    /// The permission a message asks for, so the alert that shows it can offer the way to System Settings.
    static func named(by message: LocalizedText?) -> CapturePermission? {
        allCases.first { $0.message.key == message?.key }
    }

    /// What System Settings calls these places. It follows the Mac's language, which need not be the
    /// app's: a Chinese interface on an English system should name the panes the way the person finds them.
    private static var settingsNames: (privacy: String, microphone: String, recording: String, audioOnly: String) {
        let languages = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String]
        return settingsNames(systemLanguage: languages?.first ?? "en")
    }
    static func settingsNames(systemLanguage: String) -> (privacy: String, microphone: String, recording: String, audioOnly: String) {
        let language = Locale(identifier: systemLanguage).language
        if language.languageCode == .chinese, language.script != .hanTraditional, !["TW", "HK", "MO"].contains(language.region?.identifier ?? "") {
            return ("隐私与安全", "麦克风", "录屏与系统录音", "仅系统录音")
        }
        return ("Privacy & Security", "Microphone", "Screen & System Audio Recording", "System Audio Recording Only")
    }
}

/// Whether macOS lets this app record what the Mac plays: the "System Audio Recording Only" permission.
enum SystemAudioAccess: Equatable, Sendable {
    case granted, denied, undetermined
    /// This system does not say. Capture is still attempted; only the explanation of a refusal is lost.
    case unknown

    /// A tap that was refused looks exactly like one that is allowed while nothing plays: both run and
    /// deliver silence, and Core Audio has no call that tells them apart. The privacy framework's own
    /// status check does. It only reads the answer, never asks, and is looked up by name so that a
    /// system without it is not a failure.
    static var current: SystemAudioAccess {
        guard let preflight else { return .unknown }
        switch preflight("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .undetermined
        }
    }
    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32
    private static let preflight: Preflight? = {
        guard let framework = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY),
              let symbol = dlsym(framework, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(symbol, to: Preflight.self)
    }()
}

/// Everything the Mac plays, except this app's own sound, read from a Core Audio process tap.
///
/// A tap needs only the "System Audio Recording Only" permission. macOS asks for it in place the first
/// time, nothing of the screen is recorded, and the app does not have to be reopened afterwards.
final class SystemAudioTap: @unchecked Sendable {
    /// One tap, the private device that reads it and the callback that receives its audio.
    private struct Graph {
        var tap = AudioObjectID(kAudioObjectUnknown)
        var device = AudioObjectID(kAudioObjectUnknown)
        var procedure: AudioDeviceIOProcID?
        var format = AudioStreamBasicDescription()
    }

    /// Setting up can wait for the person to answer macOS's permission alert, so it has a queue of its
    /// own: stopping the session and delivering audio never wait behind it.
    private let control = DispatchQueue(label: "app.altranscribe.system-audio", qos: .userInitiated)
    private let delivery: DispatchQueue
    private let receive: @Sendable (AVAudioPCMBuffer) -> Void
    private let interrupted: @Sendable (AppError) -> Void
    private let access: @Sendable () -> SystemAudioAccess
    /// When audio last arrived, as uptime in nanoseconds. Written on `delivery`, read on `control`.
    private let heartbeat = Atomic<UInt64>(0)
    /// Set from any thread once the session no longer wants this tap; a setup still waiting undoes itself.
    private let abandoned = Atomic<Bool>(false)
    // Everything below is confined to `control`.
    private var graph: Graph?
    private var watchdog: DispatchSourceTimer?
    private var failures = 0

    /// - Parameters:
    ///   - delivery: The queue `receive` is called on. Each buffer is only valid during that call.
    ///   - interrupted: Called once if capture stops for good after it had started.
    init(delivery: DispatchQueue, access: @escaping @Sendable () -> SystemAudioAccess = { SystemAudioAccess.current },
         receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void, interrupted: @escaping @Sendable (AppError) -> Void) {
        self.delivery = delivery; self.access = access; self.receive = receive; self.interrupted = interrupted
    }

    deinit {
        // Nothing else can reach the tap any more, so what `stop` did not get to is undone here.
        watchdog?.cancel()
        if let graph { destroy(graph) }
    }

    /// Starts capturing. Returns once the tap is running, which can take as long as the person needs to
    /// answer macOS's permission alert, and throws the permission message when the answer is no.
    /// Cancelling the task returns at once, even while that alert is still open.
    func start() async throws {
        // Asking again after a refusal shows nothing, so say where the switch is instead of recording silence.
        if access() == .denied { throw CapturePermission.systemAudio.error }
        let outcome = Outcome()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                outcome.wait(continuation)
                control.async { outcome.settle(Result { try self.open() }) }
            }
        } onCancel: {
            stop()
            outcome.settle(.failure(CancellationError()))
        }
    }

    /// Stops capturing. Safe to call from any thread, more than once, and while `start` is still waiting.
    func stop() {
        abandoned.store(true, ordering: .relaxed)
        control.async { self.close() }
    }

    private func open() throws {
        guard !abandoned.load(ordering: .relaxed) else { throw CancellationError() }
        let graph = try build()
        guard !abandoned.load(ordering: .relaxed) else { destroy(graph); throw CancellationError() }
        // The alert, if there was one, has been answered by now.
        let access = access()
        guard access == .granted || access == .unknown else { destroy(graph); throw CapturePermission.systemAudio.error }
        self.graph = graph
        failures = 0
        // The device has a clock of its own and delivers audio without pause, silence included. So a
        // while without any, a device that is gone or a tap that changed its format means the tap has
        // to be set up again: after the Mac slept, the audio system restarted, or the output moved to
        // a device with another sample rate.
        let timer = DispatchSource.makeTimerSource(queue: control)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.inspect() }
        timer.resume()
        watchdog = timer
    }

    private func close() {
        watchdog?.cancel(); watchdog = nil
        if let graph { destroy(graph); self.graph = nil }
    }

    private func build() throws -> Graph {
        var graph = Graph()
        do {
            // This app's own sound, such as a recording being played back, stays out of the transcript.
            var process = AudioObjectID(kAudioObjectUnknown), pid = getpid()
            var address = Self.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                           UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process)
            let description = CATapDescription(monoGlobalTapButExcludeProcesses: process == kAudioObjectUnknown ? [] : [process])
            description.uuid = UUID()
            description.name = "Altranscribe"
            description.isPrivate = true
            description.muteBehavior = .unmuted
            try Self.check(AudioHardwareCreateProcessTap(description, &graph.tap), graph.tap)

            address = Self.address(kAudioTapPropertyFormat)
            size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(AudioObjectGetPropertyData(graph.tap, &address, 0, nil, &size, &graph.format))
            guard graph.format.mSampleRate > 0, graph.format.mChannelsPerFrame > 0,
                  let format = AVAudioFormat(streamDescription: &graph.format) else { throw Self.unavailable }

            // A private device that holds nothing but the tap. Without tap auto-start it runs from the
            // first moment and delivers silence while nothing plays, so the session's clock and its
            // recording keep time with the room; with it, the device would wait for the first sound.
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Altranscribe",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                                   kAudioSubTapDriftCompensationKey: true]]
            ]
            try Self.check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &graph.device), graph.device)

            // macOS asks for the permission inside this call and returns when the person has answered.
            // Each buffer belongs to Core Audio and is only valid until the block returns.
            let receive = receive
            try Self.check(AudioDeviceCreateIOProcIDWithBlock(&graph.procedure, graph.device, delivery) { [weak self] _, input, _, _, _ in
                self?.heartbeat.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil),
                      buffer.frameLength > 0 else { return }
                receive(buffer)
            })
            heartbeat.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
            try Self.check(AudioDeviceStart(graph.device, graph.procedure))
            return graph
        } catch {
            destroy(graph)
            throw error
        }
    }

    private func destroy(_ graph: Graph) {
        if let procedure = graph.procedure {
            AudioDeviceStop(graph.device, procedure)
            AudioDeviceDestroyIOProcID(graph.device, procedure)
        }
        if graph.device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(graph.device) }
        if graph.tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(graph.tap) }
    }

    /// Sets the tap up again from nothing, as the regular check does when the tap went quiet.
    func renew() {
        control.async {
            guard let graph = self.graph else { return }
            self.destroy(graph)
            self.graph = nil
            self.reopen()
        }
    }

    private func inspect() {
        guard let graph, !abandoned.load(ordering: .relaxed) else { return }
        var alive: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        var address = Self.address(kAudioDevicePropertyDeviceIsAlive)
        let present = AudioObjectGetPropertyData(graph.device, &address, 0, nil, &size, &alive) == noErr && alive != 0
        var format = AudioStreamBasicDescription()
        address = Self.address(kAudioTapPropertyFormat)
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let sameFormat = AudioObjectGetPropertyData(graph.tap, &address, 0, nil, &size, &format) == noErr
            && format.mSampleRate == graph.format.mSampleRate && format.mChannelsPerFrame == graph.format.mChannelsPerFrame
            && format.mFormatID == graph.format.mFormatID && format.mFormatFlags == graph.format.mFormatFlags
        let quiet = DispatchTime.now().uptimeNanoseconds &- heartbeat.load(ordering: .relaxed)
        guard !present || !sameFormat || quiet > 2_000_000_000 else { return }
        destroy(graph)
        self.graph = nil
        reopen()
    }

    private func reopen() {
        guard graph == nil, !abandoned.load(ordering: .relaxed) else { return }
        do {
            graph = try build()
            failures = 0
        } catch {
            // The audio system can take a few seconds to come back. After that the session is told.
            failures += 1
            guard failures < 5 else {
                close()
                interrupted(AppError("System audio capture stopped. Start a new session to continue."))
                return
            }
            control.asyncAfter(deadline: .now() + 1) { [weak self] in self?.reopen() }
        }
    }

    private static let unavailable = AppError("System audio could not be captured. Try again, and restart the Mac if it keeps failing.")
    private static func check(_ status: OSStatus, _ object: AudioObjectID? = nil) throws {
        guard status == noErr, object != kAudioObjectUnknown else { throw unavailable }
    }
    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
}

/// The result `start` waits for, settled once: by the setup, or earlier by a cancelled session.
private final class Outcome: Sendable {
    private struct State {
        var waiting: CheckedContinuation<Void, Error>?
        var result: Result<Void, Error>?
    }
    private let state = Mutex(State())

    func wait(_ continuation: CheckedContinuation<Void, Error>) {
        let result = state.withLock { state -> Result<Void, Error>? in
            if state.result == nil { state.waiting = continuation }
            return state.result
        }
        if let result { continuation.resume(with: result) }
    }
    func settle(_ result: Result<Void, Error>) {
        let waiting = state.withLock { state -> CheckedContinuation<Void, Error>? in
            guard state.result == nil else { return nil }
            state.result = result
            defer { state.waiting = nil }
            return state.waiting
        }
        waiting?.resume(with: result)
    }
}
