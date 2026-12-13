//
//  PlaybackClockAndSafetyTests.swift
//  CosmosMusicPlayerTests
//
//  Covers:
//  - PlaybackAnchor & PlaybackProgress (speed scaling, outputDelay clamping, pause/seek re-anchoring)
//  - ObjCExceptionCatcher (catching NSException + idempotent audio output connect guard)
//  - AudioAnalyzer.excerpt(of:) safety on corrupt/truncated files (no crash/NSException)
//  - MixStore.isEnabled gating CosmosSiriActions
//

import Foundation
import QuartzCore
import XCTest
@testable import Cosmos_Music_Player

final class PlaybackClockAndSafetyTests: XCTestCase {

    // MARK: - PlaybackAnchor & PlaybackProgress

    func testPlaybackAnchorMediaTimeAndHeardTime() {
        let anchor = PlaybackAnchor(mediaTime: 10.0, hostTime: 100.0, rate: 1.5, floorTime: 10.0)

        // 2 seconds of wall clock at 1.5x = +3.0 seconds of song time
        XCTAssertEqual(anchor.mediaTime(at: 102.0), 13.0, accuracy: 0.0001)
        // Before hostTime clamps delta to 0
        XCTAssertEqual(anchor.mediaTime(at: 99.0), 10.0, accuracy: 0.0001)

        // Output delay of 0.2s wall clock at 1.5x = 0.3s behind render position
        XCTAssertEqual(anchor.heardTime(at: 102.0, outputDelay: 0.2), 12.7, accuracy: 0.0001)

        // Immediately after discontinuity (host = 100.05), heardTime must not dip below floorTime
        XCTAssertEqual(anchor.heardTime(at: 100.05, outputDelay: 0.5), 10.0, accuracy: 0.0001)

        // Paused anchor stays frozen regardless of hostTime or outputDelay
        let paused = PlaybackAnchor(mediaTime: 42.0, hostTime: 100.0, rate: 0.0, floorTime: 42.0)
        XCTAssertEqual(paused.mediaTime(at: 150.0), 42.0, accuracy: 0.0001)
        XCTAssertEqual(paused.heardTime(at: 150.0, outputDelay: 0.5), 42.0, accuracy: 0.0001)
    }

    @MainActor
    func testPlaybackProgressSpeedRePinsWithoutJumping() async throws {
        let progress = PlaybackProgress()
        progress.playbackTime = 20.0
        progress.setPlaying(true)
        XCTAssertEqual(progress.anchor.rate, 1.0, accuracy: 0.0001)

        try await Task.sleep(nanoseconds: 80_000_000)
        let beforeSwitch = progress.anchor.mediaTime(at: CACurrentMediaTime())
        progress.setSpeed(1.5)
        let afterSwitch = progress.anchor.mediaTime(at: CACurrentMediaTime())

        XCTAssertEqual(progress.speed, 1.5, accuracy: 0.0001)
        XCTAssertEqual(progress.anchor.rate, 1.5, accuracy: 0.0001)
        XCTAssertEqual(afterSwitch, beforeSwitch, accuracy: 0.05,
                       "Changing playback speed while playing should re-pin smoothly without jumping")

        // Non-positive speeds are ignored
        progress.setSpeed(0)
        progress.setSpeed(-1)
        XCTAssertEqual(progress.speed, 1.5, accuracy: 0.0001)

        // Pausing freezes the anchor at >= beforeSwitch with rate 0
        progress.setPlaying(false)
        XCTAssertEqual(progress.anchor.rate, 0.0, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(progress.anchor.mediaTime, beforeSwitch - 0.01)

        // Seeking while paused updates anchor immediately
        progress.playbackTime = 95.0
        XCTAssertEqual(progress.anchor.mediaTime, 95.0, accuracy: 0.0001)
        XCTAssertEqual(progress.anchor.floorTime, 95.0, accuracy: 0.0001)
    }

    // MARK: - ObjCExceptionCatcher

    func testObjCExceptionCatcherHandlesCleanAndThrowingBlocks() throws {
        try ObjCExceptionCatcher.tryCatch {
            _ = 1 + 1
        }

        XCTAssertThrowsError(try ObjCExceptionCatcher.tryCatch {
            NSException(name: .genericException, reason: "Simulated audio failure", userInfo: nil).raise()
        }) { error in
            XCTAssertTrue(error.localizedDescription.contains("Simulated audio failure"))
        }
    }

    func testInstallAudioEngineOutputConnectGuardIsIdempotent() {
        ObjCExceptionCatcher.installAudioEngineOutputConnectGuard()
        ObjCExceptionCatcher.installAudioEngineOutputConnectGuard()
    }

    // MARK: - AudioAnalyzer Corrupt File Safety

    func testAudioAnalyzerReturnsNilSafelyOnCorruptFiles() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("CosmosCorruptAudio_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let badMP3 = tempDir.appendingPathComponent("truncated.mp3")
        let badFLAC = tempDir.appendingPathComponent("garbage.flac")
        try Data("ID3\u{03}\u{00}not-a-real-mp3".utf8).write(to: badMP3)
        try Data("fLaC\u{00}\u{00}\u{00}corrupt".utf8).write(to: badFLAC)

        XCTAssertNil(AudioAnalyzer.excerpt(of: badMP3))
        XCTAssertNil(AudioAnalyzer.excerpt(of: badFLAC))
    }

    // MARK: - Mixes Toggle & Siri Gating

    @MainActor
    func testMixesDisabledGatesSiriActions() async {
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: MixStore.mixesEnabledKey)
        defer {
            if let original {
                defaults.set(original, forKey: MixStore.mixesEnabledKey)
            } else {
                defaults.removeObject(forKey: MixStore.mixesEnabledKey)
            }
        }

        defaults.set(false, forKey: MixStore.mixesEnabledKey)
        XCTAssertFalse(MixStore.isEnabled)
        XCTAssertTrue(CosmosSiriActions.allMixes().isEmpty)
        let loaded = await CosmosSiriActions.ensureMixesLoaded(timeout: 0.5)
        XCTAssertFalse(loaded)
    }
}
