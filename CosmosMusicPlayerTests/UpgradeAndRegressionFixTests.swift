//
//  UpgradeAndRegressionFixTests.swift
//  CosmosMusicPlayerTests
//
//  Covers:
//  - Direct database upgrades from the last 5 releases (1.2.3, 1.2.4, 1.2.5, 1.3.0, 1.3.1 -> HEAD)
//  - App-container UUID rotation preserving track.id (Recently Added order), analysis, favorites, playlists & exclusions
//  - Legacy 1.2.3-1.2.5 flat/private-prefixed excluded track preservation across updates
//  - Issue #144: Preventing orphan-artist cascade deletion of compilation albums & offline artist avatar resolution
//  - Issue #149 / PR #151+: Startup playlist_item deduplication, position compaction & high-position reorder
//  - In-memory fallback schema completeness, AudioAnalyzer stability & TTML non-finite timestamp safety
//

import XCTest
import AVFoundation
@preconcurrency import GRDB
@testable import Cosmos_Music_Player

final class UpgradeAndRegressionFixTests: XCTestCase {

    private var tempDirectories: [URL] = []
    private var addedExclusionIds: [String] = []

    override func tearDown() {
        for id in addedExclusionIds {
            DeleteSettings.removeExcludedTrack(id)
        }
        addedExclusionIds.removeAll()

        for dir in tempDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    private func makeTempDirectory(prefix: String = "cosmos_upgrade_test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        return dir
    }

    // MARK: - 5-Version Direct Upgrade Matrix (1.2.3, 1.2.4, 1.2.5, 1.3.0, 1.3.1 -> HEAD)

    private func createLegacySnapshotDatabase(
        at url: URL,
        version: String
    ) throws {
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")

            // Exact base tables from 1.2.3 / 1.2.4 / 1.2.5 / 1.3.0
            try db.execute(sql: """
                CREATE TABLE artist (
                    id INTEGER PRIMARY KEY,
                    name TEXT NOT NULL UNIQUE
                );
                CREATE TABLE album (
                    id INTEGER PRIMARY KEY,
                    artist_id INTEGER REFERENCES artist(id) ON DELETE CASCADE,
                    title TEXT NOT NULL,
                    year INTEGER,
                    album_artist TEXT
                );
                CREATE TABLE track (
                    id INTEGER PRIMARY KEY,
                    stable_id TEXT NOT NULL,
                    album_id INTEGER REFERENCES album(id) ON DELETE SET NULL,
                    artist_id INTEGER REFERENCES artist(id) ON DELETE SET NULL,
                    title TEXT NOT NULL,
                    track_no INTEGER,
                    disc_no INTEGER,
                    duration_ms INTEGER,
                    sample_rate INTEGER,
                    bit_depth INTEGER,
                    channels INTEGER,
                    path TEXT NOT NULL,
                    file_size INTEGER,
                    replaygain_track_gain REAL,
                    replaygain_album_gain REAL,
                    replaygain_track_peak REAL,
                    replaygain_album_peak REAL,
                    has_embedded_art BOOLEAN DEFAULT 0,
                    modification_date INTEGER
                );
                CREATE TABLE track_artist (
                    track_stable_id TEXT NOT NULL,
                    artist_id INTEGER NOT NULL REFERENCES artist(id) ON DELETE CASCADE,
                    position INTEGER NOT NULL,
                    PRIMARY KEY (track_stable_id, artist_id)
                );
                CREATE TABLE album_artist_link (
                    album_id INTEGER NOT NULL REFERENCES album(id) ON DELETE CASCADE,
                    artist_id INTEGER NOT NULL REFERENCES artist(id) ON DELETE CASCADE,
                    position INTEGER NOT NULL,
                    PRIMARY KEY (album_id, artist_id)
                );
                CREATE TABLE favorite (
                    track_stable_id TEXT PRIMARY KEY
                );
                CREATE TABLE playlist (
                    id INTEGER PRIMARY KEY,
                    slug TEXT NOT NULL UNIQUE,
                    title TEXT NOT NULL,
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL,
                    last_played_at INTEGER DEFAULT 0,
                    folder_path TEXT,
                    is_folder_synced BOOLEAN DEFAULT 0,
                    last_folder_sync INTEGER,
                    custom_cover_image_path TEXT
                );
                CREATE TABLE playlist_item (
                    playlist_id INTEGER REFERENCES playlist(id) ON DELETE CASCADE,
                    position INTEGER NOT NULL,
                    track_stable_id TEXT NOT NULL,
                    PRIMARY KEY (playlist_id, position)
                );
                CREATE TABLE deleted_folder_playlist (
                    folder_path TEXT PRIMARY KEY,
                    deleted_at INTEGER NOT NULL
                );
                CREATE TABLE eq_preset (
                    id INTEGER PRIMARY KEY,
                    name TEXT NOT NULL UNIQUE,
                    is_built_in BOOLEAN DEFAULT 0,
                    is_active BOOLEAN DEFAULT 0,
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL,
                    preset_type TEXT DEFAULT 'imported'
                );
                CREATE TABLE eq_band (
                    id INTEGER PRIMARY KEY,
                    preset_id INTEGER NOT NULL REFERENCES eq_preset(id) ON DELETE CASCADE,
                    frequency REAL NOT NULL,
                    gain REAL NOT NULL,
                    bandwidth REAL DEFAULT 1.0,
                    band_index INTEGER NOT NULL
                );
                CREATE TABLE eq_settings (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    is_enabled BOOLEAN DEFAULT 0,
                    active_preset_id INTEGER REFERENCES eq_preset(id) ON DELETE SET NULL,
                    global_gain REAL DEFAULT 0.0,
                    updated_at INTEGER NOT NULL
                );
            """)

            if version == "1.3.1" {
                try db.execute(sql: """
                    ALTER TABLE track ADD COLUMN genre TEXT;
                    ALTER TABLE track ADD COLUMN bpm REAL;
                    ALTER TABLE track ADD COLUMN year INTEGER;
                    ALTER TABLE track ADD COLUMN tag_refresh_pending INTEGER NOT NULL DEFAULT 0;
                    ALTER TABLE track ADD COLUMN analyzed_energy REAL;
                    ALTER TABLE track ADD COLUMN analyzed_brightness REAL;
                    ALTER TABLE track ADD COLUMN analyzed_tempo REAL;
                    ALTER TABLE track ADD COLUMN analyzed_at INTEGER;
                    ALTER TABLE track ADD COLUMN artwork_path TEXT;
                    ALTER TABLE eq_settings ADD COLUMN reverb_enabled INTEGER NOT NULL DEFAULT 0;
                    ALTER TABLE eq_settings ADD COLUMN reverb_preset TEXT NOT NULL DEFAULT 'mediumRoom';
                    ALTER TABLE eq_settings ADD COLUMN reverb_wet_dry_mix REAL NOT NULL DEFAULT 25.0;
                    ALTER TABLE eq_settings ADD COLUMN auto_switch_by_device INTEGER NOT NULL DEFAULT 0;
                    ALTER TABLE eq_settings ADD COLUMN fallback_profile_json TEXT;
                    CREATE TABLE one_time_migration (name TEXT PRIMARY KEY);
                    INSERT INTO one_time_migration (name) VALUES ('album-artist-regroup');
                    INSERT INTO one_time_migration (name) VALUES ('mp3-m4a-replaygain');
                    PRAGMA user_version = 1;
                """)
            }

            // Seed artists, albums, tracks, favorites, playlists, and EQ state
            try db.execute(sql: "INSERT INTO artist (id, name) VALUES (1, 'Artist A; Artist B')")
            try db.execute(sql: "INSERT INTO artist (id, name) VALUES (2, 'Solo Artist')")
            try db.execute(sql: "INSERT INTO album (id, artist_id, title, year, album_artist) VALUES (1, 2, 'Greatest Hits', 2020, 'Solo Artist')")
            try db.execute(sql: "INSERT INTO album (id, artist_id, title, year, album_artist) VALUES (2, 1, 'Collab EP', 2021, 'Artist A; Artist B')")

            let isPre130 = (version == "1.2.3" || version == "1.2.4" || version == "1.2.5")
            let path1 = isPre130 ? "/private/var/mobile/Music/Track1.flac" : "/var/mobile/Music/Track1.flac"
            let path2 = "/var/mobile/Music/Track2.mp3"
            let id1 = isPre130 ? DatabaseManager.sha256Hex(path1) : DatabaseManager.generatePathStableId(forPath: path1)
            let id2 = DatabaseManager.generatePathStableId(forPath: path2)

            try db.execute(
                sql: """
                    INSERT INTO track (id, stable_id, album_id, artist_id, title, track_no, disc_no, duration_ms, sample_rate, bit_depth, channels, path, file_size, has_embedded_art)
                    VALUES (10, ?, 1, 2, 'Track One', 1, 1, 210000, 96000, 24, 2, ?, 4000000, 1)
                """,
                arguments: [id1, path1]
            )
            try db.execute(
                sql: """
                    INSERT INTO track (id, stable_id, album_id, artist_id, title, track_no, disc_no, duration_ms, sample_rate, bit_depth, channels, path, file_size, has_embedded_art)
                    VALUES (20, ?, 2, 1, 'Track Two', 2, 1, 195000, 44100, 16, 2, ?, 2000000, 0)
                """,
                arguments: [id2, path2]
            )
            try db.execute(sql: "INSERT INTO track_artist VALUES (?, 2, 0)", arguments: [id1])
            try db.execute(sql: "INSERT INTO track_artist VALUES (?, 1, 0)", arguments: [id2])
            try db.execute(sql: "INSERT INTO album_artist_link VALUES (1, 2, 0)")
            try db.execute(sql: "INSERT INTO album_artist_link VALUES (2, 1, 0)")
            try db.execute(sql: "INSERT INTO favorite VALUES (?)", arguments: [id1])
            try db.execute(sql: """
                INSERT INTO playlist (id, slug, title, created_at, updated_at)
                VALUES (1, 'my-mix', 'My Mix', 1700000000, 1700000000)
            """)
            // Include a duplicate playlist_item row to verify startup deduplication (#149)
            try db.execute(sql: "INSERT INTO playlist_item VALUES (1, 0, ?)", arguments: [id1])
            try db.execute(sql: "INSERT INTO playlist_item VALUES (1, 1, ?)", arguments: [id2])
            try db.execute(sql: "INSERT INTO playlist_item VALUES (1, 5, ?)", arguments: [id1])
            try db.execute(sql: """
                INSERT INTO eq_settings (id, is_enabled, active_preset_id, global_gain, updated_at)
                VALUES (1, 1, NULL, -3.5, 1700000000)
            """)
        }
    }

