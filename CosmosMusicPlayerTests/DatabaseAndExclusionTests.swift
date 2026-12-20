//
//  DatabaseAndExclusionTests.swift
//  CosmosMusicPlayerTests
//
//  Covers:
//  - DatabaseManager.playlistSlug, canonicalPath, favorites CRUD
//  - DatabaseManager.migrateTrackStableIdAndPath preserving Favorites & Playlists
//  - DeleteSettings excluded tracks & HomeSectionItem forward compatibility
//  - EQSettings legacy decoding, ReverbPreset Codable round-trip, EQAudioDevice.normalizedName
//

import XCTest
@testable import Cosmos_Music_Player

final class DatabaseAndExclusionTests: XCTestCase {

    private var createdTrackStableIds: [String] = []
    private var createdPlaylistIds: [Int64] = []
    private var excludedTrackIds: [String] = []

    override func tearDown() async throws {
        let db = DatabaseManager.shared
        for playlistId in createdPlaylistIds {
            try? db.deletePlaylist(playlistId: playlistId)
        }
        createdPlaylistIds.removeAll()

        for stableId in createdTrackStableIds {
            try? db.removeFromFavorites(trackStableId: stableId)
            try? await db.deleteTrack(byStableId: stableId)
        }
        createdTrackStableIds.removeAll()

        for excludedId in excludedTrackIds {
            DeleteSettings.removeExcludedTrack(excludedId)
        }
        excludedTrackIds.removeAll()

        try await super.tearDown()
    }

    // MARK: - Slugs & Canonical Paths

    func testPlaylistSlugAndCanonicalPath() {
        XCTAssertEqual(DatabaseManager.playlistSlug(for: "My Chill Mix"), "my-chill-mix")
        XCTAssertEqual(DatabaseManager.playlistSlug(for: "AC/DC Hits"), "ac-dc-hits",
                       "Path separators in playlist titles must be sanitized so iCloud JSON filenames stay valid")
        XCTAssertFalse(DatabaseManager.playlistSlug(for: "日本語プレイリスト").isEmpty)

        XCTAssertEqual(
            DatabaseManager.canonicalPath("/private/var/mobile/Documents/song.flac"),
            DatabaseManager.canonicalPath("/var/mobile/Documents/song.flac")
        )
    }

    // MARK: - Track Migration (Inbox -> Documents) Preserves Favorites & Playlists

    func testMigrateTrackStableIdAndPathPreservesFavoritesAndPlaylists() throws {
        let db = DatabaseManager.shared
        let oldId = "unittest_old_\(UUID().uuidString)"
        let newId = "unittest_new_\(UUID().uuidString)"
        createdTrackStableIds.append(contentsOf: [oldId, newId])

        let track = Track(
            id: nil,
            stableId: oldId,
            albumId: nil,
            artistId: nil,
            title: "Migrated Song",
            trackNo: 1,
            discNo: 1,
            durationMs: 180_000,
            sampleRate: 44_100,
            bitDepth: 16,
            channels: 2,
            path: "/Documents/Inbox/Migrated.flac",
            fileSize: 1024
        )
        try db.upsertTrack(track)

        try db.addToFavorites(trackStableId: oldId)
        let playlist = try db.createPlaylist(title: "Migration Test \(UUID().uuidString.prefix(6))")
        let playlistId = try XCTUnwrap(playlist.id)
        createdPlaylistIds.append(playlistId)
        try db.addToPlaylist(playlistId: playlistId, trackStableId: oldId)

        // Perform migration (what Inbox -> Documents relocation runs)
        try db.migrateTrackStableIdAndPath(
            oldStableId: oldId,
            newStableId: newId,
            newPath: "/Documents/Migrated.flac"
        )

        // Track row updated
        let migratedTrack = try db.getTrack(byStableId: newId)
        XCTAssertNotNil(migratedTrack)
        XCTAssertEqual(migratedTrack?.path, "/Documents/Migrated.flac")

        // Favorite preserved under newStableId
        XCTAssertTrue(try db.isFavorite(trackStableId: newId))
        XCTAssertFalse(try db.isFavorite(trackStableId: oldId))

        // Playlist item preserved under newStableId
        let items = try db.getPlaylistItems(playlistId: playlistId)
        XCTAssertEqual(items.map(\.trackStableId), [newId])
    }

