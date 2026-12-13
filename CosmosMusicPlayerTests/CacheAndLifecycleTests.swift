//
//  CacheAndLifecycleTests.swift
//  CosmosMusicPlayerTests
//
//  Covers:
//  - CacheManager size measurement, granular clear, and safety for user files (#133)
//  - HaloActivity background/active lifecycle tracking (#124)
//

import UIKit
import XCTest
@testable import Cosmos_Music_Player

final class CacheAndLifecycleTests: XCTestCase {

    private var sentinelURLs: [URL] = []

    override func tearDown() {
        let fm = FileManager.default
        for url in sentinelURLs {
            try? fm.removeItem(at: url)
        }
        sentinelURLs.removeAll()
        super.tearDown()
    }

    // MARK: - Storage & Cache Management (#133)

    func testCacheManagerMeasuresAndClearsSafelyWithoutTouchingUserFiles() async throws {
        let fm = FileManager.default
        let docs = try XCTUnwrap(fm.urls(for: .documentDirectory, in: .userDomainMask).first)
        let caches = try XCTUnwrap(fm.urls(for: .cachesDirectory, in: .userDomainMask).first)

        // Create a sentinel user audio file that must NEVER be deleted by cache clearing
        let userAudio = docs.appendingPathComponent("UnitTestUserSong_\(UUID().uuidString).flac")
        sentinelURLs.append(userAudio)
        try Data(repeating: 0xAB, count: 4096).write(to: userAudio)

        // Write synthetic cache files in each category
        let artworkDir = docs.appendingPathComponent("ArtworkCache", isDirectory: true)
        let artistPhotosDir = caches.appendingPathComponent("ArtistPhotos", isDirectory: true)
        let metadataDir = docs.appendingPathComponent("HybridMusicCache", isDirectory: true)
        let lyricsDir = docs.appendingPathComponent("lyrics-cache", isDirectory: true)
        let exportTempDir = fm.temporaryDirectory.appendingPathComponent("PlaylistExport", isDirectory: true)

        for dir in [artworkDir, artistPhotosDir, metadataDir, lyricsDir, exportTempDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let payload = Data(repeating: 0x42, count: 2048)
        let artworkFile = artworkDir.appendingPathComponent("unit_art.jpg")
        let photoFile = artistPhotosDir.appendingPathComponent("unit_artist.jpg")
        let metaFile = metadataDir.appendingPathComponent("unit_meta.json")
        let lyricsFile = lyricsDir.appendingPathComponent("unit_lyrics.json")
        let exportFile = exportTempDir.appendingPathComponent("unit_export.m3u8")

        try payload.write(to: artworkFile)
        try payload.write(to: photoFile)
        try payload.write(to: metaFile)
        try payload.write(to: lyricsFile)
        try payload.write(to: exportFile)

        let before = await CacheManager.measureStorage()
        XCTAssertGreaterThanOrEqual(before.artworkBytes, 2048)
        XCTAssertGreaterThanOrEqual(before.artistPhotosBytes, 2048)
        XCTAssertGreaterThanOrEqual(before.artistMetadataBytes, 2048)
        XCTAssertGreaterThanOrEqual(before.lyricsBytes, 2048)
        XCTAssertGreaterThanOrEqual(before.networkAndTempBytes, 2048)
        XCTAssertGreaterThanOrEqual(before.totalBytes, 5 * 2048)

        // Granular clear: artwork only
        await CacheManager.clear(.artwork)
        XCTAssertFalse(fm.fileExists(atPath: artworkFile.path))
        XCTAssertTrue(fm.fileExists(atPath: metaFile.path), "Clearing artwork must not clear artist metadata")
        XCTAssertTrue(fm.fileExists(atPath: userAudio.path), "Clearing artwork must never touch user audio files")

        // Clear all caches
        await CacheManager.clearAll()
        XCTAssertFalse(fm.fileExists(atPath: photoFile.path))
        XCTAssertFalse(fm.fileExists(atPath: metaFile.path))
        XCTAssertFalse(fm.fileExists(atPath: lyricsFile.path))
        XCTAssertFalse(fm.fileExists(atPath: exportFile.path))

        // User audio file MUST still be intact
        XCTAssertTrue(fm.fileExists(atPath: userAudio.path),
                      "CacheManager.clearAll() must NEVER touch user audio files")
        XCTAssertEqual(try Data(contentsOf: userAudio).count, 4096)
    }

    // MARK: - Background Animation Lifecycle (#124)

    @MainActor
    func testHaloActivityPausesOnResignAndBackgroundAndResumesOnActive() async throws {
        let activity = HaloActivity.shared

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(activity.isAppActive)

        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(activity.isAppActive,
                       "HaloActivity must mark app inactive on willResignActive to stop background CPU usage (#124)")

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(activity.isAppActive)

        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(activity.isAppActive,
                      "HaloActivity must resume on didBecomeActive")
    }
}
