//
//  HistoryArtworkAndRemovalGuardTests.swift
//  CosmosMusicPlayerTests
//
//  Covers:
//  - ListeningHistory Recently Played playlist/album context tracking and deduplication
//  - ArtworkManager ImageIO downsampling bounds, aspect ratio, and corrupt-data safety
//  - RemovalConfirmationGuard transient absence withholding, grace confirmation,
//    forgetAbsences reset, and reappearance backoff
//

import UIKit
import XCTest
@testable import Cosmos_Music_Player

final class HistoryArtworkAndRemovalGuardTests: XCTestCase {

    private let historyKeys = [
        "cosmos.recentlyPlayedTrackIds",
        "cosmos.recentSources",
        "cosmos.recentlyPlayedItems"
    ]
    private let removalGuardKeys = [
        "LibraryPendingTrackRemovals",
        "LibraryPendingRemovalLastReappearance",
        "LibraryPendingMassRemoval"
    ]

    private var savedDefaults: [String: Any] = [:]
    private var tempURLs: [URL] = []

    override func setUp() {
        super.setUp()
        savedDefaults = [:]
        for key in historyKeys + removalGuardKeys {
            if let value = UserDefaults.standard.object(forKey: key) {
                savedDefaults[key] = value
            }
        }
    }

    override func tearDown() {
        let fm = FileManager.default
        for url in tempURLs {
            try? fm.removeItem(at: url)
        }
        tempURLs.removeAll()

        for key in historyKeys + removalGuardKeys {
            if let value = savedDefaults[key] {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        savedDefaults.removeAll()
        super.tearDown()
    }

    private func makeTrack(stableId: String, albumId: Int64?, path: String) -> Track {
        Track(
            id: nil,
            stableId: stableId,
            albumId: albumId,
            artistId: nil,
            title: "Song \(stableId)",
            trackNo: 1,
            discNo: 1,
            durationMs: 180_000,
            sampleRate: 44_100,
            bitDepth: 16,
            channels: 2,
            path: path,
            fileSize: 2048
        )
    }

    // MARK: - ListeningHistory (Recently Played Context Tracking)

    @MainActor
    func testListeningHistoryPlaylistContextPreventsAlbumFlooding() {
        let history = ListeningHistory.shared
        history.clear()

        let t1 = makeTrack(stableId: "hist-1", albumId: 101, path: "/tmp/h1.flac")
        let t2 = makeTrack(stableId: "hist-2", albumId: 102, path: "/tmp/h2.flac")
        let t3 = makeTrack(stableId: "hist-3", albumId: 103, path: "/tmp/h3.flac")
        let outsideTrack = makeTrack(stableId: "hist-4", albumId: 200, path: "/tmp/h4.flac")

        // Playing tracks from a playlist must keep the playlist in Recently Played
        // instead of flooding it with each track's individual album.
        history.recordPlayContext(.playlist(id: 42), tracks: [t1, t2, t3])
        history.record(t1)
        history.record(t2)
        history.record(t3)

        XCTAssertEqual(history.recentPlayedItems, [.playlist(id: 42)])
        XCTAssertEqual(history.recentTrackIds, ["hist-3", "hist-2", "hist-1"])

        // Playing a track outside that playlist exits the playlist context and records its album.
        history.record(outsideTrack)
        XCTAssertEqual(history.recentPlayedItems, [.album(id: 200), .playlist(id: 42)])
        XCTAssertEqual(history.recentTrackIds.first, "hist-4")

        history.clear()
        XCTAssertTrue(history.recentPlayedItems.isEmpty)
        XCTAssertTrue(history.recentTrackIds.isEmpty)
        XCTAssertTrue(history.recentSources.isEmpty)
    }

    @MainActor
    func testListeningHistoryDeduplicatesAndOrdersRecentsNewestFirst() {
        let history = ListeningHistory.shared
        history.clear()

        let album1Track = makeTrack(stableId: "dedup-1", albumId: 1, path: "/tmp/d1.flac")
        let album2Track = makeTrack(stableId: "dedup-2", albumId: 2, path: "/tmp/d2.flac")
        let playlistTrack = makeTrack(stableId: "dedup-3", albumId: 3, path: "/tmp/d3.flac")

        history.record(album1Track)
        history.record(album2Track)
        history.recordPlayContext(.playlist(id: 9), tracks: [playlistTrack])
        history.record(playlistTrack)

        // Replaying album 1 moves it back to index 0 without duplicating it.
        history.record(album1Track)
        XCTAssertEqual(history.recentPlayedItems, [.album(id: 1), .playlist(id: 9), .album(id: 2)])

        // Sources also deduplicate and keep newest first.
        history.recordSource(.allSongs)
        history.recordSource(.likedSongs)
        history.recordSource(.album(id: 1))
        history.recordSource(.allSongs)
        XCTAssertEqual(history.recentSources, [.allSongs, .album(id: 1), .likedSongs])

        history.clear()
    }

    // MARK: - ArtworkManager ImageIO Downsampling

    func testArtworkDownsampledImageCapsLargeImagePreservingAspectRatio() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1600, height: 800), format: format)
        let largeImage = renderer.image { ctx in
            UIColor.systemPurple.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1600, height: 800))
        }
        let pngData = try XCTUnwrap(largeImage.pngData())

        let downsampled = try XCTUnwrap(ArtworkManager.downsampledImage(from: pngData, maxPixelSize: 400))
        let pixelWidth = downsampled.size.width * downsampled.scale
        let pixelHeight = downsampled.size.height * downsampled.scale

        XCTAssertEqual(pixelWidth, 400, accuracy: 1.0)
        XCTAssertEqual(pixelHeight, 200, accuracy: 1.0)
    }

    func testArtworkDownsampledImageReturnsNilForCorruptAndEmptyData() {
        XCTAssertNil(ArtworkManager.downsampledImage(from: Data(), maxPixelSize: 512))
        XCTAssertNil(ArtworkManager.downsampledImage(from: Data("not an image".utf8), maxPixelSize: 512))

        // Truncated PNG signature must not crash ImageIO or return garbage
        let truncatedPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00])
        XCTAssertNil(ArtworkManager.downsampledImage(from: truncatedPNG, maxPixelSize: 512))
    }

    // MARK: - RemovalConfirmationGuard (iCloud Deletion Safety)

    private struct GuardPendingFixture: Codable {
        var path: String
        var firstObservedAt: Date
        var lastObservedAt: Date?
    }

    private func resetRemovalGuardDefaults() {
        for key in removalGuardKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    func testRemovalConfirmationGuardWithholdsSingleTransientAbsence() {
        resetRemovalGuardDefaults()

        let missingPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing_\(UUID().uuidString).flac").path
        let track = makeTrack(stableId: "guard-transient-\(UUID().uuidString)", albumId: nil, path: missingPath)

        // First observation must always be withheld
        let firstPass = FileCleanupManager.confirmedAbsences(among: [track])
        XCTAssertTrue(firstPass.isEmpty, "A single transient absence must never confirm deletion")

        // Immediate second observation within the 15-minute grace period is also withheld
        let immediateSecondPass = FileCleanupManager.confirmedAbsences(among: [track])
        XCTAssertTrue(immediateSecondPass.isEmpty, "Immediate re-check before grace period must stay withheld")

        FileCleanupManager.forgetAbsences([track.stableId])
    }

    @MainActor
    func testRemovalConfirmationGuardConfirmsAfterGraceAndForgetsCleanly() throws {
        resetRemovalGuardDefaults()

        let missingPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("confirmed_\(UUID().uuidString).flac").path
        let track = makeTrack(stableId: "guard-confirm-\(UUID().uuidString)", albumId: nil, path: missingPath)

        // Seed an observation older than the confirmation grace window
        let pastDate = Date().addingTimeInterval(-(FileCleanupManager.removalConfirmationGrace + 60))
        let seeded: [String: GuardPendingFixture] = [
            track.stableId: GuardPendingFixture(path: missingPath, firstObservedAt: pastDate, lastObservedAt: pastDate)
        ]
        UserDefaults.standard.set(try JSONEncoder().encode(seeded), forKey: "LibraryPendingTrackRemovals")

        let confirmed = FileCleanupManager.confirmedAbsences(among: [track])
        XCTAssertEqual(confirmed, [track.stableId], "Absence sustained past grace period should confirm")

        // Forgetting the observation resets the guard so the next pass must wait a full grace period again
        FileCleanupManager.forgetAbsences([track.stableId])
        let afterForget = FileCleanupManager.confirmedAbsences(among: [track])
        XCTAssertTrue(afterForget.isEmpty, "After forgetAbsences, a fresh absence must not confirm immediately")

        FileCleanupManager.forgetAbsences([track.stableId])
    }

    @MainActor
    func testRemovalConfirmationGuardBacksOffWhenMissingFileReappears() throws {
        resetRemovalGuardDefaults()

        let fm = FileManager.default
        let missingPath = fm.temporaryDirectory
            .appendingPathComponent("still_missing_\(UUID().uuidString).flac").path
        let reappearedURL = fm.temporaryDirectory
            .appendingPathComponent("reappeared_\(UUID().uuidString).flac")
        tempURLs.append(reappearedURL)
        try Data([0x01, 0x02, 0x03]).write(to: reappearedURL)

        let stillMissingTrack = makeTrack(stableId: "guard-missing-\(UUID().uuidString)", albumId: nil, path: missingPath)
        let reappearedId = "guard-reappeared-\(UUID().uuidString)"

        // Both tracks were previously recorded absent past the grace window,
        // but `reappearedURL` now exists on disk (simulating an iCloud file returning).
        let pastDate = Date().addingTimeInterval(-(FileCleanupManager.removalConfirmationGrace + 120))
        let seeded: [String: GuardPendingFixture] = [
            stillMissingTrack.stableId: GuardPendingFixture(path: missingPath, firstObservedAt: pastDate, lastObservedAt: pastDate),
            reappearedId: GuardPendingFixture(path: reappearedURL.path, firstObservedAt: pastDate, lastObservedAt: pastDate)
        ]
        UserDefaults.standard.set(try JSONEncoder().encode(seeded), forKey: "LibraryPendingTrackRemovals")

        // Even though stillMissingTrack has been absent >15 min, observing reappearedURL
        // back on disk must trigger the reappearance backoff and withhold all deletions.
        let confirmed = FileCleanupManager.confirmedAbsences(among: [stillMissingTrack])
        XCTAssertTrue(confirmed.isEmpty, "Reappearance of any pending missing file must back off deletions")

        FileCleanupManager.forgetAbsences([stillMissingTrack.stableId, reappearedId])
    }

    // MARK: - PlayerEngine Batch Queueing (#122)

    @MainActor
    func testPlayerEngineBatchInsertNextAndAddToQueuePreserveOrder() {
        let engine = PlayerEngine.shared
        let savedQueue = engine.playbackQueue
        let savedIndex = engine.currentIndex
        let savedTrack = engine.currentTrack
        let savedShuffled = engine.isShuffled
        defer {
            engine.playbackQueue = savedQueue
            engine.currentIndex = savedIndex
            engine.currentTrack = savedTrack
            engine.isShuffled = savedShuffled
        }

        let a = makeTrack(stableId: "q-a", albumId: 1, path: "/tmp/qa.flac")
        let b = makeTrack(stableId: "q-b", albumId: 1, path: "/tmp/qb.flac")
        let c = makeTrack(stableId: "q-c", albumId: 1, path: "/tmp/qc.flac")
        let next1 = makeTrack(stableId: "q-next-1", albumId: 2, path: "/tmp/qn1.flac")
        let next2 = makeTrack(stableId: "q-next-2", albumId: 2, path: "/tmp/qn2.flac")
        let tail1 = makeTrack(stableId: "q-tail-1", albumId: 3, path: "/tmp/qt1.flac")
        let tail2 = makeTrack(stableId: "q-tail-2", albumId: 3, path: "/tmp/qt2.flac")

        engine.isShuffled = false
        engine.playbackQueue = [a, b, c]
        engine.currentIndex = 0
        engine.currentTrack = a

        // Empty batches must be no-ops
        engine.insertNext([])
        engine.addToQueue([])
        XCTAssertEqual(engine.playbackQueue.map(\.stableId), ["q-a", "q-b", "q-c"])

        // Batch Play Next inserts immediately after currentIndex preserving order
        engine.insertNext([next1, next2])
        XCTAssertEqual(engine.playbackQueue.map(\.stableId), ["q-a", "q-next-1", "q-next-2", "q-b", "q-c"])

        // Batch Add to Queue appends to the end preserving order
        engine.addToQueue([tail1, tail2])
        XCTAssertEqual(
            engine.playbackQueue.map(\.stableId),
            ["q-a", "q-next-1", "q-next-2", "q-b", "q-c", "q-tail-1", "q-tail-2"]
        )
    }
}