    func testDirectUpgradeFromLastFiveVersionsPreservesLibraryAndIsIdempotent() throws {
        let versions = ["1.2.3", "1.2.4", "1.2.5", "1.3.0", "1.3.1"]

        for version in versions {
            let dir = try makeTempDirectory(prefix: "upgrade_\(version)")
            let dbURL = dir.appendingPathComponent("cosmos_\(version).db")
            try createLegacySnapshotDatabase(at: dbURL, version: version)

            // First open: runs migrations
            let db = try DatabaseManager(databaseURL: dbURL, currentDocumentsURL: dir)

            // Integrity & foreign keys
            let integrity = try db.read { try String.fetchOne($0, sql: "PRAGMA integrity_check") }
            XCTAssertEqual(integrity, "ok", "Integrity check failed upgrading from \(version)")
            let fkViolations = try db.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check") }
            XCTAssertTrue(fkViolations.isEmpty, "FK violations upgrading from \(version): \(fkViolations)")

            // Tracks preserved with exact original IDs (Recently Added order) and canonical paths
            let tracks = try db.getAllTracks()
            XCTAssertEqual(tracks.count, 2, "Expected 2 tracks after upgrade from \(version)")
            XCTAssertEqual(tracks.map(\.id), [20, 10], "Recently Added (track.id DESC) order broke on \(version)")
            XCTAssertTrue(tracks.allSatisfy { !$0.path.hasPrefix("/private/") }, "Non-canonical /private path remained on \(version)")

            let canonicalId1 = DatabaseManager.generatePathStableId(forPath: "/var/mobile/Music/Track1.flac")
            let canonicalId2 = DatabaseManager.generatePathStableId(forPath: "/var/mobile/Music/Track2.mp3")

            // Favorite preserved & remapped to canonical ID
            XCTAssertTrue(try db.isFavorite(trackStableId: canonicalId1), "Favorite lost upgrading from \(version)")
            XCTAssertEqual(try db.getFavorites().count, 1, "Unexpected favorite count upgrading from \(version)")

            // Playlist deduplicated & compacted to positions [0, 1]
            let items = try db.getPlaylistItems(playlistId: 1)
            XCTAssertEqual(items.map(\.trackStableId), [canonicalId1, canonicalId2], "Playlist items wrong on \(version)")
            XCTAssertEqual(items.map(\.position), [0, 1], "Playlist positions not compacted on \(version)")

            // Combined artist "Artist A; Artist B" split cleanly
            let artists = try db.read { try Artist.fetchAll($0).map(\.name) }
            XCTAssertTrue(artists.contains("Artist A"), "Combined artist not split on \(version)")
            XCTAssertTrue(artists.contains("Artist B"), "Combined artist not split on \(version)")
            XCTAssertFalse(artists.contains("Artist A; Artist B"), "Old combined artist remained on \(version)")

            // EQ settings preserved
            let eq = try db.read { try EQSettings.fetchOne($0, key: 1) }
            XCTAssertEqual(eq?.isEnabled, true)
            XCTAssertEqual(eq?.globalGain ?? 0, -3.5, accuracy: 0.001)

            // Re-opening a second time must be completely idempotent
            let dbSecondOpen = try DatabaseManager(databaseURL: dbURL, currentDocumentsURL: dir)
            XCTAssertEqual(try dbSecondOpen.getAllTracks().map(\.id), [20, 10])
            XCTAssertEqual(try dbSecondOpen.getPlaylistItems(playlistId: 1).map(\.trackStableId), [canonicalId1, canonicalId2])
        }
    }

