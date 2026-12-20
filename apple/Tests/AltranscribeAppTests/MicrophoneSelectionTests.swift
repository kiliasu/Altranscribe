import XCTest
import SwiftUI
import AVFoundation
import AudioToolbox
@testable import Altranscribe
import AltranscribeCore

@MainActor final class MicrophoneSelectionTests: XCTestCase {
    func testSourceMenuPersistsAnUnavailableMicrophoneWithoutChangingTheDefault() throws {
        let root = temporaryRoot()
        func open() -> AppModel {
            AppModel(paths: AppPaths(root: root), serviceKeys: ServiceKeys(read: { _ in "" }, contains: { _ in false }))
        }
        let model = open(), uid = "offline-USB"
        XCTAssertEqual(model.sourceChoice, .microphone(nil))
        model.sourceChoice = .microphone(uid)
        model.saveSettings()
        XCTAssertEqual(open().sourceChoice, .microphone(uid))
        XCTAssertThrowsError(try MicrophoneDevice.resolve(uid), "Never fall back silently to the default microphone")
        let view = NSHostingController(rootView: CaptureBar(model: model, live: true).docked())
        XCTAssertLessThanOrEqual(view.sizeThatFits(in: CGSize(width: 590, height: 400)).width, 590)
        model.sourceChoice = .system
        model.saveSettings()
        let loaded = open()
        XCTAssertEqual(loaded.sourceChoice, .system)
        XCTAssertEqual(loaded.settings.microphoneDeviceUID, uid)
        loaded.settings.liveSource = nil
        loaded.saveSettings()
        XCTAssertEqual(open().sourceChoice, .microphone(uid))
        loaded.settings.liveSource = .file
        XCTAssertEqual(loaded.source, .microphone)
        loaded.sourceChoice = .microphone(nil)
        XCTAssertNil(loaded.settings.microphoneDeviceUID)
    }

    func testSelectedAudioUnitKeepsSystemDefaultUnchanged() throws {
        guard let uid = ProcessInfo.processInfo.environment["ALTRANSCRIBE_TEST_MICROPHONE_UID"] else {
            throw XCTSkip("Set ALTRANSCRIBE_TEST_MICROPHONE_UID to check routing on a real input; no capture is started.")
        }
        let device = try MicrophoneDevice.resolve(uid)
        let systemDefault = MicrophoneDevice.defaultID
        for voiceProcessing in [false, true] {
            let engine = AVAudioEngine()
            let input = engine.inputNode
            if voiceProcessing { try input.setVoiceProcessingEnabled(true) }
            try AudioCapture.select(device, on: input)
            var actual = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
            XCTAssertEqual(AudioUnitGetProperty(try XCTUnwrap(input.audioUnit), kAudioOutputUnitProperty_CurrentDevice,
                                               kAudioUnitScope_Global, 0, &actual, &size), noErr)
            XCTAssertEqual(actual, device.audioID)
            XCTAssertEqual(MicrophoneDevice.defaultID, systemDefault, "Per-app selection must leave the system input unchanged")
        }
    }
}
