import XCTest
import SwiftUI
import AVFoundation
import AudioToolbox
@testable import Altranscribe
import AltranscribeCore

@MainActor final class MicrophoneSelectionTests: XCTestCase {
    func testSelectionPersistsAndTheSourceMenuWritesIt() throws {
        var settings = AppSettings()
        let legacy = try JSONEncoder().encode(settings)
        XCTAssertNil(try JSONDecoder().decode(AppSettings.self, from: legacy).microphoneDeviceUID)
        settings.microphoneDeviceUID = "disconnected-test-microphone"
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)).microphoneDeviceUID,
                       settings.microphoneDeviceUID)
        XCTAssertThrowsError(try MicrophoneDevice.resolve(settings.microphoneDeviceUID), "A missing selection must never fall back to the default microphone")

        // The source menu writes the source and the microphone in one choice.
        let model = AppModel(paths: AppPaths(root: temporaryRoot()))
        XCTAssertEqual(model.sourceChoice, .microphone(nil))
        model.sourceChoice = .microphone(settings.microphoneDeviceUID)
        XCTAssertEqual(model.source, .microphone)
        XCTAssertEqual(model.settings.microphoneDeviceUID, settings.microphoneDeviceUID)
        model.sourceChoice = .system
        XCTAssertEqual(model.source, .system)
        XCTAssertEqual(model.settings.microphoneDeviceUID, settings.microphoneDeviceUID, "Listening to the Mac keeps the microphone for next time")
        XCTAssertEqual(model.sourceChoice, .system)
        // Either source, with a microphone that is there or one that is not, fits the narrowest page.
        let view = NSHostingController(rootView: SessionComposer(model: model, live: true).docked())
        for choice in [SourceChoice.microphone(nil), .microphone(settings.microphoneDeviceUID), .system] {
            model.sourceChoice = choice
            XCTAssertLessThanOrEqual(view.sizeThatFits(in: CGSize(width: 590, height: 400)).width, 590)
        }
        model.sourceChoice = .microphone(nil)
        XCTAssertNil(model.settings.microphoneDeviceUID)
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