    // MARK: - /private/var Reverse Collision Migration Test

    func testReversePrivateVarDuplicateMergesWithoutLeavingPrivatePath() throws {
        let dir = try makeTempDirectory(prefix: "reverse_private")
        let dbURL = dir.appendingPathComponent("cosmos.db")
        try createLegacySnapshotDatabase(at: dbURL, version: "1.2.5")

        let privPath = "/private/var/mobile/Music/Collision.flac"
        let varPath = "/var/mobile/Music/Collision.flac"
        let hVar = DatabaseManager.sha256Hex(varPath)
        let hPriv = DatabaseManager.sha256Hex(privPath)

        // Seed reverse collision: row 100 has /private path with hVar, row 101 has /var path with hPriv
        let seedQueue = try DatabaseQueue(path: dbURL.path)
        try seedQueue.write { db in
            try db.execute(
                sql: "INSERT INTO track (id, stable_id, title, path) VALUES (100, ?, 'Collision', ?)",
                arguments: [hVar, privPath]
            )
            try db.execute(
                sql: "INSERT INTO track (id, stable_id, title, path) VALUES (101, ?, 'Collision', ?)",
                arguments: [hPriv, varPath]
            )
            try db.execute(sql: "INSERT INTO favorite VALUES (?)", arguments: [hPriv])
            try db.execute(sql: "INSERT INTO playlist_item VALUES (1, 10, ?)", arguments: [hPriv])
        }

        let db = try DatabaseManager(databaseURL: dbURL, currentDocumentsURL: dir)
        let surviving = try db.read { try Track.filter(Column("title") == "Collision").fetchAll($0) }
        XCTAssertEqual(surviving.count, 1)
        XCTAssertEqual(surviving.first?.id, 100, "Must keep oldest row id to preserve Recently Added order")
        XCTAssertEqual(surviving.first?.path, varPath, "Surviving row must not retain /private/var path")
        XCTAssertEqual(surviving.first?.stableId, hVar)
        XCTAssertTrue(try db.isFavorite(trackStableId: hVar))
        XCTAssertTrue(try db.getPlaylistItems(playlistId: 1).contains(where: { $0.trackStableId == hVar }))
    }

    // MARK: - App-Container UUID Rotation Preserves Recently Added, Analysis, Playlists & Exclusions

    func testAppContainerUUIDRotationPreservesTrackIdsAnalysisAndFolderPlaylists() throws {
        let baseDir = try makeTempDirectory(prefix: "container_rotation")
        let oldUUID = UUID().uuidString
        let newUUID = UUID().uuidString
        let oldDocsPath = "/var/mobile/Containers/Data/Application/\(oldUUID)/Documents"
        let newDocsDir = baseDir
            .appendingPathComponent("Containers/Data/Application/\(newUUID)/Documents", isDirectory: true)
        let albumDir = newDocsDir.appendingPathComponent("MyAlbum", isDirectory: true)
        try FileManager.default.createDirectory(at: albumDir, withIntermediateDirectories: true)

        // Create actual files at the NEW container path
        let newFile1 = albumDir.appendingPathComponent("01_First.flac")
        let newFile2 = albumDir.appendingPathComponent("02_Second.flac")
        let newCover = albumDir.appendingPathComponent("cover.jpg")
        try Data("audio1".utf8).write(to: newFile1)
        try Data("audio2".utf8).write(to: newFile2)
        try Data("img".utf8).write(to: newCover)

        let oldPath1 = "\(oldDocsPath)/MyAlbum/01_First.flac"
        let oldPath2 = "\(oldDocsPath)/MyAlbum/02_Second.flac"
        let oldCoverPath = "\(oldDocsPath)/MyAlbum/cover.jpg"
        let oldId1 = DatabaseManager.generatePathStableId(forPath: oldPath1)
        let oldId2 = DatabaseManager.generatePathStableId(forPath: oldPath2)

        let dbURL = baseDir.appendingPathComponent("cosmos.db")
        try createLegacySnapshotDatabase(at: dbURL, version: "1.3.1")
        let seedQueue = try DatabaseQueue(path: dbURL.path)
        try seedQueue.write { db in
            try db.execute(sql: "DELETE FROM playlist_item; DELETE FROM favorite; DELETE FROM track_artist; DELETE FROM track;")
            try db.execute(
                sql: """
                    INSERT INTO track (id, stable_id, album_id, artist_id, title, path, analyzed_energy, analyzed_brightness, analyzed_tempo, analyzed_at, artwork_path)
                    VALUES (42, ?, 1, 2, 'First', ?, 0.72, 0.55, 124.0, 1700001234, ?)
                """,
                arguments: [oldId1, oldPath1, oldCoverPath]
            )
            try db.execute(
                sql: """
                    INSERT INTO track (id, stable_id, album_id, artist_id, title, path)
                    VALUES (99, ?, 1, 2, 'Second', ?)
                """,
                arguments: [oldId2, oldPath2]
            )
            try db.execute(sql: "INSERT INTO favorite VALUES (?)", arguments: [oldId1])
            try db.execute(sql: "INSERT INTO playlist_item VALUES (1, 0, ?)", arguments: [oldId1])
            try db.execute(sql: "INSERT INTO playlist_item VALUES (1, 1, ?)", arguments: [oldId2])
            try db.execute(
                sql: """
                    INSERT INTO playlist (id, slug, title, created_at, updated_at, folder_path, is_folder_synced)
                    VALUES (2, 'myalbum', 'MyAlbum', 1700000000, 1700000000, ?, 1)
                """,
                arguments: ["\(oldDocsPath)/MyAlbum"]
            )
        }

        // Open DB with the NEW container's Documents URL
        let db = try DatabaseManager(databaseURL: dbURL, currentDocumentsURL: newDocsDir)

        let tracks = try db.getAllTracks()
        XCTAssertEqual(tracks.map(\.id), [99, 42], "App update container rotation must preserve original track.id (Recently Added order)")

        let newId1 = DatabaseManager.generatePathStableId(forPath: newFile1.path)
        let newId2 = DatabaseManager.generatePathStableId(forPath: newFile2.path)
        let firstTrack = try XCTUnwrap(try db.getTrack(byStableId: newId1))
        XCTAssertEqual(firstTrack.id, 42)
        XCTAssertEqual(firstTrack.analyzedAt, 1700001234, "Audio analysis must survive app update")
        XCTAssertEqual(firstTrack.artworkPath, DatabaseManager.canonicalPath(newCover.path))

        XCTAssertTrue(try db.isFavorite(trackStableId: newId1))
        XCTAssertEqual(try db.getPlaylistItems(playlistId: 1).map(\.trackStableId), [newId1, newId2])
        XCTAssertEqual(db.startupStableIdRemapping[oldId1], newId1)
        XCTAssertEqual(db.startupStableIdRemapping[oldId2], newId2)

        let folderPlaylist = try db.read { try Playlist.fetchOne($0, key: 2) }
        XCTAssertEqual(folderPlaylist?.folderPath, DatabaseManager.canonicalPath(albumDir.path))
    }

