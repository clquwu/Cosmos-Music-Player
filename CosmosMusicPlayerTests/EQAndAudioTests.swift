//
//  EQAndAudioTests.swift
//  CosmosMusicPlayerTests
//
//  Covers:
//  - Global Gain persistence & application without an EQ preset (#131 & #137)
//  - Reverb mix clamping & format compatibility
//  - Per-device EQ output matching priority
//  - PlaybackSpeed normalization, persistence, and format support
//

import AVFoundation
import XCTest
@testable import Cosmos_Music_Player

final class EQAndAudioTests: XCTestCase {

    // MARK: - Global Gain (#131 & #137)

    @MainActor
    func testGlobalGainPreservedWhenEnabledWithoutPreset() async throws {
        let eq = EQManager.shared
        let originalEnabled = eq.isEnabled
        let originalPreset = eq.currentPreset
        let originalGain = eq.globalGain
        let originalAutoSwitch = eq.autoSwitchByDevice

        let testEngine = AVAudioEngine()
        eq.setAudioEngine(testEngine)

        defer {
            eq.autoSwitchByDevice = originalAutoSwitch
            eq.isEnabled = originalEnabled
            eq.currentPreset = originalPreset
            eq.globalGain = originalGain
            eq.setAudioEngine(nil)
        }

        eq.autoSwitchByDevice = false
        let node = eq.currentEQNode
        XCTAssertNotNil(node, "EQ node should be available for testing")

        // Enable EQ with NO preset selected and apply a non-zero global gain
        eq.currentPreset = nil
        eq.isEnabled = true
        eq.globalGain = -6.5

        XCTAssertEqual(node?.globalGain ?? 0, -6.5, accuracy: 0.01,
                       "Global gain must stay applied when EQ is enabled without a preset (#131/#137)")
        for band in node?.bands ?? [] {
            XCTAssertTrue(band.bypass, "Bands should remain bypassed when no EQ preset is selected")
        }

        // Disabling EQ zeroes hardware gain while retaining the stored globalGain value
        eq.isEnabled = false
        XCTAssertEqual(node?.globalGain ?? -99, 0.0, accuracy: 0.01,
                       "Disabling EQ should zero hardware globalGain")
        XCTAssertEqual(eq.globalGain, -6.5, accuracy: 0.01,
                       "Disabling EQ should not wipe the user's saved globalGain value")

        // Changing globalGain while EQ is disabled must not leak non-zero gain to the node
        eq.globalGain = -4.0
        XCTAssertEqual(node?.globalGain ?? -99, 0.0, accuracy: 0.01,
                       "Updating globalGain while EQ is disabled must keep eqNode.globalGain at 0 dB")

        // Re-enabling EQ without a preset must immediately restore the saved globalGain
        eq.isEnabled = true
        XCTAssertEqual(node?.globalGain ?? 0, -4.0, accuracy: 0.01,
                       "Re-enabling EQ without a preset must restore globalGain")
    }

    // MARK: - Reverb & Per-Device EQ Matching

    func testReverbWetDryMixClamping() {
        XCTAssertEqual(EQManager.clampedWetDryMix(-20), 0, accuracy: 0.001)
        XCTAssertEqual(EQManager.clampedWetDryMix(150), 100, accuracy: 0.001)
        XCTAssertEqual(EQManager.clampedWetDryMix(42.5), 42.5, accuracy: 0.001)
        XCTAssertEqual(EQManager.clampedWetDryMix(.nan), ReverbPreset.defaultWetDryMix, accuracy: 0.001)
    }