    func testMigrateTrackStableIdMergesPlaylistWithoutDuplicates() throws {
        let db = DatabaseManager.shared
        let oldId = "unittest_dup_old_\(UUID().uuidString)"
        let newId = "unittest_dup_new_\(UUID().uuidString)"
        createdTrackStableIds.append(contentsOf: [oldId, newId])

        let oldTrack = Track(
            id: nil,
            stableId: oldId,
            albumId: nil,
            artistId: nil,
            title: "Duplicate Song",
            trackNo: 1,
            discNo: 1,
            durationMs: 180_000,
            sampleRate: 44_100,
            bitDepth: 16,
            channels: 2,
            path: "/Documents/Inbox/Duplicate_\(oldId).flac",
            fileSize: 2048
        )
        let newTrack = Track(
            id: nil,
            stableId: newId,
            albumId: nil,
            artistId: nil,
            title: "Duplicate Song",
            trackNo: 1,
            discNo: 1,
            durationMs: 180_000,
            sampleRate: 44_100,
            bitDepth: 16,
            channels: 2,
            path: "/Documents/Duplicate_\(newId).flac",
            fileSize: 2048
        )
        try db.upsertTrack(oldTrack)
        try db.upsertTrack(newTrack)

        let playlist = try db.createPlaylist(title: "Dup Migration Test \(UUID().uuidString.prefix(6))")
        let playlistId = try XCTUnwrap(playlist.id)
        createdPlaylistIds.append(playlistId)

        try db.addToPlaylist(playlistId: playlistId, trackStableId: oldId)
        try db.addToPlaylist(playlistId: playlistId, trackStableId: newId)

        try db.migrateTrackStableIdAndPath(
            oldStableId: oldId,
            newStableId: newId,
            newPath: "/Documents/Duplicate_\(newId).flac"
        )

        let items = try db.getPlaylistItems(playlistId: playlistId)
        XCTAssertEqual(
            items.map(\.trackStableId),
            [newId],
            "Merging old and new stable IDs must not leave duplicate playlist_item rows"
        )
    }

    func testUpsertTrackPathDuplicateMergesPlaylistWithoutDuplicates() throws {
        let db = DatabaseManager.shared
        let uniqueSuffix = UUID().uuidString
        let oldId = "unittest_upsert_old_\(uniqueSuffix)"
        let newId = "unittest_upsert_new_\(uniqueSuffix)"
        createdTrackStableIds.append(contentsOf: [oldId, newId])

        let oldTrack = Track(
            id: nil,
            stableId: oldId,
            albumId: nil,
            artistId: nil,
            title: "Same Path Song",
            trackNo: 1,
            discNo: 1,
            durationMs: 180_000,
            sampleRate: 44_100,
            bitDepth: 16,
            channels: 2,
            path: "/private/var/mobile/Documents/SamePath_\(uniqueSuffix).flac",
            fileSize: 2048
        )
        try db.upsertTrack(oldTrack)

        let playlist = try db.createPlaylist(title: "Upsert Dup Test \(uniqueSuffix.prefix(6))")
        let playlistId = try XCTUnwrap(playlist.id)
        createdPlaylistIds.append(playlistId)

        try db.addToPlaylist(playlistId: playlistId, trackStableId: oldId)
        try db.addToPlaylist(playlistId: playlistId, trackStableId: newId)

        let newTrack = Track(
            id: nil,
            stableId: newId,
            albumId: nil,
            artistId: nil,
            title: "Same Path Song",
            trackNo: 1,
            discNo: 1,
            durationMs: 180_000,
            sampleRate: 44_100,
            bitDepth: 16,
            channels: 2,
            path: "/var/mobile/Documents/SamePath_\(uniqueSuffix).flac",
            fileSize: 2048
        )
        try db.upsertTrack(newTrack)

        let items = try db.getPlaylistItems(playlistId: playlistId)
        XCTAssertEqual(
            items.map(\.trackStableId),
            [newId],
            "Upserting a canonical-path duplicate must not leave duplicate playlist_item rows"
        )
    }