    // MARK: - Excluded Tracks Survival Across Updates & Legacy /private/var Hashes

    func testExcludedTracksSurviveContainerUUIDRotationAndLegacyPrivateHashes() {
        let oldUUID = UUID().uuidString
        let newUUID = UUID().uuidString
        let uniqueSong = "DeletedSong_\(UUID().uuidString).flac"
        let oldPath = "/var/mobile/Containers/Data/Application/\(oldUUID)/Documents/\(uniqueSong)"
        let newPath = "/var/mobile/Containers/Data/Application/\(newUUID)/Documents/\(uniqueSong)"
        let oldId = DatabaseManager.generatePathStableId(forPath: oldPath)
        let newId = DatabaseManager.generatePathStableId(forPath: newPath)
        addedExclusionIds.append(contentsOf: [oldId, newId])

        // Case 1: 1.3.0 / 1.3.1 exclusion with old container UUID path
        DeleteSettings.addExcludedTrack(oldId, path: oldPath, modificationDate: 1_700_000_000)
        XCTAssertTrue(
            DeleteSettings.isTrackExcluded(newId, path: newPath),
            "Excluded local track must remain excluded after iOS rotates container UUID on app update"
        )
        DeleteSettings.removeExcludedTrack(newId)

        // Case 2: 1.2.3-1.2.5 flat hash exclusion with NO path, matched via harvested old root
        let oldRoot = "/var/mobile/Containers/Data/Application/\(oldUUID)/Documents"
        let legacySong = "LegacyFlat_\(UUID().uuidString).mp3"
        let legacyOldId = DatabaseManager.sha256Hex("\(oldRoot)/\(legacySong)")
        let legacyNewPath = "/var/mobile/Containers/Data/Application/\(newUUID)/Documents/\(legacySong)"
        let legacyNewId = DatabaseManager.generatePathStableId(forPath: legacyNewPath)
        addedExclusionIds.append(contentsOf: [legacyOldId, legacyNewId])

        DeleteSettings.addExcludedTrack(legacyOldId, path: nil, modificationDate: nil)
        DeleteSettings.recordPreviousContainerRoots([oldRoot])
        XCTAssertTrue(
            DeleteSettings.isTrackExcluded(legacyNewId, path: legacyNewPath),
            "Legacy 1.2.3-1.2.5 flat exclusion hash must match via harvested container root"
        )
        DeleteSettings.removeExcludedTrack(legacyNewId)

        // Case 3: 1.2.3-1.2.5 /private/var hash matched against canonical /var path
        let cloudSong = "/var/mobile/Library/Mobile Documents/Test_\(UUID().uuidString).flac"
        let privateHash = DatabaseManager.sha256Hex("/private" + cloudSong)
        let canonicalHash = DatabaseManager.generatePathStableId(forPath: cloudSong)
        addedExclusionIds.append(contentsOf: [privateHash, canonicalHash])

        DeleteSettings.addExcludedTrack(privateHash, path: nil, modificationDate: nil)
        XCTAssertTrue(
            DeleteSettings.isTrackExcluded(canonicalHash, path: cloudSong),
            "Legacy /private/var exclusion hash must match canonical /var path"
        )
        DeleteSettings.removeExcludedTrack(canonicalHash)
    }

    // MARK: - Issue #144 Bug #1B: Album-Owner Artist Must Never Cascade-Delete Albums

    func testCleanupOrphanedLibraryEntriesDoesNotCascadeDeleteCompilationAlbum() throws {
        let dir = try makeTempDirectory(prefix: "issue144_cascade")
        let dbURL = dir.appendingPathComponent("cosmos.db")
        let db = try DatabaseManager(databaseURL: dbURL, currentDocumentsURL: dir)

        let variousArtists = try db.upsertArtist(name: "Various Artists")
        let performer = try db.upsertArtist(name: "Guest Performer")
        let vaId = try XCTUnwrap(variousArtists.id)
        let performerId = try XCTUnwrap(performer.id)

        let album = try db.upsertAlbum(
            title: "OST Compilation",
            artistId: vaId,
            year: 2024,
            albumArtist: "Various Artists"
        )
        let albumId = try XCTUnwrap(album.id)

        // Save track where track artist != album artist and albumArtistIds only lists performer
        // (simulating a track missing an explicit albumArtist tag)
        let track = Track(
            id: nil,
            stableId: DatabaseManager.generatePathStableId(forPath: "/var/mobile/Music/ost_01.flac"),
            albumId: albumId,
            artistId: performerId,
            title: "Opening Theme",
            trackNo: 1,
            discNo: 1,
            durationMs: 180_000,
            sampleRate: 44_100,
            bitDepth: 16,
            channels: 2,
            path: "/var/mobile/Music/ost_01.flac",
            fileSize: 1024,
            hasEmbeddedArt: true
        )
        try db.upsertTrackWithArtistRelationships(
            track,
            trackArtistIds: [performerId],
            albumArtistIds: [performerId]
        )

        // Run orphan cleanup (runs every launch and after any track delete)
        try db.cleanupOrphanedLibraryEntries()

        // Album AND album owner artist MUST survive, and track.albumId must stay non-nil!
        let survivingAlbums = try db.getAllAlbums()
        XCTAssertEqual(survivingAlbums.count, 1, "Compilation album must NOT be cascade-deleted by cleanupOrphanedLibraryEntries")
        XCTAssertEqual(survivingAlbums.first?.id, albumId)

        let survivingTrack = try XCTUnwrap(try db.getTrack(byStableId: track.stableId))
        XCTAssertEqual(survivingTrack.albumId, albumId)
    }

    // MARK: - Issue #144 Bug #4: Offline Artist Avatar Resolution Across Album & Multi-Artist Links