    func testReverbFormatSupport() throws {
        let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let mono = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let surroundLayout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A))
        let surround = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: surroundLayout)

        XCTAssertTrue(EQManager.formatSupportsReverb(nil))
        XCTAssertTrue(EQManager.formatSupportsReverb(stereo))
        XCTAssertTrue(EQManager.formatSupportsReverb(mono))
        XCTAssertFalse(EQManager.formatSupportsReverb(surround))
    }

    func testPerDeviceEQMatchingPriority() {
        let now = Int64(Date().timeIntervalSince1970)
        let genericBT = EQAudioDevice(
            id: 1,
            deviceKey: EQAudioDevice.makeDeviceKey(matchScope: .portType, portKind: .bluetoothA2DP, name: "Bluetooth"),
            name: "Bluetooth",
            portKind: .bluetoothA2DP,
            matchScope: .portType,
            portUID: nil,
            isCustom: false,
            lastConnectedAt: nil,
            createdAt: now,
            updatedAt: now
        )
        let airPods = EQAudioDevice(
            id: 2,
            deviceKey: EQAudioDevice.makeDeviceKey(matchScope: .specificDevice, portKind: .bluetoothA2DP, name: "AirPods Pro"),
            name: "AirPods Pro",
            portKind: .bluetoothA2DP,
            matchScope: .specificDevice,
            portUID: "bt-airpods-uid",
            isCustom: false,
            lastConnectedAt: now,
            createdAt: now,
            updatedAt: now
        )

        let genericProfile = EQDeviceProfile(
            id: 10, deviceId: 1, isEnabled: true, eqEnabled: true,
            presetId: 100, globalGain: -1.0, createdAt: now, updatedAt: now
        )
        let airPodsProfile = EQDeviceProfile(
            id: 11, deviceId: 2, isEnabled: true, eqEnabled: true,
            presetId: 200, globalGain: -3.0, createdAt: now, updatedAt: now
        )

        let connectedAirPods = ConnectedAudioOutput(
            uid: "bt-airpods-uid",
            name: "AirPods Pro",
            portKind: .bluetoothA2DP,
            rawPortType: AVAudioSession.Port.bluetoothA2DP.rawValue
        )

        // Specific device beats generic port-kind category
        let exactMatch = EQManager.matchDeviceAndProfile(
            for: connectedAirPods,
            devices: [genericBT, airPods],
            profiles: [genericProfile, airPodsProfile]
        )
        XCTAssertEqual(exactMatch?.0.id, 2)
        XCTAssertEqual(exactMatch?.1.presetId, 200)

        // When specific profile is disabled, falls back to generic port-kind category
        var disabledAirPodsProfile = airPodsProfile
        disabledAirPodsProfile.isEnabled = false
        let fallbackMatch = EQManager.matchDeviceAndProfile(
            for: connectedAirPods,
            devices: [genericBT, airPods],
            profiles: [genericProfile, disabledAirPodsProfile]
        )
        XCTAssertEqual(fallbackMatch?.0.id, 1)
        XCTAssertEqual(fallbackMatch?.1.presetId, 100)

        // Unmatched port kind returns nil
        let speaker = ConnectedAudioOutput(
            uid: "speaker",
            name: "Speaker",
            portKind: .builtInSpeaker,
            rawPortType: AVAudioSession.Port.builtInSpeaker.rawValue
        )
        XCTAssertNil(EQManager.matchDeviceAndProfile(
            for: speaker,
            devices: [genericBT, airPods],
            profiles: [genericProfile, airPodsProfile]
        ))
    }

    // MARK: - Playback Speed

    func testPlaybackSpeedNormalizationAndPersistence() throws {
        let original = PlaybackSpeed.saved
        defer { PlaybackSpeed.save(original) }

        XCTAssertEqual(PlaybackSpeed.normalized(0.1), 0.5, accuracy: 0.0001)
        XCTAssertEqual(PlaybackSpeed.normalized(4.0), 2.0, accuracy: 0.0001)
        XCTAssertEqual(PlaybackSpeed.normalized(1.25000000002), 1.25, accuracy: 0.0001)
        XCTAssertEqual(PlaybackSpeed.normalized(.nan), 1.0, accuracy: 0.0001)
        XCTAssertTrue(PlaybackSpeed.isNormal(1.0))
        XCTAssertFalse(PlaybackSpeed.isNormal(1.25))

        PlaybackSpeed.save(1.5)
        XCTAssertEqual(PlaybackSpeed.saved, 1.5, accuracy: 0.0001)
        PlaybackSpeed.save(1.0)
        XCTAssertEqual(PlaybackSpeed.saved, 1.0, accuracy: 0.0001)
        XCTAssertNil(UserDefaults.standard.object(forKey: PlaybackSpeed.storageKey))

        let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let surroundLayout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A))
        let surround = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: surroundLayout)
        XCTAssertTrue(PlaybackSpeed.timePitchSupports(stereo))
        XCTAssertFalse(PlaybackSpeed.timePitchSupports(surround))
    }
}