    // MARK: - Favorites CRUD

    func testFavoritesAddRemoveAndBatchInsert() throws {
        let db = DatabaseManager.shared
        let idA = "unittest_fav_a_\(UUID().uuidString)"
        let idB = "unittest_fav_b_\(UUID().uuidString)"
        createdTrackStableIds.append(contentsOf: [idA, idB])

        XCTAssertFalse(try db.isFavorite(trackStableId: idA))
        try db.addToFavorites(trackStableIds: [idA, idB])
        XCTAssertTrue(try db.isFavorite(trackStableId: idA))
        XCTAssertTrue(try db.isFavorite(trackStableId: idB))

        try db.removeFromFavorites(trackStableId: idA)
        XCTAssertFalse(try db.isFavorite(trackStableId: idA))
        XCTAssertTrue(try db.isFavorite(trackStableId: idB))
    }

    // MARK: - Excluded Tracks

    func testExcludedTracksAddQueryAndRemove() {
        let stableId = "unittest_excluded_\(UUID().uuidString)"
        excludedTrackIds.append(stableId)

        XCTAssertFalse(DeleteSettings.isTrackExcluded(stableId))
        DeleteSettings.addExcludedTrack(stableId, path: "/Documents/song.mp3", modificationDate: 1_700_000_000)
        XCTAssertTrue(DeleteSettings.isTrackExcluded(stableId))

        let details = DeleteSettings.excludedTrackDetails(stableId)
        XCTAssertEqual(details?.path, "/Documents/song.mp3")
        XCTAssertEqual(details?.modificationDate, 1_700_000_000)

        DeleteSettings.removeExcludedTrack(stableId)
        XCTAssertFalse(DeleteSettings.isTrackExcluded(stableId))
    }

    // MARK: - Models & Legacy Decoding

    func testReverbPresetCodableAndEQDeviceNormalization() throws {
        for preset in ReverbPreset.allCases {
            let encoded = try JSONEncoder().encode(preset)
            let decoded = try JSONDecoder().decode(ReverbPreset.self, from: encoded)
            XCTAssertEqual(decoded, preset)
        }

        XCTAssertEqual(
            EQAudioDevice.normalizedName("  Café   AirPods  "),
            EQAudioDevice.normalizedName("cafe airpods")
        )
    }

    func testLegacyEQSettingsDecodesSafelyWithDefaults() throws {
        let legacyJSON = """
        {
            "is_enabled": true,
            "active_preset_id": null,
            "global_gain": -4.5,
            "updated_at": 1700000000
        }
        """
        let decoded = try JSONDecoder().decode(EQSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.isEnabled)
        XCTAssertNil(decoded.activePresetId)
        XCTAssertEqual(decoded.globalGain, -4.5, accuracy: 0.001)
        XCTAssertFalse(decoded.reverbEnabled)
        XCTAssertFalse(decoded.autoSwitchByDevice)
        XCTAssertEqual(decoded.reverbPreset, .defaultPreset)
    }

    func testHomeSectionsDecodingPreservesOrderAndAppendsMissingSections() throws {
        let partialJSON = """
        {
            "homeSections": [
                {"id": "playlists", "isVisible": true},
                {"id": "likedSongs", "isVisible": false}
            ]
        }
        """
        let decoded = try JSONDecoder().decode(DeleteSettings.self, from: Data(partialJSON.utf8))
        XCTAssertEqual(decoded.homeSections.prefix(2).map(\.id), [.playlists, .likedSongs])
        XCTAssertEqual(decoded.homeSections[0].isVisible, true)
        XCTAssertEqual(decoded.homeSections[1].isVisible, false)
        XCTAssertEqual(decoded.homeSections.count, HomeSectionItem.defaultSections.count)
    }
}