    func testRepresentativeArtworkTracksResolvesAlbumArtistsAndSecondaryArtists() throws {
        let dir = try makeTempDirectory(prefix: "issue144_avatars")
        let dbURL = dir.appendingPathComponent("cosmos.db")
        let db = try DatabaseManager(databaseURL: dbURL, currentDocumentsURL: dir)

        let albumArtist = try db.upsertArtist(name: "Composer AlbumArtist")
        let primaryArtist = try db.upsertArtist(name: "Lead Vocalist")
        let featuredArtist = try db.upsertArtist(name: "Featured Artist")
        let albumArtistId = try XCTUnwrap(albumArtist.id)
        let primaryId = try XCTUnwrap(primaryArtist.id)
        let featuredId = try XCTUnwrap(featuredArtist.id)

        let album = try db.upsertAlbum(
            title: "Soundtrack",
            artistId: albumArtistId,
            year: 2025,
            albumArtist: "Composer AlbumArtist"
        )
        let albumId = try XCTUnwrap(album.id)

        let track = Track(
            id: nil,
            stableId: DatabaseManager.generatePathStableId(forPath: "/var/mobile/Music/track.flac"),
            albumId: albumId,
            artistId: primaryId,
            title: "Main Song",
            trackNo: 1,
            discNo: 1,
            durationMs: 200_000,
            sampleRate: 48_000,
            bitDepth: 24,
            channels: 2,
            path: "/var/mobile/Music/track.flac",
            fileSize: 2048,
            hasEmbeddedArt: false // Even when hasEmbeddedArt is false, fallback track must still be returned!
        )
        try db.upsertTrackWithArtistRelationships(
            track,
            trackArtistIds: [primaryId, featuredId],
            albumArtistIds: [albumArtistId]
        )

        let allTracks = try db.getAllTracks()
        let resolved = try db.getRepresentativeArtworkTracksByArtist(from: allTracks)

        XCTAssertEqual(resolved.artworkTrackByArtist[albumArtistId]?.stableId, track.stableId,
                       "Album artist with zero direct track.artistId must resolve to their album's track")
        XCTAssertEqual(resolved.artworkTrackByArtist[primaryId]?.stableId, track.stableId)
        XCTAssertEqual(resolved.artworkTrackByArtist[featuredId]?.stableId, track.stableId,
                       "Featured artist via track_artist must resolve to their track")
        XCTAssertEqual(resolved.trackCountByArtist[albumArtistId], 1)
    }

    // MARK: - In-Memory Fallback Schema Completeness & High-Position Reorder

    func testInMemoryRecoveryFallbackHasCompletePlaylistSchema() throws {
        let db = try DatabaseManager(inMemoryFallback: true)
        let playlist = try db.createPlaylist(title: "Recovery Test")
        let playlistId = try XCTUnwrap(playlist.id)
        try db.updatePlaylistCustomCover(playlistId: playlistId, imagePath: "/tmp/cover.jpg")
        let fetched = try db.getAllPlaylists().first(where: { $0.id == playlistId })
        XCTAssertEqual(fetched?.customCoverImagePath, "/tmp/cover.jpg")
    }

    func testReorderPlaylistItemsWorksWithHighPositionsAboveTenThousand() throws {
        let dir = try makeTempDirectory(prefix: "high_pos_reorder")
        let dbURL = dir.appendingPathComponent("cosmos.db")
        let db = try DatabaseManager(databaseURL: dbURL, currentDocumentsURL: dir)

        let playlist = try db.createPlaylist(title: "Large Position Playlist")
        let playlistId = try XCTUnwrap(playlist.id)
        try db.write { rawDB in
            try rawDB.execute(sql: "INSERT INTO playlist_item VALUES (?, 10000, 'track-a')", arguments: [playlistId])
            try rawDB.execute(sql: "INSERT INTO playlist_item VALUES (?, 10001, 'track-b')", arguments: [playlistId])
            try rawDB.execute(sql: "INSERT INTO playlist_item VALUES (?, 10002, 'track-c')", arguments: [playlistId])
        }

        try db.reorderPlaylistItems(playlistId: playlistId, from: 2, to: 0)
        let items = try db.getPlaylistItems(playlistId: playlistId)
        XCTAssertEqual(items.map(\.trackStableId), ["track-c", "track-a", "track-b"])
        XCTAssertEqual(items.map(\.position), [0, 1, 2])
    }

    // MARK: - UserDefaults Stable-ID Remapping

    func testMigrateLocalUserDefaultsStableIdsUpdatesPlayerStateAndRecentlyPlayed() {
        let defaults = UserDefaults.standard
        let oldState = defaults.dictionary(forKey: "CosmosPlayerState")
        let oldRecent = defaults.stringArray(forKey: "cosmos.recentlyPlayedTrackIds")
        defer {
            if let oldState { defaults.set(oldState, forKey: "CosmosPlayerState") }
            else { defaults.removeObject(forKey: "CosmosPlayerState") }
            if let oldRecent { defaults.set(oldRecent, forKey: "cosmos.recentlyPlayedTrackIds") }
            else { defaults.removeObject(forKey: "cosmos.recentlyPlayedTrackIds") }
        }

        let oldId = "old_stable_\(UUID().uuidString)"
        let newId = "new_stable_\(UUID().uuidString)"
        defaults.set([
            "currentTrackStableId": oldId,
            "queueTrackIds": [oldId, "keep_other"],
            "originalQueueTrackIds": [oldId]
        ], forKey: "CosmosPlayerState")
        defaults.set([oldId, newId], forKey: "cosmos.recentlyPlayedTrackIds")

        DatabaseManager.migrateLocalUserDefaultsStableIds([oldId: newId])

        let updatedState = defaults.dictionary(forKey: "CosmosPlayerState")
        XCTAssertEqual(updatedState?["currentTrackStableId"] as? String, newId)
        XCTAssertEqual(updatedState?["queueTrackIds"] as? [String], [newId, "keep_other"])
        XCTAssertEqual(updatedState?["originalQueueTrackIds"] as? [String], [newId])
        XCTAssertEqual(defaults.stringArray(forKey: "cosmos.recentlyPlayedTrackIds"), [newId])
    }

    // MARK: - Audio Analysis, Reverb Format Guard & TTML Timestamp Safety

    func testAudioAnalyzerRunsWithoutExclusivityTrapOnSyntheticSignal() {
        let sampleRate = AudioAnalyzer.sampleRate
        let count = Int(sampleRate * 4.0)
        var samples = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / sampleRate
            // 440 Hz tone modulated at 2 Hz (120 BPM)
            let envelope = 0.5 + 0.5 * sin(2.0 * .pi * 2.0 * t)
            samples[i] = Float(0.3 * envelope * sin(2.0 * .pi * 440.0 * t))
        }

