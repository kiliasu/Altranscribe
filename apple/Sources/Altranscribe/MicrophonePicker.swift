import SwiftUI
import CoreAudio
import Observation
import AltranscribeCore

struct MicrophoneDevice: Identifiable, Equatable {
    let id: String
    let name: String
    let audioID: AudioDeviceID

    static var defaultID: AudioDeviceID {
        var address = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr else { return 0 }
        return id
    }

    static func available() -> [Self] {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            var streams = Self.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
            var bytes: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &bytes) == noErr, bytes > 0,
                  let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName) else { return nil }
            return Self(id: uid, name: name, audioID: id)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func resolve(_ uid: String?) throws -> Self {
        let devices = available()
        if let uid {
            guard let device = devices.first(where: { $0.id == uid }) else {
                throw AppError("The selected microphone is unavailable. Connect it or choose another microphone.")
            }
            return device
        }
        guard let device = devices.first(where: { $0.audioID == defaultID }) else { throw AppError("No microphone is available.") }
        return device
    }

    static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}

/// CoreAudio can report a default input change without stopping the audio
/// engine. Listen for device availability and routing changes in both the
/// picker and a running recording, independently of which view is visible.
@MainActor final class MicrophoneChanges {
    private let listener: AudioObjectPropertyListenerBlock
    private static let selectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice]

    init(_ changed: @escaping @MainActor @Sendable () -> Void) {
        listener = { _, _ in Task { @MainActor in changed() } }
        for selector in Self.selectors {
            var address = MicrophoneDevice.address(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        }
    }

    isolated deinit {
        for selector in Self.selectors {
            var address = MicrophoneDevice.address(selector)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        }
    }
}

/// The microphones connected now and the one the system uses, kept current as devices come and go.
@MainActor @Observable final class MicrophoneList {
    private(set) var devices = MicrophoneDevice.available()
    private(set) var defaultID = MicrophoneDevice.defaultID
    @ObservationIgnored private var changes: MicrophoneChanges?

    init() {
        changes = MicrophoneChanges { [weak self] in self?.refresh() }
    }

    func refresh() {
        let devices = MicrophoneDevice.available(), defaultID = MicrophoneDevice.defaultID
        if devices != self.devices { self.devices = devices }
        if defaultID != self.defaultID { self.defaultID = defaultID }
    }
}