        let analysis = AudioAnalyzer.analyze(samples: samples)
        XCTAssertNotNil(analysis)
        if let analysis {
            XCTAssertTrue(analysis.energy.isFinite && analysis.energy >= 0 && analysis.energy <= 1)
            XCTAssertTrue(analysis.brightness.isFinite && analysis.brightness >= 0 && analysis.brightness <= 1)
        }
    }

    func testReverbFormatGuardRejectsMultiChannelAndInterleaved() throws {
        let stereoFloat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 96_000, channels: 2))
        XCTAssertTrue(EQManager.formatSupportsReverb(stereoFloat))

        let interleavedStereo = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)
        )
        XCTAssertFalse(EQManager.formatSupportsReverb(interleavedStereo))

        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A))
        let surround = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        XCTAssertEqual(surround.channelCount, 6)
        XCTAssertFalse(EQManager.formatSupportsReverb(surround))
    }

    func testTTMLTimestampParserRejectsNonFiniteValues() {
        XCTAssertNil(TTMLParser.parseTimestamp("nan"))
        XCTAssertNil(TTMLParser.parseTimestamp("inf"))
        XCTAssertNil(TTMLParser.parseTimestamp("-inf"))
        XCTAssertNil(TTMLParser.parseTimestamp("infs"))
        XCTAssertNil(TTMLParser.parseTimestamp("nanms"))
        XCTAssertEqual(TTMLParser.parseTimestamp("01:23.500") ?? -1, 83.5, accuracy: 0.001)
    }

    // MARK: - End-to-End Lifecycle Tests (Multi-Hop Upgrades, Fresh Installs, Double Updates)

    func testDirectUpgradeFrom123WithPrivateVarAndContainerUUIDRotationComposesTransitively() throws {
        let baseDir = try makeTempDirectory(prefix: "upgrade_123_transitive")
        let oldUUID = UUID().uuidString
        let newUUID = UUID().uuidString
        let oldPrivateDocs = "/private/var/mobile/Containers/Data/Application/\(oldUUID)/Documents"
        let newDocsDir = baseDir
            .appendingPathComponent("Containers/Data/Application/\(newUUID)/Documents", isDirectory: true)
        let albumDir = newDocsDir.appendingPathComponent("AlbumA", isDirectory: true)
        try FileManager.default.createDirectory(at: albumDir, withIntermediateDirectories: true)

        let newFile = albumDir.appendingPathComponent("Song.flac")
        try Data("flac-bytes".utf8).write(to: newFile)

        let oldPrivatePath = "\(oldPrivateDocs)/AlbumA/Song.flac"
        let oldPrivateId = DatabaseManager.sha256Hex(oldPrivatePath) // Hop A: /private/var + oldUUID
        let finalCanonicalPath = DatabaseManager.canonicalPath(newFile.path)
        let finalCanonicalId = DatabaseManager.generatePathStableId(forPath: finalCanonicalPath) // Hop C: canonical + newUUID

        let dbURL = baseDir.appendingPathComponent("cosmos.db")
        try createLegacySnapshotDatabase(at: dbURL, version: "1.2.3")
        let seedQueue = try DatabaseQueue(path: dbURL.path)
        try seedQueue.write { db in
            try db.execute(sql: "DELETE FROM playlist_item; DELETE FROM favorite; DELETE FROM track;")
            try db.execute(
                sql: "INSERT INTO track (id, stable_id, album_id, artist_id, title, path) VALUES (17, ?, 1, 2, 'Old Song', ?)",
                arguments: [oldPrivateId, oldPrivatePath]
            )
            try db.execute(sql: "INSERT INTO favorite VALUES (?)", arguments: [oldPrivateId])
            try db.execute(sql: "INSERT INTO playlist_item VALUES (1, 0, ?)", arguments: [oldPrivateId])
            try db.execute(
                sql: "CREATE TABLE IF NOT EXISTS deleted_folder_playlist (folder_path TEXT PRIMARY KEY, deleted_at INTEGER NOT NULL)"
            )
            try db.execute(
                sql: "INSERT INTO deleted_folder_playlist VALUES (?, 1700000000)",
                arguments: ["\(oldPrivateDocs)/AlbumA"]
            )
        }

        let db = try DatabaseManager(databaseURL: dbURL, currentDocumentsURL: newDocsDir)

        // Transitive A -> C mapping (NOT stuck at intermediate B = /var + oldUUID)
        XCTAssertEqual(db.startupStableIdRemapping[oldPrivateId], finalCanonicalId)
        XCTAssertTrue(db.hasPendingTagRefresh(), "Upgrading from 1.2.3 must flag pending tag refresh")

        let track = try XCTUnwrap(try db.getTrack(byStableId: finalCanonicalId))
        XCTAssertEqual(track.id, 17, "Must preserve original track.id across /private/var + UUID rotation")
        XCTAssertEqual(track.path, finalCanonicalPath)
        XCTAssertTrue(try db.isFavorite(trackStableId: finalCanonicalId))
        XCTAssertEqual(try db.getPlaylistItems(playlistId: 1).map(\.trackStableId), [finalCanonicalId])

        // Deleted folder playlist tombstone must also relocate to new container UUID
        let relocatedFolderPath = DatabaseManager.canonicalPath(albumDir.path)
        let deletedFolders = try db.read { try String.fetchAll($0, sql: "SELECT folder_path FROM deleted_folder_playlist") }
        XCTAssertTrue(deletedFolders.contains(relocatedFolderPath), "Deleted folder playlist tombstone must survive app update")

        // Updated user now adds a brand-new song -> gets higher id at top of Recently Added
        let newAddedFile = albumDir.appendingPathComponent("NewSong.flac")
        try Data("new-flac".utf8).write(to: newAddedFile)
        let newAddedId = DatabaseManager.generatePathStableId(forPath: newAddedFile.path)
        try db.upsertTrack(Track(
            id: nil,
            stableId: newAddedId,
            albumId: track.albumId,
            artistId: track.artistId,
            title: "Brand New Song",
            path: newAddedFile.path
        ))
        let allAfterAdd = try db.getAllTracks()
        XCTAssertEqual(allAfterAdd.map(\.stableId), [newAddedId, finalCanonicalId])
        XCTAssertEqual(allAfterAdd.last?.id, 17)
    }

    func testFreshInstallNewUserLifecycleAddRefreshDeleteAndReadd() async throws {
        let dir = try makeTempDirectory(prefix: "fresh_new_user")
        let dbURL = dir.appendingPathComponent("cosmos.db")
        let db = try DatabaseManager(databaseURL: dbURL, currentDocumentsURL: dir)

        // Fresh DB has no pending recovery refresh
        XCTAssertFalse(db.hasPendingTagRefresh())

        let artist = try db.upsertArtist(name: "Fresh Artist")
        let artistId = try XCTUnwrap(artist.id)
        let album = try db.upsertAlbum(title: "Debut Album", artistId: artistId, year: 2026, albumArtist: "Fresh Artist")
        let albumId = try XCTUnwrap(album.id)

        let p1 = dir.appendingPathComponent("01.flac").path
        let p2 = dir.appendingPathComponent("02.flac").path
        let p3 = dir.appendingPathComponent("03.flac").path
        let id1 = DatabaseManager.generatePathStableId(forPath: p1)
        let id2 = DatabaseManager.generatePathStableId(forPath: p2)
        let id3 = DatabaseManager.generatePathStableId(forPath: p3)
        let coverPath = dir.appendingPathComponent("cover.jpg").path

        for (i, (id, path, title)) in [(id1, p1, "Track 1"), (id2, p2, "Track 2"), (id3, p3, "Track 3")].enumerated() {
            let track = Track(
                id: nil,
                stableId: id,
                albumId: albumId,
                artistId: artistId,
                title: title,
                trackNo: i + 1,
                path: path,
                modificationDate: 1_700_000_000,
                analyzedEnergy: 0.6,
                analyzedBrightness: 0.5,
                analyzedTempo: 120.0,
                analyzedAt: 1_700_000_100,
                artworkPath: coverPath
            )
            try db.upsertTrackWithArtistRelationships(track, trackArtistIds: [artistId], albumArtistIds: [artistId])
        }

        let originalTrack1Id = try XCTUnwrap(try db.getTrack(byStableId: id1)?.id)

        // Metadata refresh (without artworkPath or analyzedAt) must preserve id, analysis, and folder artworkPath
        try db.upsertTrack(Track(
            id: nil,
            stableId: id1,
            albumId: albumId,
            artistId: artistId,
            title: "Track 1 (Remastered)",
            trackNo: 1,
            path: p1,
            modificationDate: 1_700_000_000,
            artworkPath: nil
        ))
        let refreshed1 = try XCTUnwrap(try db.getTrack(byStableId: id1))
        XCTAssertEqual(refreshed1.id, originalTrack1Id)
        XCTAssertEqual(refreshed1.title, "Track 1 (Remastered)")
        XCTAssertEqual(refreshed1.analyzedAt, 1_700_000_100)
        XCTAssertEqual(refreshed1.artworkPath, coverPath, "Metadata refresh must preserve discovered folder artwork_path")

        // Create playlist [id1, id2, id3] and delete middle track id2 -> positions must compact to [0, 1]
        let playlist = try db.createPlaylist(title: "My Mix")
        let playlistId = try XCTUnwrap(playlist.id)
        try db.addToPlaylist(playlistId: playlistId, trackStableId: id1)
        try db.addToPlaylist(playlistId: playlistId, trackStableId: id2)
        try db.addToPlaylist(playlistId: playlistId, trackStableId: id3)
        try db.addToFavorites(trackStableId: id2)

        try await db.deleteTracks(byStableIds: [id2])

        let remainingItems = try db.getPlaylistItems(playlistId: playlistId)
        XCTAssertEqual(remainingItems.map(\.trackStableId), [id1, id3])
        XCTAssertEqual(remainingItems.map(\.position), [0, 1], "Deleting track must compact playlist positions")
        XCTAssertFalse(try db.isFavorite(trackStableId: id2))
        XCTAssertEqual(try db.getAllAlbums().count, 1, "Album with remaining tracks must stay intact")
    }

    func testRemoveExcludedTrackClearsLegacyAndContainerRotatedEntries() {
        let oldUUID = UUID().uuidString
        let newUUID = UUID().uuidString
        let song = "Reimported_\(UUID().uuidString).flac"
        let oldPath = "/var/mobile/Containers/Data/Application/\(oldUUID)/Documents/\(song)"
        let newPath = "/var/mobile/Containers/Data/Application/\(newUUID)/Documents/\(song)"
        let oldId = DatabaseManager.generatePathStableId(forPath: oldPath)
        let newId = DatabaseManager.generatePathStableId(forPath: newPath)
        addedExclusionIds.append(contentsOf: [oldId, newId])

        DeleteSettings.addExcludedTrack(oldId, path: oldPath, modificationDate: 1_700_000_000)
        XCTAssertTrue(DeleteSettings.isTrackExcluded(newId, path: newPath))

        // Removing via newId + newPath must clear both old and migrated keys cleanly
        DeleteSettings.removeExcludedTrack(newId, path: newPath)
        XCTAssertFalse(DeleteSettings.isTrackExcluded(newId, path: newPath))
        XCTAssertFalse(DeleteSettings.isTrackExcluded(oldId, path: oldPath))
    }

    func testUpsertTrackFallbackDuplicateAdoptsOldestIdAndMetadata() throws {
        let dir = try makeTempDirectory(prefix: "upsert_fallback_dup")
        let dbURL = dir.appendingPathComponent("cosmos.db")
        let db = try DatabaseManager(databaseURL: dbURL, currentDocumentsURL: dir)

        let canonicalPath = DatabaseManager.canonicalPath(dir.appendingPathComponent("Track.flac").path)
        let legacyId = "legacy-non-canonical-id"
        let canonicalId = DatabaseManager.generatePathStableId(forPath: canonicalPath)
        let coverPath = dir.appendingPathComponent("cover.jpg").path

        try db.write { rawDB in
            try rawDB.execute(
                sql: """
                    INSERT INTO track (id, stable_id, title, path, modification_date, analyzed_energy, analyzed_at, artwork_path)
                    VALUES (55, ?, 'Original', ?, 1700000000, 0.8, 1700000500, ?)
                """,
                arguments: [legacyId, canonicalPath, coverPath]
            )
            try rawDB.execute(sql: "INSERT INTO favorite VALUES (?)", arguments: [legacyId])
        }

        try db.upsertTrack(Track(
            id: nil,
            stableId: canonicalId,
            title: "Refreshed",
            path: canonicalPath,
            modificationDate: 1_700_000_000
        ))

        let saved = try XCTUnwrap(try db.getTrack(byStableId: canonicalId))
        XCTAssertEqual(saved.id, 55, "Fallback path duplicate merge must preserve oldest track.id")
        XCTAssertEqual(saved.analyzedAt, 1_700_000_500)
        XCTAssertEqual(saved.artworkPath, coverPath)
        XCTAssertTrue(try db.isFavorite(trackStableId: canonicalId))
    }

    func testConsecutiveAppUpdatesAcrossTwoContainerRotationsKeepLibraryAndExclusionsIntact() throws {
        let baseDir = try makeTempDirectory(prefix: "double_update")
        let uuid1 = UUID().uuidString
        let uuid2 = UUID().uuidString
        let uuid3 = UUID().uuidString

        let docs2 = baseDir.appendingPathComponent("Containers/Data/Application/\(uuid2)/Documents", isDirectory: true)
        let docs3 = baseDir.appendingPathComponent("Containers/Data/Application/\(uuid3)/Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: docs2, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: docs3, withIntermediateDirectories: true)

        // Files present on disk after update 1 (UUID2)
        let keep2 = docs2.appendingPathComponent("Keep.flac")
        let addedOn2 = docs2.appendingPathComponent("AddedOnV2.flac")
        try Data("keep".utf8).write(to: keep2)
        try Data("added".utf8).write(to: addedOn2)

        // Seed v1.3.1 DB pointing to UUID1
        let oldKeepPath = "/var/mobile/Containers/Data/Application/\(uuid1)/Documents/Keep.flac"
        let oldExcludedPath = "/var/mobile/Containers/Data/Application/\(uuid1)/Documents/ExcludedV1.flac"
        let oldKeepId = DatabaseManager.generatePathStableId(forPath: oldKeepPath)
        let oldExcludedId = DatabaseManager.generatePathStableId(forPath: oldExcludedPath)
        addedExclusionIds.append(oldExcludedId)
        DeleteSettings.addExcludedTrack(oldExcludedId, path: oldExcludedPath, modificationDate: 1_700_000_000)

        let dbURL = baseDir.appendingPathComponent("cosmos.db")
        try createLegacySnapshotDatabase(at: dbURL, version: "1.3.1")
        let seedQueue = try DatabaseQueue(path: dbURL.path)
        try seedQueue.write { db in
            try db.execute(sql: "DELETE FROM playlist_item; DELETE FROM favorite; DELETE FROM track_artist; DELETE FROM track;")
            try db.execute(
                sql: "INSERT INTO track (id, stable_id, album_id, artist_id, title, path) VALUES (33, ?, 1, 2, 'Keep', ?)",
                arguments: [oldKeepId, oldKeepPath]
            )
            try db.execute(sql: "INSERT INTO favorite VALUES (?)", arguments: [oldKeepId])
        }

        // Update #1: UUID1 -> UUID2
        let dbAfterUpdate1 = try DatabaseManager(databaseURL: dbURL, currentDocumentsURL: docs2)
        let keepId2 = DatabaseManager.generatePathStableId(forPath: keep2.path)
        XCTAssertEqual(try dbAfterUpdate1.getTrack(byStableId: keepId2)?.id, 33)

        // User adds a new song on v1.3.2
        let addedId2 = DatabaseManager.generatePathStableId(forPath: addedOn2.path)
        try dbAfterUpdate1.upsertTrack(Track(
            id: nil,
            stableId: addedId2,
            albumId: 1,
            artistId: 2,
            title: "Added On V2",
            path: addedOn2.path
        ))
        let addedRowId = try XCTUnwrap(try dbAfterUpdate1.getTrack(byStableId: addedId2)?.id)
        XCTAssertGreaterThan(addedRowId, 33)

        // Move files to UUID3 to simulate Update #2: UUID2 -> UUID3
        let keep3 = docs3.appendingPathComponent("Keep.flac")
        let addedOn3 = docs3.appendingPathComponent("AddedOnV2.flac")
        try FileManager.default.copyItem(at: keep2, to: keep3)
        try FileManager.default.copyItem(at: addedOn2, to: addedOn3)

        let dbAfterUpdate2 = try DatabaseManager(databaseURL: dbURL, currentDocumentsURL: docs3)
        let keepId3 = DatabaseManager.generatePathStableId(forPath: keep3.path)
        let addedId3 = DatabaseManager.generatePathStableId(forPath: addedOn3.path)

        let tracksOnV3 = try dbAfterUpdate2.getAllTracks()
        XCTAssertEqual(tracksOnV3.map(\.id), [addedRowId, 33], "Recently Added order must survive consecutive app updates")
        XCTAssertEqual(tracksOnV3.map(\.stableId), [addedId3, keepId3])
        XCTAssertTrue(try dbAfterUpdate2.isFavorite(trackStableId: keepId3))

        // Exclusion from v1.3.1 must STILL match on UUID3
        let excludedPathOn3 = docs3.appendingPathComponent("ExcludedV1.flac").path
        let excludedIdOn3 = DatabaseManager.generatePathStableId(forPath: excludedPathOn3)
        addedExclusionIds.append(excludedIdOn3)
        XCTAssertTrue(
            DeleteSettings.isTrackExcluded(excludedIdOn3, path: excludedPathOn3),
            "Exclusion from two app updates ago must remain excluded"
        )
    }

    func testSingularDeleteTrackAndOrphanPlaylistCleanupCompactPositions() async throws {
        let dir = try makeTempDirectory(prefix: "compact_on_delete")
        let dbURL = dir.appendingPathComponent("cosmos.db")
        let db = try DatabaseManager(databaseURL: dbURL, currentDocumentsURL: dir)

        let id1 = DatabaseManager.generatePathStableId(forPath: dir.appendingPathComponent("1.flac").path)
        let id2 = DatabaseManager.generatePathStableId(forPath: dir.appendingPathComponent("2.flac").path)
        let id3 = DatabaseManager.generatePathStableId(forPath: dir.appendingPathComponent("3.flac").path)
        for (i, id) in [id1, id2, id3].enumerated() {
            try db.upsertTrack(Track(
                id: nil,
                stableId: id,
                title: "Song \(i + 1)",
                path: dir.appendingPathComponent("\(i + 1).flac").path
            ))
        }

        let playlist = try db.createPlaylist(title: "Compact Test")
        let playlistId = try XCTUnwrap(playlist.id)
        try db.write { rawDB in
            try rawDB.execute(sql: "INSERT INTO playlist_item (playlist_id, position, track_stable_id) VALUES (?, 1, ?)", arguments: [playlistId, id1])
            try rawDB.execute(sql: "INSERT INTO playlist_item (playlist_id, position, track_stable_id) VALUES (?, 2, ?)", arguments: [playlistId, id2])
            try rawDB.execute(sql: "INSERT INTO playlist_item (playlist_id, position, track_stable_id) VALUES (?, 5, 'ghost-id')", arguments: [playlistId])
            try rawDB.execute(sql: "INSERT INTO playlist_item (playlist_id, position, track_stable_id) VALUES (?, 10, ?)", arguments: [playlistId, id3])
        }

        // 1. Singular deleteTrack(byStableId:) on id2 must compact positions to [0, 1, 2]
        try await db.deleteTrack(byStableId: id2)
        let afterDelete = try db.getPlaylistItems(playlistId: playlistId)
        XCTAssertEqual(afterDelete.map(\.trackStableId), [id1, "ghost-id", id3])
        XCTAssertEqual(afterDelete.map(\.position), [0, 1, 2])

        // 2. cleanupOrphanedPlaylistItems() removing middle 'ghost-id' must compact to [0, 1]
        try db.cleanupOrphanedPlaylistItems()
        let afterOrphanCleanup = try db.getPlaylistItems(playlistId: playlistId)
        XCTAssertEqual(afterOrphanCleanup.map(\.trackStableId), [id1, id3])
        XCTAssertEqual(afterOrphanCleanup.map(\.position), [0, 1])
    }
}
