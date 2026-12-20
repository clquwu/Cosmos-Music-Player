//
//  DatabaseManager.swift
//  Cosmos Music Player
//
//  Database manager for the music library using GRDB
//

import Foundation
import CryptoKit
import UIKit
@preconcurrency import GRDB

class DatabaseManager: @unchecked Sendable {
    private final class AtomicFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set() {
            lock.lock()
            value = true
            lock.unlock()
        }
    }

    private static let initializationFlag = AtomicFlag()

    /// True once `DatabaseManager.shared` has begun initializing. Lets
    /// background-only hooks avoid cold-opening the app-group SQLite database
    /// (and triggering 0xdead10cc during WAL recovery) when nothing else needed it.
    static var isInitialized: Bool { initializationFlag.isSet }

    static let shared: DatabaseManager = {
        initializationFlag.set()
        return DatabaseManager()
    }()

    private var dbWriter: DatabaseWriter?
    private var databaseInitializationFailureDescription: String?
    private let maxRetries = 3
    private let retryDelay: UInt64 = 500_000_000 // 0.5 seconds in nanoseconds
    private let customDatabaseURL: URL?
    private let customDocumentsURL: URL?
    /// Tracks stable-ID remappings produced during startup migrations/relocations
    /// so AppCoordinator can reconcile cloud/local JSON backups (favorites,
    /// playlists) before syncing them back into SQLite.
    private(set) var startupStableIdRemapping: [String: String] = [:]
    /// True only on the single launch where the one-time `heal-orphan-album-tracks`
    /// migration actually flagged albumless rows (issue #144), so recovery runs
    /// once without defeating the user's scan cooldown on future launches.
    private(set) var didFlagOrphanAlbumsForRecoveryThisLaunch = false
    /// Database setup is synchronous, while the actor-isolated bookmark store
    /// is asynchronous. Bookmark consumers wait on this one startup task so
    /// path-based stable IDs and bookmark keys become visible together.
    private var externalBookmarkMigrationTask: Task<Void, Never>?

    static func sha256Hex(_ string: String) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        return digest.compactMap { String(format: "%02x", $0) }.joined()
    }

    static func generatePathStableId(forPath path: String) -> String {
        sha256Hex(canonicalPath(path))
    }

    static func standardizedPath(_ path: String) -> String {
        canonicalPath(path)
    }

    /// Directories Foundation itself treats as reachable under both spellings,
    /// because each is a symlink at the root: `/var` -> `/private/var`, and so on.
    private static let privatePrefixedRoots = ["/private/var", "/private/tmp", "/private/etc"]

    /// The one canonical spelling of a filesystem path, used for identity and
    /// for comparison.
    ///
    /// Deliberately more than `standardizedFileURL`. That call also strips a
    /// leading `/private`, but *only when the path resolves on disk at that
    /// moment* - it consults the filesystem. Verified directly:
    ///
    ///     /private/var/tmp            -> /var/tmp
    ///     /private/var/tmp/<missing>  -> /private/var/tmp/<missing>
    ///
    /// So the same file produced two spellings, and therefore two different
    /// "stable" IDs, depending only on whether the app could see it at the
    /// instant the ID was computed. An external file indexed before its
    /// security-scoped bookmark was ever opened hashed as `/private/var/...`;
    /// the same file at playback time, with the bookmark open and the bytes
    /// resident, hashed as `/var/...`. Each flip looked like the file had
    /// moved, re-keyed the row, and orphaned everything stored under the old
    /// ID - cached covers and lyrics most visibly, since unlike favourites and
    /// playlists those live outside the database and were not carried across.
    ///
    /// Stripping the prefix unconditionally makes the answer a pure function of
    /// the string, which is what "stable" has to mean here.
    static func canonicalPath(_ path: String) -> String {
        var canonical = URL(fileURLWithPath: path).standardizedFileURL.path

        for prefix in privatePrefixedRoots where canonical == prefix || canonical.hasPrefix(prefix + "/") {
            canonical.removeFirst("/private".count)
            break
        }

        return canonical
    }

    /// Returns the path below Documents for an iOS application data
    /// container. Keeping this structural (including the UUID component)
    /// avoids treating an arbitrary provider path containing `/Documents/`
    /// as one of this app's files.
    static func applicationContainerDocumentsRelativePath(forPath path: String) -> String? {
        let components = URL(fileURLWithPath: path).standardizedFileURL.pathComponents

        for documentsIndex in components.indices.reversed() where components[documentsIndex] == "Documents" {
            guard documentsIndex >= 4,
                  components[documentsIndex - 2] == "Application",
                  components[documentsIndex - 3] == "Data",
                  components[documentsIndex - 4] == "Containers",
                  UUID(uuidString: components[documentsIndex - 1]) != nil else {
                continue
            }

            return components.dropFirst(documentsIndex + 1).joined(separator: "/")
        }

        return nil
    }

    /// Returns the `.../Containers/Data/Application/<UUID>/Documents` root
    /// prefix for an iOS application data container path, if applicable.
    static func applicationContainerDocumentsRoot(forPath path: String) -> String? {
        let components = URL(fileURLWithPath: canonicalPath(path)).pathComponents

        for documentsIndex in components.indices.reversed() where components[documentsIndex] == "Documents" {
            guard documentsIndex >= 4,
                  components[documentsIndex - 2] == "Application",
                  components[documentsIndex - 3] == "Data",
                  components[documentsIndex - 4] == "Containers",
                  UUID(uuidString: components[documentsIndex - 1]) != nil else {
                continue
            }

            let rootComponents = components[0...documentsIndex]
            return NSString.path(withComponents: Array(rootComponents))
        }

        return nil
    }

    /// Resolves a path saved under an earlier app-container UUID into the
    /// current Documents directory while preserving its relative subpath.
    static func relocatedApplicationDocumentsURL(
        forStoredPath path: String,
        currentDocumentsURL: URL
    ) -> URL? {
        guard let relativePath = applicationContainerDocumentsRelativePath(forPath: path) else {
            return nil
        }

        let relocatedURL = relativePath.split(separator: "/").reduce(currentDocumentsURL.standardizedFileURL) {
            $0.appendingPathComponent(String($1))
        }.standardizedFileURL

        guard Self.standardizedPath(relocatedURL.path) != Self.standardizedPath(path) else { return nil }
        return relocatedURL
    }

    /// The file for a stored track path, followed into the current app
    /// container when the stored one no longer exists.
    ///
    /// iOS can move the app's data container - after an update, a restore,
    /// or any reinstall on a simulator - and stored paths still name the old
    /// one, so every song in the app's own Documents folder failed with "file
    /// not found" until the next cleanup pass repaired the rows. That pass
    /// still rewrites the database; this only makes playback work meanwhile.
    /// Paths outside the app's Documents (iCloud, bookmarked files) are
    /// returned unchanged.
    static func localFileURL(forStoredPath path: String) -> URL {
        // A song in a linked music folder is opened by path, but only under
        // the folder's security scope. Every reader - playback, artwork,
        // lyrics, analysis - comes through here, so this is the one place
        // that has to make sure the scope is open, including on the first
        // read after a relaunch.
        LinkedFolderStore.shared.ensureAccess(forPath: path)
        let url = URL(fileURLWithPath: path)
        guard !FileManager.default.fileExists(atPath: url.path),
              let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let relocatedURL = DatabaseManager.relocatedApplicationDocumentsURL(
                  forStoredPath: path,
                  currentDocumentsURL: documentsURL
              ),
              FileManager.default.fileExists(atPath: relocatedURL.path) else {
            return url
        }
        print("📍 Using relocated local file: \(relocatedURL.lastPathComponent)")
        return relocatedURL
    }

    private static func relativePath(_ path: String, inside rootPath: String) -> String? {
        let normalizedPath = standardizedPath(path)
        let normalizedRoot = standardizedPath(rootPath)
        guard normalizedPath == normalizedRoot || normalizedPath.hasPrefix(normalizedRoot + "/") else {
            return nil
        }
        guard normalizedPath != normalizedRoot else { return "" }
        return String(normalizedPath.dropFirst(normalizedRoot.count + 1))
    }

    /// Stable persistence identity for local folder playlists. The app's
    /// sandbox UUID changes on a device restore, while iCloud and external
    /// folder identities should continue to use their complete paths.
    static func folderPersistenceKey(forPath path: String) -> String {
        let normalizedPath = standardizedPath(path)
        let currentDocumentsPath = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first?.path

        guard let localRelativePath = currentDocumentsPath.flatMap({
            relativePath(normalizedPath, inside: $0)
        }) else { return normalizedPath }
        return "app-documents:\(localRelativePath)"
    }

    private static func legacyFolderPersistenceKey(forPath path: String) -> String? {
        applicationContainerDocumentsRelativePath(forPath: path).map {
            "app-documents:\($0)"
        }
    }

    private static func folderPath(
        _ storedPath: String,
        matchesPersistenceKey persistenceKey: String
    ) -> Bool {
        if folderPersistenceKey(forPath: storedPath) == persistenceKey {
            return true
        }

        // Only reinterpret a legacy application-container path when the path
        // being requested is known to be under Cosmos's current Documents
        // directory. External provider paths keep their absolute identity.
        guard persistenceKey.hasPrefix("app-documents:") else { return false }
        return legacyFolderPersistenceKey(forPath: storedPath) == persistenceKey
    }

    private init() {
        self.customDatabaseURL = nil
        self.customDocumentsURL = nil
        Perf.measure("Database open") {
            setupDatabaseWithRetry()
        }
    }

    /// Isolated database initializer for unit tests (e.g. simulating upgrades
    /// from earlier app versions or sandbox container UUID rotations).
    internal init(databaseURL: URL, currentDocumentsURL: URL? = nil) throws {
        self.customDatabaseURL = databaseURL
        self.customDocumentsURL = currentDocumentsURL
        try setupDatabase(isIsolatedTest: true)
    }

    /// In-memory database initializer matching the last-resort recovery fallback.
    internal init(inMemoryFallback: Bool) throws {
        self.customDatabaseURL = nil
        self.customDocumentsURL = nil
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        dbWriter = try DatabaseQueue(configuration: configuration)
        databaseInitializationFailureDescription = nil
        if inMemoryFallback {
            try createTables()
        }
    }

    private enum InitializationError: LocalizedError {
        case unavailable(String)

        var errorDescription: String? {
            switch self {
            case .unavailable(let reason):
                return "The music library database is unavailable: \(reason)"
            }
        }
    }

    private func requireDatabaseWriter() throws -> DatabaseWriter {
        guard let dbWriter else {
            throw InitializationError.unavailable(
                databaseInitializationFailureDescription ?? "database initialization did not complete"
            )
        }
        return dbWriter
    }

    private func setupDatabaseWithRetry() {
        var lastError: Error?

        for attempt in 1...maxRetries {
            do {
                try setupDatabase()
                print("✅ Database initialized successfully on attempt \(attempt)")
                return
            } catch {
                lastError = error
                print("⚠️ Database setup failed on attempt \(attempt)/\(maxRetries): \(error)")

                // setupDatabase may have opened a pool before table creation or
                // migration failed. Close that exact attempt before retrying so
                // no live connection or WAL lock survives into recovery.
                if let dbWriter {
                    do {
                        try dbWriter.writeWithoutTransaction { db in
                            _ = try db.checkpoint(.truncate)
                        }
                    } catch {
                        print("⚠️ Could not checkpoint failed database setup attempt: \(error)")
                    }
                    try? dbWriter.close()
                    self.dbWriter = nil
                }

                if attempt < maxRetries {
                    // Wait before retrying
                    Thread.sleep(forTimeInterval: Double(retryDelay) / 1_000_000_000.0)
                }
            }
        }

        guard let error = lastError else { return }

        if Self.isConfirmedDatabaseCorruption(error) {
            print("❌ Database setup failed with confirmed corruption after \(maxRetries) attempts. Attempting recovery...")
            attemptDatabaseRecovery(error: error)
        } else {
            // A lock, migration bug, permissions failure, or unavailable app
            // group is not corruption. Replacing the file in any of those cases
            // turns a recoverable startup problem into an apparently empty
            // library and can strand committed pages in the WAL.
            databaseInitializationFailureDescription = String(describing: error)
            if let dbWriter {
                try? dbWriter.close()
                self.dbWriter = nil
            }
            print("🛡️ Database setup failed without evidence of corruption; preserving the on-disk library: \(error)")
        }
    }

    private static func isConfirmedDatabaseCorruption(_ error: Error) -> Bool {
        guard let databaseError = error as? GRDB.DatabaseError else { return false }
        return databaseError.resultCode == .SQLITE_CORRUPT
            || databaseError.resultCode == .SQLITE_NOTADB
    }

    private func setupDatabase(isIsolatedTest: Bool = false) throws {
        let databaseURL = try customDatabaseURL ?? getDatabaseURL()

        // Use DatabasePool instead of DatabaseQueue to support concurrent reads
        // This is essential for CarPlay and other multi-threaded scenarios
        var configuration = Configuration()
        // The database lives in the app group container: holding a SQLite file
        // lock there while iOS suspends the process kills the app with
        // 0xdead10cc. DatabaseSuspensionCoordinator posts
        // Database.suspendNotification when the app is about to be suspended.
        if !isIsolatedTest {
            configuration.observesSuspensionNotifications = true
        }
        configuration.prepareDatabase { db in
            // Enable foreign key constraints
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }

        // Opening DatabasePool itself runs SQLite WAL recovery and acquires
        // file locks on the app-group database, and the startup migrations
        // below write to it. Ask iOS for background time BEFORE opening the
        // pool so a launch that backgrounds or suspends immediately is not
        // killed with 0xdead10cc mid-recovery or mid-transaction.
        let startupTaskToken: MainActorBackgroundTaskToken? = (!isIsolatedTest && Thread.isMainThread)
            ? MainActor.assumeIsolated { MainActorBackgroundTaskToken(name: "DatabaseStartup") }
            : nil
        defer {
            if let startupTaskToken {
                MainActor.assumeIsolated { startupTaskToken.end() }
            }
        }

        dbWriter = try DatabasePool(path: databaseURL.path, configuration: configuration)
        databaseInitializationFailureDescription = nil

        let migrationSignpost = Perf.begin("Database startup migrations")
        defer { Perf.end("Database startup migrations", migrationSignpost) }

        // After the startup migrations below (a main-queue hop, so they are
        // never interrupted): suspend the new database if the app is
        // already meant to be suspended.
        if !isIsolatedTest {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { DatabaseSuspensionCoordinator.shared.databaseDidOpen() }
            }
        }

        try Perf.measure("DB createTables") { try createTables() }
        try Perf.measure("DB migrateIfNeeded") { try migrateDatabaseIfNeeded(isIsolatedTest: isIsolatedTest) }

        // Relocate local app-container Documents paths synchronously BEFORE any
        // library scan runs. iOS rotates the sandbox container UUID on every app
        // update: relocating in place preserves `track.id` (Recently Added order),
        // audio analysis, favorites, playlists, and excluded-track tombstones.
        let currentDocsURL = customDocumentsURL
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        var harvestedPreviousContainerRoots: [String] = []
        if let currentDocsURL {
            do {
                harvestedPreviousContainerRoots = try Perf.measure("DB relocate app container") {
                    try relocateApplicationDocumentsPathsIfNeeded(
                        currentDocumentsURL: currentDocsURL
                    )
                }
            } catch {
                print("⚠️ App-container relocation failed (non-fatal): \(error)")
            }
        }

        // Propagate the final transitively-composed stable-ID remapping ONCE
        // after BOTH canonicalization and container relocation complete, so
        // 1.2.3-1.2.5 upgrades that undergo `/private/var -> /var -> new UUID`
        // map cleanly `A -> C` across exclusions, UserDefaults, bookmarks,
        // artwork, and lyrics without concurrent migration tasks racing.
        if !isIsolatedTest {
            if let currentDocsURL {
                DeleteSettings.relocateExcludedApplicationTracks(
                    currentDocumentsURL: currentDocsURL,
                    previousContainerRoots: harvestedPreviousContainerRoots,
                    stableIdRemapping: startupStableIdRemapping
                )
            }
            if !startupStableIdRemapping.isEmpty {
                Self.migrateLocalUserDefaultsStableIds(startupStableIdRemapping)
                migrateExternalFileBookmarkKeys(startupStableIdRemapping)
            }
        }

        // Split combined multi-artist rows ("A; B") left by the old parser
        // (issue #16), then heal libraries where deleted tracks left empty
        // artists/albums behind (issue #74). Both are idempotent and cheap,
        // and run every launch.
        do {
            try Perf.measure("DB split combined artists") { try migrateSplitCombinedArtistNames() }
        } catch {
            print("⚠️ Combined artist split migration failed (non-fatal): \(error)")
        }
        // After artists are split, merge albums that the old per-track-artist
        // keying broke apart (issue #81)
        do {
            try Perf.measure("DB merge split albums") { try migrateMergeSplitAlbums() }
        } catch {
            print("⚠️ Split album merge migration failed (non-fatal): \(error)")
        }
        do {
            try Perf.measure("DB orphan cleanup") { try cleanupOrphanedLibraryEntries() }
        } catch {
            print("⚠️ Orphaned library cleanup failed (non-fatal): \(error)")
        }
    }

    private func attemptDatabaseRecovery(error: Error) {
        print("🔧 Attempting database recovery...")

        do {
            let databaseURL = try getDatabaseURL()
            let backupDirectory = databaseURL.deletingLastPathComponent()
                .appendingPathComponent(
                    "cosmos_music_backup_\(Int(Date().timeIntervalSince1970))",
                    isDirectory: true
                )

            // Flush everything SQLite can still read, then close every pooled
            // connection before touching the files. A failed checkpoint is
            // expected for genuinely corrupt databases; preserving all three
            // files below still keeps any recoverable WAL pages with the backup.
            if let dbWriter {
                do {
                    try dbWriter.writeWithoutTransaction { db in
                        _ = try db.checkpoint(.truncate)
                    }
                } catch {
                    print("⚠️ Could not checkpoint corrupt database before backup: \(error)")
                }
                try dbWriter.close()
                self.dbWriter = nil
            }

            try FileManager.default.createDirectory(
                at: backupDirectory,
                withIntermediateDirectories: false
            )

            var sourceFiles: [URL] = []
            for suffix in ["", "-wal", "-shm"] {
                let sourceURL = URL(fileURLWithPath: databaseURL.path + suffix)
                guard FileManager.default.fileExists(atPath: sourceURL.path) else { continue }
                let destinationURL = backupDirectory.appendingPathComponent(sourceURL.lastPathComponent)
                try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
                sourceFiles.append(sourceURL)
            }

            guard !sourceFiles.isEmpty else {
                throw InitializationError.unavailable("no database files were available to back up")
            }
            // Do not remove anything until the complete SQLite file set has a
            // recoverable copy. If a removal then fails, recovery aborts and the
            // complete backup remains available.
            for sourceURL in sourceFiles {
                try FileManager.default.removeItem(at: sourceURL)
            }
            print("📦 Backed up corrupt SQLite file set to: \(backupDirectory.path)")

            // Create a fresh database only after confirmed corruption and a
            // complete move of every SQLite sidecar that still exists.
            try setupDatabase()
            print("✅ Database recovery successful - created fresh database")
        } catch {
            // Last resort: create an in-memory database to prevent crashes
            print("❌ Database recovery failed: \(error)")
            print("⚠️ Creating in-memory database as fallback")

            do {
                var configuration = Configuration()
                configuration.prepareDatabase { db in
                    try db.execute(sql: "PRAGMA foreign_keys = ON")
                }

                // Create in-memory database
                dbWriter = try DatabaseQueue(configuration: configuration)
                databaseInitializationFailureDescription = nil
                try createTables()
                print("✅ In-memory database created successfully")
            } catch {
                // Absolute last resort - this should never happen
                fatalError("Critical error: Unable to initialize any database: \(error)")
            }
        }
    }

    private func getDatabaseURL() throws -> URL {
        // Try to use app group container first for sharing with Siri extension
        if let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.dev.clq.Cosmos-Music-Player") {
            return containerURL.appendingPathComponent("cosmos_music.db")
        } else {
            // Fallback to documents directory
            let documentsPath = FileManager.default.urls(for: .documentDirectory,
                                                       in: .userDomainMask).first!
            return documentsPath.appendingPathComponent("MusicLibrary.sqlite")
        }
    }

    private func createTables() throws {
        let dbWriter = try requireDatabaseWriter()
        try dbWriter.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS artist (
                    id INTEGER PRIMARY KEY,
                    name TEXT NOT NULL COLLATE NOCASE
                )
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS album (
                    id INTEGER PRIMARY KEY,
                    artist_id INTEGER REFERENCES artist(id) ON DELETE CASCADE,
                    title TEXT NOT NULL COLLATE NOCASE,
                    year INTEGER,
                    album_artist TEXT COLLATE NOCASE
                )
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS track (
                    id INTEGER PRIMARY KEY,
                    stable_id TEXT NOT NULL UNIQUE,
                    album_id INTEGER REFERENCES album(id) ON DELETE SET NULL,
                    artist_id INTEGER REFERENCES artist(id) ON DELETE SET NULL,
                    title TEXT NOT NULL COLLATE NOCASE,
                    track_no INTEGER,
                    disc_no INTEGER,
                    duration_ms INTEGER,
                    sample_rate INTEGER,
                    bit_depth INTEGER,
                    channels INTEGER,
                    path TEXT NOT NULL,
                    file_size INTEGER,
                    modification_date INTEGER,
                    replaygain_track_gain REAL,
                    replaygain_album_gain REAL,
                    replaygain_track_peak REAL,
                    replaygain_album_peak REAL,
                    has_embedded_art INTEGER DEFAULT 0,
                    genre TEXT COLLATE NOCASE,
                    bpm INTEGER,
                    year INTEGER,
                    tag_refresh_pending INTEGER NOT NULL DEFAULT 0,
                    analyzed_energy REAL,
                    analyzed_brightness REAL,
                    analyzed_tempo REAL,
                    analyzed_at INTEGER,
                    artwork_path TEXT
                )
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS track_artist (
                    track_stable_id TEXT NOT NULL,
                    artist_id INTEGER NOT NULL REFERENCES artist(id) ON DELETE CASCADE,
                    position INTEGER NOT NULL,
                    PRIMARY KEY (track_stable_id, artist_id)
                )
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS album_artist_link (
                    album_id INTEGER NOT NULL REFERENCES album(id) ON DELETE CASCADE,
                    artist_id INTEGER NOT NULL REFERENCES artist(id) ON DELETE CASCADE,
                    position INTEGER NOT NULL,
                    PRIMARY KEY (album_id, artist_id)
                )
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS favorite (
                    track_stable_id TEXT PRIMARY KEY
                )
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS playlist (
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
                )
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS one_time_migration (
                    name TEXT PRIMARY KEY
                )
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS playlist_item (
                    playlist_id INTEGER REFERENCES playlist(id) ON DELETE CASCADE,
                    position INTEGER NOT NULL,
                    track_stable_id TEXT NOT NULL,
                    PRIMARY KEY (playlist_id, position)
                )
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS deleted_folder_playlist (
                    folder_path TEXT PRIMARY KEY,
                    deleted_at INTEGER NOT NULL
                )
            """)

            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_track_album ON track(album_id)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_track_artist ON track(artist_id)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_track_artist_artist ON track_artist(artist_id)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_track_artist_track ON track_artist(track_stable_id)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_album_artist_link_artist ON album_artist_link(artist_id)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_album_artist_link_album ON album_artist_link(album_id)")
            // Per-import lookups: path duplicate check and stale-duplicate prefilter
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_track_path ON track(path)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_track_dup_check ON track(artist_id, duration_ms, file_size)")
            // Created by the genre migration below rather than here: on an
            // existing database this statement runs before that migration has
            // added the column, and would fail.

            // EQ Tables
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS eq_preset (
                    id INTEGER PRIMARY KEY,
                    name TEXT NOT NULL UNIQUE,
                    is_built_in INTEGER DEFAULT 0,
                    is_active INTEGER DEFAULT 0,
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL
                )
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS eq_band (
                    id INTEGER PRIMARY KEY,
                    preset_id INTEGER NOT NULL REFERENCES eq_preset(id) ON DELETE CASCADE,
                    frequency REAL NOT NULL,
                    gain REAL NOT NULL DEFAULT 0.0,
                    bandwidth REAL NOT NULL DEFAULT 0.5,
                    band_index INTEGER NOT NULL
                )
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS eq_settings (
                    id INTEGER PRIMARY KEY,
                    is_enabled INTEGER DEFAULT 0,
                    active_preset_id INTEGER REFERENCES eq_preset(id) ON DELETE SET NULL,
                    global_gain REAL DEFAULT 0.0,
                    reverb_enabled INTEGER NOT NULL DEFAULT 0,
                    reverb_preset TEXT NOT NULL DEFAULT 'mediumRoom',
                    reverb_wet_dry_mix REAL NOT NULL DEFAULT 25.0,
                    auto_switch_by_device INTEGER NOT NULL DEFAULT 0,
                    fallback_profile_json TEXT,
                    updated_at INTEGER NOT NULL
                )
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS eq_audio_device (
                    id INTEGER PRIMARY KEY,
                    device_key TEXT NOT NULL UNIQUE,
                    name TEXT NOT NULL,
                    port_kind TEXT NOT NULL,
                    match_scope TEXT NOT NULL,
                    port_uid TEXT,
                    is_custom INTEGER NOT NULL DEFAULT 0,
                    last_connected_at INTEGER,
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL
                )
            """)

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS eq_device_profile (
                    id INTEGER PRIMARY KEY,
                    device_id INTEGER NOT NULL UNIQUE REFERENCES eq_audio_device(id) ON DELETE CASCADE,
                    is_enabled INTEGER NOT NULL DEFAULT 1,
                    eq_enabled INTEGER NOT NULL DEFAULT 1,
                    preset_id INTEGER REFERENCES eq_preset(id) ON DELETE SET NULL,
                    global_gain REAL NOT NULL DEFAULT 0.0,
                    reverb_enabled INTEGER NOT NULL DEFAULT 0,
                    reverb_preset TEXT NOT NULL DEFAULT 'mediumRoom',
                    reverb_wet_dry_mix REAL NOT NULL DEFAULT 25.0,
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL
                )
            """)

            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_eq_band_preset ON eq_band(preset_id)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_eq_band_index ON eq_band(band_index)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_eq_audio_device_uid ON eq_audio_device(port_uid)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_eq_device_profile_device ON eq_device_profile(device_id)")

            // Migration: Add last_played_at column if it doesn't exist
            do {
                try db.execute(sql: """
                    ALTER TABLE playlist ADD COLUMN last_played_at INTEGER DEFAULT 0
                """)
                print("✅ Database: Added last_played_at column to playlist table")
            } catch {
                // Column may already exist, which is fine
                print("ℹ️ Database migration: last_played_at column already exists or migration failed: \(error)")
            }

            // Migration: Add preset_type column to eq_preset if it doesn't exist
            do {
                try db.execute(sql: """
                    ALTER TABLE eq_preset ADD COLUMN preset_type TEXT DEFAULT 'imported'
                """)
                print("✅ Database: Added preset_type column to eq_preset table")
            } catch {
                // Column may already exist, which is fine
                print("ℹ️ Database migration: preset_type column already exists or migration failed: \(error)")
            }
        }
    }

    private func migrateDatabaseIfNeeded(isIsolatedTest: Bool = false) throws {
        var stableIdRemapping: [String: String] = [:]

        try write { db in
            // Migration: Add folder sync columns to playlist table
            do {
                try db.execute(sql: "ALTER TABLE playlist ADD COLUMN folder_path TEXT")
                print("✅ Database: Added folder_path column to playlist table")
            } catch {
                // Column may already exist, which is fine
                print("ℹ️ Database migration: folder_path column already exists or migration failed: \(error)")
            }

            do {
                try db.execute(sql: "ALTER TABLE playlist ADD COLUMN is_folder_synced BOOLEAN DEFAULT 0")
                print("✅ Database: Added is_folder_synced column to playlist table")
            } catch {
                // Column may already exist, which is fine
                print("ℹ️ Database migration: is_folder_synced column already exists or migration failed: \(error)")
            }

            do {
                try db.execute(sql: "ALTER TABLE playlist ADD COLUMN last_folder_sync INTEGER")
                print("✅ Database: Added last_folder_sync column to playlist table")
            } catch {
                // Column may already exist, which is fine
                print("ℹ️ Database migration: last_folder_sync column already exists or migration failed: \(error)")
            }

            // Additive and nullable for compatibility with every existing
            // library. NULL means "not fingerprinted yet" and causes a
            // one-time metadata refresh; no existing rows or relationships
            // are rewritten by this migration.
            if try !db.columns(in: "track").contains(where: { $0.name == "modification_date" }) {
                try db.execute(sql: "ALTER TABLE track ADD COLUMN modification_date INTEGER")
                print("✅ Database: Added modification_date column to track table")
            } else {
                print("ℹ️ Database migration: modification_date column already exists")
            }

            // Genre, BPM and year: additive and nullable, like
            // modification_date above. genre is NOCASE so "rock" and "Rock"
            // group together, matching how artist and album titles compare.
            //
            // Rows that predate these columns cannot be told apart from
            // genuinely untagged ones by their NULLs alone, so they are
            // flagged with tag_refresh_pending instead. The indexer re-parses
            // a flagged row once - through the same in-place refresh a changed
            // file gets, so stable IDs, favorites and playlists are untouched -
            // and upsertTrack clears the flag. The flag is set only in the
            // transaction that adds the column, so this runs once per database;
            // fresh databases get the column from CREATE TABLE with every row
            // at 0. Not mapped onto Track: nothing outside the scan needs it,
            // and GRDB's update leaves unmapped columns alone.
            let existingTrackColumns = Set(try db.columns(in: "track").map(\.name))
            for (column, definition) in [("genre", "TEXT COLLATE NOCASE"), ("bpm", "INTEGER"), ("year", "INTEGER")]
            where !existingTrackColumns.contains(column) {
                try db.execute(sql: "ALTER TABLE track ADD COLUMN \(column) \(definition)")
                print("✅ Database: Added \(column) column to track table")
            }
            if !existingTrackColumns.contains("tag_refresh_pending") {
                try db.execute(sql: "ALTER TABLE track ADD COLUMN tag_refresh_pending INTEGER NOT NULL DEFAULT 0")
                try db.execute(sql: "UPDATE track SET tag_refresh_pending = 1")
                print("✅ Database: Flagged \(db.changesCount) existing track(s) for a one-time genre/BPM/year refresh")
            }
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_track_genre ON track(genre)")

            // On-device audio analysis (`AudioAnalyzer`): additive and
            // nullable like the columns above. NULL analyzed_at means "not
            // listened to yet", which is every existing row - exactly what
            // the background analysis should pick up, so no flag is needed.
            for (column, definition) in [("analyzed_energy", "REAL"), ("analyzed_brightness", "REAL"),
                                         ("analyzed_tempo", "REAL"), ("analyzed_at", "INTEGER")]
            where !existingTrackColumns.contains(column) {
                try db.execute(sql: "ALTER TABLE track ADD COLUMN \(column) \(definition)")
                print("✅ Database: Added \(column) column to track table")
            }

            // Folder artwork (cover.jpg next to the files): additive and
            // nullable. NULL is "no folder cover known", which every existing
            // row is until the next scan's folder-artwork pass looks.
            if !existingTrackColumns.contains("artwork_path") {
                try db.execute(sql: "ALTER TABLE track ADD COLUMN artwork_path TEXT")
                print("✅ Database: Added artwork_path column to track table")
            }

            // Reverb & per-device auto-switch columns in eq_settings: additive with
            // safe defaults so existing rows upgrade seamlessly.
            let existingEQSettingsColumns = Set(try db.columns(in: "eq_settings").map(\.name))
            for (column, definition) in [
                ("reverb_enabled", "INTEGER NOT NULL DEFAULT 0"),
                ("reverb_preset", "TEXT NOT NULL DEFAULT 'mediumRoom'"),
                ("reverb_wet_dry_mix", "REAL NOT NULL DEFAULT 25.0"),
                ("auto_switch_by_device", "INTEGER NOT NULL DEFAULT 0"),
                ("fallback_profile_json", "TEXT")
            ] where !existingEQSettingsColumns.contains(column) {
                try db.execute(sql: "ALTER TABLE eq_settings ADD COLUMN \(column) \(definition)")
                print("✅ Database: Added \(column) column to eq_settings table")
            }

            // Albums split per track artist (issue #118): M4A album artists
            // and the Compilation flag were never read, so a compilation or
            // an album with guest artists became one album per artist. Their
            // files are unchanged, so nothing would re-read them; flag the
            // songs of every album whose title another album shares for the
            // same one-time tag refresh as the genre backfill above. The
            // re-parse moves them onto one album and the scan's orphan
            // cleanup drops the emptied ones. Once per database, recorded in
            // one_time_migration.
            try db.execute(sql: "CREATE TABLE IF NOT EXISTS one_time_migration (name TEXT PRIMARY KEY)")
            let albumRegroupDone = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM one_time_migration WHERE name = 'album-artist-regroup')"
            ) ?? false
            if !albumRegroupDone {
                try db.execute(sql: """
                    UPDATE track SET tag_refresh_pending = 1
                    WHERE album_id IN (
                        SELECT id FROM album WHERE title IN (
                            SELECT title FROM album GROUP BY title HAVING COUNT(*) > 1
                        )
                    )
                """)
                print("✅ Database: Flagged \(db.changesCount) track(s) of split albums for a one-time regroup")
                try db.execute(sql: "INSERT OR IGNORE INTO one_time_migration (name) VALUES ('album-artist-regroup')")
            }

            // ReplayGain in MP3 (ID3 TXXX) and M4A/AAC (iTunes freeform)
            // tags was never read - only FLAC and the SFB formats had it -
            // so volume levelling left those songs alone. Their files are
            // unchanged, so flag the rows that have no gain at all for the
            // same one-time tag refresh. Songs that genuinely carry no
            // ReplayGain are re-read once and stay as they are. Once per
            // database, recorded in one_time_migration.
            let replayGainBackfillDone = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM one_time_migration WHERE name = 'mp3-m4a-replaygain')"
            ) ?? false
            if !replayGainBackfillDone {
                try db.execute(sql: """
                    UPDATE track SET tag_refresh_pending = 1
                    WHERE replaygain_track_gain IS NULL
                      AND replaygain_album_gain IS NULL
                      AND (path LIKE '%.mp3' OR path LIKE '%.m4a' OR path LIKE '%.aac')
                """)
                print("✅ Database: Flagged \(db.changesCount) MP3/AAC track(s) for a one-time ReplayGain read")
                try db.execute(sql: "INSERT OR IGNORE INTO one_time_migration (name) VALUES ('mp3-m4a-replaygain')")
            }

            // Heal libraries affected by the earlier orphan-artist cascade bug
            // where deleting an album-owner artist set track.album_id = NULL
            // (issue #144): flag any albumless tracks for one-time tag refresh.
            let orphanAlbumHealDone = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM one_time_migration WHERE name = 'heal-orphan-album-tracks')"
            ) ?? false
            if !orphanAlbumHealDone {
                try db.execute(sql: """
                    UPDATE track SET tag_refresh_pending = 1
                    WHERE album_id IS NULL
                """)
                if db.changesCount > 0 {
                    self.didFlagOrphanAlbumsForRecoveryThisLaunch = true
                    print("✅ Database: Flagged \(db.changesCount) albumless track(s) for album recovery")
                }
                try db.execute(sql: "INSERT OR IGNORE INTO one_time_migration (name) VALUES ('heal-orphan-album-tracks')")
            }

            // Migration: Add custom_cover_image_path column to playlist table
            do {
                try db.execute(sql: "ALTER TABLE playlist ADD COLUMN custom_cover_image_path TEXT")
                print("✅ Database: Added custom_cover_image_path column to playlist table")
            } catch {
                // Column may already exist, which is fine
                print("ℹ️ Database migration: custom_cover_image_path column already exists or migration failed: \(error)")
            }

            // Migration: Create deleted_folder_playlist table to prevent recreation of deleted folder playlists
            do {
                try db.execute(sql: """
                    CREATE TABLE IF NOT EXISTS deleted_folder_playlist (
                        folder_path TEXT PRIMARY KEY,
                        deleted_at INTEGER NOT NULL
                    )
                """)
                print("✅ Database: Created deleted_folder_playlist table")
            } catch {
                print("ℹ️ Database migration: deleted_folder_playlist table already exists or migration failed: \(error)")
            }

            do {
                try db.execute(sql: """
                    CREATE TABLE IF NOT EXISTS track_artist (
                        track_stable_id TEXT NOT NULL,
                        artist_id INTEGER NOT NULL REFERENCES artist(id) ON DELETE CASCADE,
                        position INTEGER NOT NULL,
                        PRIMARY KEY (track_stable_id, artist_id)
                    )
                """)
                try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_track_artist_artist ON track_artist(artist_id)")
                try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_track_artist_track ON track_artist(track_stable_id)")
                try db.execute(sql: """
                    INSERT OR IGNORE INTO track_artist (track_stable_id, artist_id, position)
                    SELECT stable_id, artist_id, 0
                    FROM track
                    WHERE artist_id IS NOT NULL
                """)
                print("✅ Database: Created/backfilled track_artist table")
            } catch {
                print("⚠️ Database migration: track_artist table setup failed: \(error)")
            }

            do {
                try db.execute(sql: """
                    CREATE TABLE IF NOT EXISTS album_artist_link (
                        album_id INTEGER NOT NULL REFERENCES album(id) ON DELETE CASCADE,
                        artist_id INTEGER NOT NULL REFERENCES artist(id) ON DELETE CASCADE,
                        position INTEGER NOT NULL,
                        PRIMARY KEY (album_id, artist_id)
                    )
                """)
                try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_album_artist_link_artist ON album_artist_link(artist_id)")
                try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_album_artist_link_album ON album_artist_link(album_id)")
                try db.execute(sql: """
                    INSERT OR IGNORE INTO album_artist_link (album_id, artist_id, position)
                    SELECT id, artist_id, 0
                    FROM album
                    WHERE artist_id IS NOT NULL
                """)
                print("✅ Database: Created/backfilled album_artist_link table")
            } catch {
                print("⚠️ Database migration: album_artist_link table setup failed: \(error)")
            }

            // Unified canonical-path deduplication and stable-ID walk.
            // Gated on PRAGMA user_version = 2 (or any remaining /private/ path)
            // so upgrading from 1.2.3, 1.2.4, 1.2.5, 1.3.0, or 1.3.1 converges
            // in one clean pass while preserving the oldest track.id (Recently
            // Added order) and analyzed_* fields.
            let identityMigrationVersion = 2
            let storedIdentityVersion = (try? Int.fetchOne(db, sql: "PRAGMA user_version")) ?? 0
            let hasLegacyPrivatePaths = (try? Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM track WHERE path LIKE '/private/%')"
            )) ?? false

            if storedIdentityVersion < identityMigrationVersion || hasLegacyPrivatePaths {
                do {
                    let allTracks = try Track.fetchAll(db)
                    let groupedByCanonicalPath = Dictionary(grouping: allTracks, by: { track in
                        Self.canonicalPath(track.path)
                    })

                    var normalizedPathCount = 0
                    var mergedDuplicateCount = 0
                    var updatedIdCount = 0

                    for (canonicalPath, group) in groupedByCanonicalPath {
                        let canonicalStableId = Self.generatePathStableId(forPath: canonicalPath)

                        // Preserve the oldest row (lowest id) so Recently Added
                        // order (track.id DESC) never scrambles on upgrade.
                        let sorted = group.sorted { ($0.id ?? Int64.max) < ($1.id ?? Int64.max) }
                        guard var survivor = sorted.first else { continue }

                        // Carry over audio analysis / artwork_path from any duplicate
                        // if the oldest row lacked them.
                        var survivorMetadataUpdated = false
                        for duplicate in sorted.dropFirst() {
                            if survivor.analyzedAt == nil, duplicate.analyzedAt != nil {
                                survivor.analyzedEnergy = duplicate.analyzedEnergy
                                survivor.analyzedBrightness = duplicate.analyzedBrightness
                                survivor.analyzedTempo = duplicate.analyzedTempo
                                survivor.analyzedAt = duplicate.analyzedAt
                                survivorMetadataUpdated = true
                            }
                            if survivor.artworkPath == nil, let art = duplicate.artworkPath {
                                survivor.artworkPath = art
                                survivorMetadataUpdated = true
                            }
                            if duplicate.stableId != canonicalStableId {
                                try self.mergeTrackReferences(db: db, from: duplicate.stableId, to: canonicalStableId)
                                stableIdRemapping[duplicate.stableId] = canonicalStableId
                            }
                            try Track.filter(Column("id") == duplicate.id).deleteAll(db)
                            mergedDuplicateCount += 1
                        }

                        // Check if any *other* row outside this path group already
                        // holds canonicalStableId (shouldn't happen, but guard
                        // against UNIQUE violation before updating survivor).
                        if survivor.stableId != canonicalStableId {
                            let existingOtherId = try Int64.fetchOne(
                                db,
                                sql: "SELECT id FROM track WHERE stable_id = ? AND id IS NOT ?",
                                arguments: [canonicalStableId, survivor.id]
                            )
                            if existingOtherId != nil {
                                try self.mergeTrackReferences(db: db, from: survivor.stableId, to: canonicalStableId)
                                stableIdRemapping[survivor.stableId] = canonicalStableId
                                try Track.filter(Column("id") == survivor.id).deleteAll(db)
                                mergedDuplicateCount += 1
                                continue
                            }

                            let oldSurvivorStableId = survivor.stableId
                            survivor.stableId = canonicalStableId
                            survivor.path = canonicalPath
                            try survivor.update(db)
                            try self.mergeTrackReferences(db: db, from: oldSurvivorStableId, to: canonicalStableId)
                            stableIdRemapping[oldSurvivorStableId] = canonicalStableId
                            updatedIdCount += 1
                            if oldSurvivorStableId != canonicalStableId {
                                normalizedPathCount += 1
                            }
                        } else if survivor.path != canonicalPath || survivorMetadataUpdated {
                            if survivor.path != canonicalPath {
                                normalizedPathCount += 1
                            }
                            survivor.path = canonicalPath
                            try survivor.update(db)
                        }
                    }

                    if normalizedPathCount > 0 {
                        print("✅ Database: Normalised \(normalizedPathCount) stored track path(s)")
                    }
                    if mergedDuplicateCount > 0 {
                        print("✅ Database: Merged \(mergedDuplicateCount) duplicate track row(s)")
                    }
                    if updatedIdCount > 0 {
                        print("✅ Database: Migrated \(updatedIdCount) stable IDs to canonical path-based IDs")
                    }

                    try db.execute(sql: "PRAGMA user_version = \(identityMigrationVersion)")
                } catch {
                    print("⚠️ Database migration: Canonical identity migration failed: \(error)")
                }
            }

            // Add UNIQUE constraint to stable_id to prevent duplicates
            do {
                try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS idx_track_stable_id ON track(stable_id)")
                print("✅ Database: Created UNIQUE index on track.stable_id")
            } catch {
                print("⚠️ Database migration: Failed to create UNIQUE index on stable_id: \(error)")
            }

            // Clean up any pre-existing duplicate playlist entries before enforcing
            // uniqueness (issue #149 / PR #151), keeping the lowest position and
            // compacting positions safely on any affected playlist.
            do {
                let affectedPlaylistIds = try Int64.fetchAll(db, sql: """
                    SELECT DISTINCT p.playlist_id
                    FROM playlist_item AS p
                    WHERE EXISTS (
                        SELECT 1 FROM playlist_item AS earlier
                        WHERE earlier.playlist_id = p.playlist_id
                          AND earlier.track_stable_id = p.track_stable_id
                          AND (
                              earlier.position < p.position
                              OR (earlier.position = p.position AND earlier.rowid < p.rowid)
                          )
                    )
                """)

                if !affectedPlaylistIds.isEmpty {
                    try db.execute(sql: """
                        DELETE FROM playlist_item AS p
                        WHERE EXISTS (
                            SELECT 1 FROM playlist_item AS earlier
                            WHERE earlier.playlist_id = p.playlist_id
                              AND earlier.track_stable_id = p.track_stable_id
                              AND (
                                  earlier.position < p.position
                                  OR (earlier.position = p.position AND earlier.rowid < p.rowid)
                              )
                        )
                    """)

                    for playlistId in affectedPlaylistIds {
                        try self.compactPlaylistPositions(playlistId: playlistId, in: db)
                    }
                    print("✅ Database: Deduplicated playlist_item rows in \(affectedPlaylistIds.count) playlist(s)")
                }

                try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS idx_playlist_item_unique_track ON playlist_item(playlist_id, track_stable_id)")
                print("✅ Database: Created UNIQUE index on playlist_item(playlist_id, track_stable_id)")
            } catch {
                print("⚠️ Database migration: Failed to enforce unique playlist_item index: \(error)")
            }
        }

        if !stableIdRemapping.isEmpty {
            mergeStartupRemapping(stableIdRemapping)
        }
    }

    /// Composes `newMap` into `startupStableIdRemapping` transitively so
    /// multi-hop migrations (e.g. `/private/var/<oldUUID>` -> `/var/<oldUUID>`
    /// -> `/var/<newUUID>`) always resolve every old ID to its final live ID.
    private func mergeStartupRemapping(_ newMap: [String: String]) {
        guard !newMap.isEmpty else { return }
        for (existingOld, existingTarget) in Array(startupStableIdRemapping) {
            if let chainedTarget = newMap[existingTarget] {
                startupStableIdRemapping[existingOld] = chainedTarget
            }
        }
        for (oldId, newId) in newMap where oldId != newId {
            var resolvedTarget = newId
            var visited: Set<String> = [oldId]
            while let next = newMap[resolvedTarget], visited.insert(resolvedTarget).inserted {
                resolvedTarget = next
            }
            startupStableIdRemapping[oldId] = resolvedTarget
        }
    }

    /// Whether any track row is flagged for a one-time metadata backfill or
    /// orphan-album recovery pass.
    func hasPendingTagRefresh() -> Bool {
        (try? read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM track WHERE tag_refresh_pending != 0)") ?? false
        }) ?? false
    }

    /// Synchronously relocates stored local app-container `Documents/` paths
    /// after an iOS app update or restore rotates the sandbox container UUID.
    /// Updating rows in place BEFORE any library scan runs preserves `track.id`
    /// (Recently Added order), audio analysis, favorites, playlists, and
    /// excluded-track tombstones. Returns any previous container roots observed.
    @discardableResult
    private func relocateApplicationDocumentsPathsIfNeeded(
        currentDocumentsURL: URL
    ) throws -> [String] {
        let currentDocsCanonical = Self.canonicalPath(currentDocumentsURL.path)
        var remapping: [String: String] = [:]
        var previousRoots: Set<String> = []
        var relocatedTrackCount = 0
        var relocatedPlaylistCount = 0

        try write { db in
            // 1. Harvest any older app-container roots from tracks, playlists, and tombstones
            // BEFORE modifying paths so legacy 1.2.3-1.2.5 flat exclusions can still match.
            let candidateTracks = try Track
                .filter(Column("path").like("%/Containers/Data/Application/%/Documents/%"))
                .fetchAll(db)

            for track in candidateTracks {
                if let root = Self.applicationContainerDocumentsRoot(forPath: track.path),
                   root != currentDocsCanonical {
                    previousRoots.insert(root)
                }
            }

            let candidatePlaylists = try Playlist
                .filter(Column("folder_path").like("%/Containers/Data/Application/%/Documents/%"))
                .fetchAll(db)
            for playlist in candidatePlaylists {
                if let fp = playlist.folderPath,
                   let root = Self.applicationContainerDocumentsRoot(forPath: fp),
                   root != currentDocsCanonical {
                    previousRoots.insert(root)
                }
            }

            let deletedFolderPaths = try String.fetchAll(
                db,
                sql: "SELECT folder_path FROM deleted_folder_playlist WHERE folder_path LIKE '%/Containers/Data/Application/%/Documents/%'"
            )
            for fp in deletedFolderPaths {
                if let root = Self.applicationContainerDocumentsRoot(forPath: fp),
                   root != currentDocsCanonical {
                    previousRoots.insert(root)
                }
            }

            let fileManager = FileManager.default

            // 2. Relocate track rows in place (preserving track.id / Recently Added order).
            for var track in candidateTracks {
                guard let relocatedURL = Self.relocatedApplicationDocumentsURL(
                    forStoredPath: track.path,
                    currentDocumentsURL: currentDocumentsURL
                ) else { continue }

                let relocatedPath = Self.canonicalPath(relocatedURL.path)
                guard fileManager.fileExists(atPath: relocatedPath) else { continue }

                let oldStableId = track.stableId
                let newStableId = Self.generatePathStableId(forPath: relocatedPath)

                // Also relocate artwork_path if it pointed into the old app container.
                var relocatedArtworkPath = track.artworkPath
                if let oldArt = track.artworkPath,
                   let newArtURL = Self.relocatedApplicationDocumentsURL(
                       forStoredPath: oldArt,
                       currentDocumentsURL: currentDocumentsURL
                   ) {
                    let candidateArt = Self.canonicalPath(newArtURL.path)
                    if fileManager.fileExists(atPath: candidateArt) {
                        relocatedArtworkPath = candidateArt
                    }
                }

                if oldStableId != newStableId,
                   var existingNew = try Track.filter(Column("stable_id") == newStableId).fetchOne(db) {
                    // A scan before this fix may have already inserted a duplicate under
                    // the new UUID. Keep whichever row has the older (lower) id so
                    // Recently Added order is preserved, while keeping analyzed_* data.
                    let oldId = track.id ?? Int64.max
                    let newId = existingNew.id ?? Int64.max
                    if oldId < newId {
                        if track.analyzedAt == nil, existingNew.analyzedAt != nil {
                            track.analyzedEnergy = existingNew.analyzedEnergy
                            track.analyzedBrightness = existingNew.analyzedBrightness
                            track.analyzedTempo = existingNew.analyzedTempo
                            track.analyzedAt = existingNew.analyzedAt
                        }
                        try self.mergeTrackReferences(db: db, from: oldStableId, to: newStableId)
                        try Track.filter(Column("id") == existingNew.id).deleteAll(db)
                        track.stableId = newStableId
                        track.path = relocatedPath
                        track.artworkPath = relocatedArtworkPath ?? existingNew.artworkPath
                        try track.update(db)
                    } else {
                        if existingNew.analyzedAt == nil, track.analyzedAt != nil {
                            existingNew.analyzedEnergy = track.analyzedEnergy
                            existingNew.analyzedBrightness = track.analyzedBrightness
                            existingNew.analyzedTempo = track.analyzedTempo
                            existingNew.analyzedAt = track.analyzedAt
                        }
                        existingNew.path = relocatedPath
                        existingNew.artworkPath = existingNew.artworkPath ?? relocatedArtworkPath
                        try existingNew.update(db)
                        try self.mergeTrackReferences(db: db, from: oldStableId, to: newStableId)
                        try Track.filter(Column("id") == track.id).deleteAll(db)
                    }
                    remapping[oldStableId] = newStableId
                    relocatedTrackCount += 1
                } else {
                    track.stableId = newStableId
                    track.path = relocatedPath
                    track.artworkPath = relocatedArtworkPath
                    try track.update(db)
                    if oldStableId != newStableId {
                        try self.mergeTrackReferences(db: db, from: oldStableId, to: newStableId)
                        remapping[oldStableId] = newStableId
                    }
                    relocatedTrackCount += 1
                }
            }

            // 3. Relocate folder-synced playlists even when autoCreateFolderPlaylists is off.
            for var playlist in candidatePlaylists {
                guard let oldFolderPath = playlist.folderPath,
                      let relocatedFolder = Self.relocatedApplicationDocumentsURL(
                          forStoredPath: oldFolderPath,
                          currentDocumentsURL: currentDocumentsURL
                      ) else { continue }
                let newFolderPath = Self.canonicalPath(relocatedFolder.path)
                guard fileManager.fileExists(atPath: newFolderPath) else { continue }
                playlist.folderPath = newFolderPath
                try playlist.update(db)
                relocatedPlaylistCount += 1
            }

            // 4. Relocate deleted_folder_playlist tombstones so previously deleted
            // folder playlists do not resurrect after an app-container UUID rotation.
            for oldDeletedFolderPath in deletedFolderPaths {
                guard let relocatedFolder = Self.relocatedApplicationDocumentsURL(
                    forStoredPath: oldDeletedFolderPath,
                    currentDocumentsURL: currentDocumentsURL
                ) else { continue }
                let newDeletedFolderPath = Self.canonicalPath(relocatedFolder.path)
                guard newDeletedFolderPath != oldDeletedFolderPath else { continue }
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO deleted_folder_playlist (folder_path, deleted_at)
                        SELECT ?, deleted_at FROM deleted_folder_playlist WHERE folder_path = ?
                    """,
                    arguments: [newDeletedFolderPath, oldDeletedFolderPath]
                )
                try db.execute(
                    sql: "DELETE FROM deleted_folder_playlist WHERE folder_path = ?",
                    arguments: [oldDeletedFolderPath]
                )
            }
        }

        if relocatedTrackCount > 0 || relocatedPlaylistCount > 0 {
            print("📍 Database: Relocated \(relocatedTrackCount) local track(s) and \(relocatedPlaylistCount) folder playlist(s) to current app container")
        }

        if !remapping.isEmpty {
            mergeStartupRemapping(remapping)
        }

        return Array(previousRoots)
    }

    /// Propagates stable-ID remappings to non-DB local stores synchronously:
    /// DeleteSettings exclusions, CosmosPlayerState, and Recently Played IDs.
    static func propagateExternalStableIdRemapping(_ remapping: [String: String]) {
        guard !remapping.isEmpty else { return }
        if let currentDocsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            DeleteSettings.relocateExcludedApplicationTracks(
                currentDocumentsURL: currentDocsURL,
                stableIdRemapping: remapping
            )
        }
        migrateLocalUserDefaultsStableIds(remapping)
    }

    static func migrateLocalUserDefaultsStableIds(_ remapping: [String: String]) {
        guard !remapping.isEmpty else { return }
        let defaults = UserDefaults.standard

        // 1. Saved player state (session restore & queue)
        if var state = defaults.dictionary(forKey: "CosmosPlayerState") {
            var changed = false
            if let currentId = state["currentTrackStableId"] as? String,
               let mapped = remapping[currentId] {
                state["currentTrackStableId"] = mapped
                changed = true
            }
            if let queueIds = state["queueTrackIds"] as? [String] {
                let mappedQueue = queueIds.map { remapping[$0] ?? $0 }
                if mappedQueue != queueIds {
                    state["queueTrackIds"] = mappedQueue
                    changed = true
                }
            }
            if let origIds = state["originalQueueTrackIds"] as? [String] {
                let mappedOrig = origIds.map { remapping[$0] ?? $0 }
                if mappedOrig != origIds {
                    state["originalQueueTrackIds"] = mappedOrig
                    changed = true
                }
            }
            if changed {
                defaults.set(state, forKey: "CosmosPlayerState")
            }
        }

        // 2. Recently played track IDs
        let recentKey = "cosmos.recentlyPlayedTrackIds"
        if let recentIds = defaults.stringArray(forKey: recentKey) {
            var seen = Set<String>()
            let mapped = recentIds.map { remapping[$0] ?? $0 }.filter { seen.insert($0).inserted }
            if mapped != recentIds {
                defaults.set(mapped, forKey: recentKey)
            }
        }
    }

    /// Re-indexes a playlist's `position` values to `0..<count` using a
    /// two-phase negative-offset update so PRIMARY KEY (playlist_id, position)
    /// can never collide even if positions are negative or sparse.
    private func compactPlaylistPositions(playlistId: Int64, in db: Database) throws {
        let items = try PlaylistItem
            .filter(Column("playlist_id") == playlistId)
            .order(Column("position"))
            .fetchAll(db)
        guard !items.isEmpty else { return }
        let alreadyCompact = items.enumerated().allSatisfy { $0.element.position == $0.offset }
        guard !alreadyCompact else { return }

        for (index, item) in items.enumerated() {
            try db.execute(
                sql: "UPDATE playlist_item SET position = ? WHERE playlist_id = ? AND track_stable_id = ? AND position = ?",
                arguments: [-(index + 1), playlistId, item.trackStableId, item.position]
            )
        }
        for (index, item) in items.enumerated() {
            try db.execute(
                sql: "UPDATE playlist_item SET position = ? WHERE playlist_id = ? AND track_stable_id = ? AND position = ?",
                arguments: [index, playlistId, item.trackStableId, -(index + 1)]
            )
        }
    }

    private func migrateExternalFileBookmarkKeys(_ stableIdRemapping: [String: String]) {
        guard !stableIdRemapping.isEmpty else { return }

        externalBookmarkMigrationTask = Task {
            do {
                let updatedCount = try await ExternalBookmarkStore.shared.migrate(stableIdRemapping)
                if updatedCount > 0 {
                    print("✅ Database: Migrated \(updatedCount) external bookmark stable IDs")
                }
            } catch {
                print("⚠️ Database migration: Failed to migrate external bookmark stable IDs: \(error)")
            }

            // Covers and lyrics are keyed by stable ID too, but live outside the
            // database, so the relationship merge above cannot reach them.
            // Bookmarks go first: playback waits on this task, and only the
            // bookmark is on that critical path.
            await Self.migrateStableIdKeyedCaches(stableIdRemapping)
        }
    }

    func waitForExternalBookmarkMigration() async {
        await externalBookmarkMigrationTask?.value
    }

    func read<T>(_ operation: @escaping (Database) throws -> T) throws -> T {
        try requireDatabaseWriter().read(operation)
    }

    func write<T>(_ operation: @escaping (Database) throws -> T) throws -> T {
        try requireDatabaseWriter().write(operation)
    }

    // MARK: - Track operations

    func upsertTrack(_ track: Track) throws {
        defer { invalidateArtistDisplayNameCache() }
        try write { db in
            try self.upsertTrack(track, in: db)
        }
    }

    /// Commits a parsed track and every relationship represented by the same
    /// metadata snapshot as one unit. If suspension or any write error lands in
    /// the middle, the fingerprint row rolls back with the link tables, so the
    /// next scan reparses instead of permanently accepting partial metadata.
    func upsertTrackWithArtistRelationships(
        _ track: Track,
        trackArtistIds: [Int64],
        albumArtistIds: [Int64]
    ) throws {
        defer { invalidateArtistDisplayNameCache() }
        try write { db in
            try self.upsertTrack(track, in: db)
            try self.replaceTrackArtists(
                trackStableId: track.stableId,
                artistIds: trackArtistIds,
                in: db
            )
            if let albumId = track.albumId {
                try self.replaceAlbumArtists(
                    albumId: albumId,
                    artistIds: albumArtistIds,
                    in: db
                )
            }
        }
    }

    private func upsertTrack(_ track: Track, in db: Database) throws {
        var trackToSave = track
        // The single place every new or refreshed row is written, and therefore
        // the place to guarantee the stored spelling matches the one the stable
        // ID is derived from.
        trackToSave.path = Self.canonicalPath(trackToSave.path)

        // A metadata refresh builds a new Track value with the same
        // stable ID. Reuse the existing primary key so GRDB performs an
        // UPDATE, preserving favorites, playlists and every other
        // stable-ID relationship owned by previous app versions.
        if trackToSave.id == nil,
           let existing = try Track
            .filter(Column("stable_id") == trackToSave.stableId)
            .fetchOne(db) {
            trackToSave.id = existing.id
            // A parse knows nothing of the audio analysis. The file is the
            // same file when its modification date is, so what was heard in
            // it still holds; a changed file loses it and is analysed again.
            if trackToSave.analyzedAt == nil, existing.analyzedAt != nil,
               existing.modificationDate == trackToSave.modificationDate {
                trackToSave.analyzedEnergy = existing.analyzedEnergy
                trackToSave.analyzedBrightness = existing.analyzedBrightness
                trackToSave.analyzedTempo = existing.analyzedTempo
                trackToSave.analyzedAt = existing.analyzedAt
            }
            // Preserve discovered folder artwork across metadata-only refreshes.
            if trackToSave.artworkPath == nil {
                trackToSave.artworkPath = existing.artworkPath
            }
        }

        // Safety check: Remove any duplicates with the same path but different stable_id
        // This handles edge cases where migration didn't run or failed
        let duplicates = try Track
            .filter(Column("path") == trackToSave.path && Column("stable_id") != trackToSave.stableId)
            .order(Column("id"))
            .fetchAll(db)
        if !duplicates.isEmpty {
            print("⚠️ Found \(duplicates.count) duplicate(s) for path: \(trackToSave.path)")
            var adoptedId = trackToSave.id
            for duplicate in duplicates {
                if adoptedId == nil, let dupId = duplicate.id {
                    adoptedId = dupId
                }
                if trackToSave.analyzedAt == nil, duplicate.analyzedAt != nil,
                   duplicate.modificationDate == trackToSave.modificationDate {
                    trackToSave.analyzedEnergy = duplicate.analyzedEnergy
                    trackToSave.analyzedBrightness = duplicate.analyzedBrightness
                    trackToSave.analyzedTempo = duplicate.analyzedTempo
                    trackToSave.analyzedAt = duplicate.analyzedAt
                }
                if trackToSave.artworkPath == nil, let dupArt = duplicate.artworkPath {
                    trackToSave.artworkPath = dupArt
                }
                // Transfer favourites, playlist entries and artist links to the
                // new stable ID.
                try mergeTrackReferences(
                    db: db,
                    from: duplicate.stableId,
                    to: trackToSave.stableId
                )
                // Delete the duplicate
                try Track.filter(Column("id") == duplicate.id).deleteAll(db)
                print("🗑️ Removed duplicate track with old stable_id: \(duplicate.stableId)")
            }
            if trackToSave.id == nil {
                trackToSave.id = adoptedId
            }
        }

        try trackToSave.save(db)

        // Every row written here comes from a fresh parse, so it now carries
        // genre/BPM/year and no longer needs the one-time tag refresh. Same
        // transaction as the save, so the flag only clears if the row lands.
        try db.execute(
            sql: "UPDATE track SET tag_refresh_pending = 0 WHERE stable_id = ? AND tag_refresh_pending != 0",
            arguments: [trackToSave.stableId]
        )

        try cleanupStaleUnplayableDuplicates(db: db, matching: trackToSave)
    }

    private func mergeTrackReferences(db: Database, from oldStableId: String, to newStableId: String) throws {
        guard oldStableId != newStableId else { return }
        try db.execute(
            sql: "UPDATE OR IGNORE favorite SET track_stable_id = ? WHERE track_stable_id = ?",
            arguments: [newStableId, oldStableId]
        )
        // Drop oldStableId from any playlist that already contains newStableId,
        // since PRIMARY KEY (playlist_id, position) will not trigger OR IGNORE
        // on its own if the unique index wasn't present yet.
        let affectedPlaylists = try Int64.fetchAll(
            db,
            sql: """
                SELECT DISTINCT playlist_id FROM playlist_item
                WHERE track_stable_id = ?
                  AND playlist_id IN (
                      SELECT playlist_id FROM playlist_item WHERE track_stable_id = ?
                  )
                """,
            arguments: [oldStableId, newStableId]
        )
        if !affectedPlaylists.isEmpty {
            try db.execute(
                sql: """
                    DELETE FROM playlist_item
                    WHERE track_stable_id = ?
                      AND playlist_id IN (
                          SELECT playlist_id FROM playlist_item WHERE track_stable_id = ?
                      )
                    """,
                arguments: [oldStableId, newStableId]
            )
        }
        try db.execute(
            sql: "UPDATE OR IGNORE playlist_item SET track_stable_id = ? WHERE track_stable_id = ?",
            arguments: [newStableId, oldStableId]
        )
        try db.execute(
            sql: "UPDATE OR IGNORE track_artist SET track_stable_id = ? WHERE track_stable_id = ?",
            arguments: [newStableId, oldStableId]
        )
        try db.execute(sql: "DELETE FROM favorite WHERE track_stable_id = ?", arguments: [oldStableId])
        try db.execute(sql: "DELETE FROM playlist_item WHERE track_stable_id = ?", arguments: [oldStableId])
        try db.execute(sql: "DELETE FROM track_artist WHERE track_stable_id = ?", arguments: [oldStableId])
        for playlistId in affectedPlaylists {
            try compactPlaylistPositions(playlistId: playlistId, in: db)
        }
    }

    private func normalizedDuplicateTitle(_ title: String) -> String {
        title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
    }

    private func hasReliableDuplicateMetadata(_ track: Track) -> Bool {
        guard let durationMs = track.durationMs, durationMs > 0,
              let fileSize = track.fileSize, fileSize > 0 else {
            return false
        }

        return !normalizedDuplicateTitle(track.title).isEmpty
    }

    /// Whether a path's absence is real, or just the whole location being
    /// unreachable right now.
    ///
    /// `fileExists == false` is answered identically by "the user renamed this
    /// file" and "this document provider is not mounted at the moment" - and
    /// only the first justifies merging the row into another and deleting it.
    /// Requiring the containing directory to be readable separates them: a
    /// rename leaves the folder in place, while an unmounted provider,
    /// a signed-out iCloud container or a deleted folder takes it with them.
    ///
    /// Deliberately checks the immediate parent only, not any ancestor: a
    /// surviving grandparent says nothing about whether the folder that held
    /// the file was enumerable.
    func isPathConfirmedMissing(_ path: String) -> Bool {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: path) else { return false }

        let fileURL = URL(fileURLWithPath: path)
        // An evicted iCloud file can appear as a hidden `.name.icloud` stub.
        let placeholder = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).icloud")
        guard !fileManager.fileExists(atPath: placeholder.path) else { return false }

        let parent = fileURL.deletingLastPathComponent().path
        var parentIsDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: parent, isDirectory: &parentIsDirectory),
              parentIsDirectory.boolValue,
              fileManager.isReadableFile(atPath: parent) else {
            return false
        }
        return true
    }

    /// `isPathConfirmedMissing` for a caller that knows which roots it just
    /// enumerated (or was told about by iCloud) completely.
    ///
    /// The immediate-parent rule left every track of a deleted album folder in
    /// the library for ever: the folder went with its files, so the absence was
    /// never "confirmed". Inside a root that is itself readable, the nearest
    /// surviving ancestor is the same evidence one level up - it was enumerated
    /// and the folder is not in it. Outside those roots nothing is inferred.
    func isPathConfirmedMissing(_ path: String, within roots: [URL]) -> Bool {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: path) else { return false }

        let fileURL = URL(fileURLWithPath: path)
        // An evicted file on older iOS is a hidden `.name.icloud` stub next to
        // where the file used to be. That is a download away, not deleted.
        let placeholder = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).icloud")
        guard !fileManager.fileExists(atPath: placeholder.path) else { return false }

        let rootPaths = roots.map { Self.standardizedPath($0.path) }
        func isInsideRoot(_ candidate: String) -> Bool {
            rootPaths.contains { candidate == $0 || candidate.hasPrefix($0 + "/") }
        }

        var ancestor = fileURL.deletingLastPathComponent()
        while isInsideRoot(Self.standardizedPath(ancestor.path)) {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: ancestor.path, isDirectory: &isDirectory) {
                return isDirectory.boolValue && fileManager.isReadableFile(atPath: ancestor.path)
            }
            let next = ancestor.deletingLastPathComponent()
            guard next.path != ancestor.path else { break }
            ancestor = next
        }
        return false
    }

    private func isStrictStaleDuplicate(_ stale: Track, of keeper: Track) -> Bool {
        guard stale.stableId != keeper.stableId,
              // Not merely "not there": see isPathConfirmedMissing. This runs on
              // every track upsert and has no idea which roots the active scan
              // managed to enumerate, so it has to establish that for itself.
              isPathConfirmedMissing(stale.path),
              FileManager.default.fileExists(atPath: keeper.path),
              hasReliableDuplicateMetadata(stale),
              hasReliableDuplicateMetadata(keeper),
              stale.artistId == keeper.artistId,
              // Album identity too. Without it the remaining criteria are all
              // properties a track carries across releases - the same song, at
              // the same duration, from the same encode - so a single and the
              // album it later appeared on could be conflated, and merging is
              // not a no-op: it moves the stale row's favourites and playlist
              // entries onto the keeper and deletes it. A rename, which is the
              // case this test exists to survive, never changes the album.
              stale.albumId == keeper.albumId,
              stale.durationMs == keeper.durationMs,
              stale.fileSize == keeper.fileSize else {
            return false
        }

        // Filename equality is deliberately NOT required. Stable IDs are
        // hashes of the full path, so renaming a file creates a new track and
        // reconciliation then deletes the old one - and deleteTrack drops its
        // favourites and playlist entries with it. Requiring the filenames to
        // match meant a move survived but a rename silently lost that data.
        //
        // The guards above already demand the same artist, the same album, the
        // exact same duration and byte size, and that the stale path is gone
        // while the keeper's exists; combined with the title match below that
        // is a far stronger identity test than the filename ever was.
        return normalizedDuplicateTitle(stale.title) == normalizedDuplicateTitle(keeper.title)
    }

    private func cleanupStaleUnplayableDuplicates(db: Database, matching newTrack: Track) throws {
        guard hasReliableDuplicateMetadata(newTrack),
              FileManager.default.fileExists(atPath: newTrack.path) else {
            return
        }

        // Prefilter by the strict-duplicate criteria in SQL. Fetching ALL
        // tracks here made every import O(n^2) in rows AND file-exists
        // syscalls - the main cause of watchdog kills on 2000+ file imports
        let tracks = try Track
            .filter(Column("artist_id") == newTrack.artistId
                && Column("album_id") == newTrack.albumId
                && Column("duration_ms") == newTrack.durationMs
                && Column("file_size") == newTrack.fileSize
                && Column("stable_id") != newTrack.stableId)
            .fetchAll(db)
        for stale in tracks where isStrictStaleDuplicate(stale, of: newTrack) {
            try self.mergeTrackReferences(db: db, from: stale.stableId, to: newTrack.stableId)
            try Track.filter(Column("stable_id") == stale.stableId).deleteAll(db)
            print("🗑️ Removed strict stale duplicate: \(stale.title) at \(stale.path)")
        }
    }

    func cleanupStrictStaleDuplicatesForImportedTracks() throws {
        try write { db in
            let tracks = try Track.fetchAll(db)
            let existingRows = tracks.filter {
                FileManager.default.fileExists(atPath: $0.path) && self.hasReliableDuplicateMetadata($0)
            }
            let missingRows = tracks.filter {
                !FileManager.default.fileExists(atPath: $0.path) && self.hasReliableDuplicateMetadata($0)
            }

            for stale in missingRows {
                guard let keeper = existingRows.first(where: { self.isStrictStaleDuplicate(stale, of: $0) }) else {
                    continue
                }

                try self.mergeTrackReferences(db: db, from: stale.stableId, to: keeper.stableId)
                try Track.filter(Column("stable_id") == stale.stableId).deleteAll(db)
                print("🗑️ Removed strict stale duplicate after import: \(stale.title) at \(stale.path)")
            }
        }
    }

    func migrateTrackStableIdAndPath(oldStableId: String, newStableId: String, newPath: String) throws {
        // Every stored path is canonical, so that `generatePathStableId` and
        // `getTrack(byPath:)` agree with it. Callers hand over whatever spelling
        // the system gave them; normalise once, here, rather than trusting each
        // of them to remember.
        let newPath = Self.canonicalPath(newPath)

        try write { db in
            guard var oldTrack = try Track.filter(Column("stable_id") == oldStableId).fetchOne(db) else {
                return
            }

            // A bookmark can resolve to a standardized spelling of the same
            // path. In that case the path-derived ID is already correct and
            // the operation is only a path repair. Looking the "new" ID up
            // below would find oldTrack itself, merge its references into
            // itself, and then delete the track.
            guard oldStableId != newStableId else {
                oldTrack.path = newPath
                try oldTrack.update(db)
                return
            }

            if var existingNewTrack = try Track.filter(Column("stable_id") == newStableId).fetchOne(db) {
                if existingNewTrack.analyzedAt == nil, oldTrack.analyzedAt != nil {
                    existingNewTrack.analyzedEnergy = oldTrack.analyzedEnergy
                    existingNewTrack.analyzedBrightness = oldTrack.analyzedBrightness
                    existingNewTrack.analyzedTempo = oldTrack.analyzedTempo
                    existingNewTrack.analyzedAt = oldTrack.analyzedAt
                }
                existingNewTrack.path = newPath
                existingNewTrack.artworkPath = existingNewTrack.artworkPath ?? oldTrack.artworkPath
                try existingNewTrack.update(db)
                try self.mergeTrackReferences(db: db, from: oldStableId, to: newStableId)
                try Track.filter(Column("stable_id") == oldStableId).deleteAll(db)
                print("🔁 Merged stale track ID \(oldStableId) into existing resolved ID \(newStableId)")
                return
            }

            oldTrack.stableId = newStableId
            oldTrack.path = newPath
            try oldTrack.update(db)
            try self.mergeTrackReferences(db: db, from: oldStableId, to: newStableId)
            print("🔁 Migrated track ID for moved file: \(oldStableId) -> \(newStableId)")
        }

        // Outside the write block: mergeTrackReferences only reaches database
        // tables, and a genuinely moved file must keep its external bookmark,
        // exclusions, player state, cover, and lyrics.
        let remapping = [oldStableId: newStableId]
        Self.propagateExternalStableIdRemapping(remapping)
        Task {
            _ = try? await ExternalBookmarkStore.shared.migrate(remapping)
            await Self.migrateStableIdKeyedCaches(remapping)
        }
    }

    /// Carries the stable-ID-keyed caches that live outside the database -
    /// artwork mapping and lyrics - onto new IDs.
    private static func migrateStableIdKeyedCaches(_ remapping: [String: String]) async {
        guard !remapping.isEmpty else { return }
        await LyricsManager.shared.migrateStableIds(remapping)
        await ArtworkManager.shared.migrateStableIds(remapping)
    }

    enum AuthoritativeRelocationReferenceResult {
        case migrated(to: String)
        case noMatch
        case ambiguous
    }

    /// Preserves user-owned references before reconciliation deletes a row
    /// whose path disappeared from a root the indexer enumerated completely.
    ///
    /// `cleanupStaleUnplayableDuplicates` cannot trust a missing parent: for
    /// an arbitrary provider that may mean the provider is merely unmounted.
    /// Reconciliation has stronger evidence because its roots were walked
    /// successfully in this scan. That is the only context in which a whole
    /// folder rename (where the old immediate parent is gone) may bypass the
    /// parent-readability guard.
    ///
    /// Matching remains deliberately conservative. An unchanged filename is
    /// preferred (the normal folder-rename case), and a metadata-only match is
    /// accepted only when exactly one live row qualifies. Ambiguity leaves the
    /// references on the old row rather than assigning them to the wrong song.
    ///
    /// - Returns: whether references were migrated, no candidate exists, or
    ///   deletion must be deferred because multiple candidates are plausible.
    func preserveReferencesForAuthoritativelyMissingTrack(
        _ stale: Track,
        within successfullyScannedRoots: [URL]
    ) throws -> AuthoritativeRelocationReferenceResult {
        // Use canonicalPath (matching stalePath and candidatePath) so a
        // `/private/var/...` root never disagrees with a `/var/...` track path
        // and skips reference transfer right before deleteTrack.
        let rootPaths = successfullyScannedRoots.map {
            Self.canonicalPath($0.path)
        }
        let stalePath = Self.standardizedPath(stale.path)

        func isInsideScannedRoot(_ path: String) -> Bool {
            rootPaths.contains { rootPath in
                path == rootPath || path.hasPrefix(rootPath + "/")
            }
        }

        guard !rootPaths.isEmpty,
              isInsideScannedRoot(stalePath),
              !FileManager.default.fileExists(atPath: stalePath),
              hasReliableDuplicateMetadata(stale) else {
            return .noMatch
        }

        return try write { db in
            let candidates = try Track
                .filter(Column("artist_id") == stale.artistId
                    && Column("album_id") == stale.albumId
                    && Column("duration_ms") == stale.durationMs
                    && Column("file_size") == stale.fileSize
                    && Column("stable_id") != stale.stableId)
                .fetchAll(db)
                .filter { candidate in
                    let candidatePath = Self.standardizedPath(candidate.path)
                    return isInsideScannedRoot(candidatePath)
                        && FileManager.default.fileExists(atPath: candidatePath)
                        && self.hasReliableDuplicateMetadata(candidate)
                        && self.normalizedDuplicateTitle(candidate.title) == self.normalizedDuplicateTitle(stale.title)
                }

            let staleFilename = URL(fileURLWithPath: stalePath).lastPathComponent
            let sameFilename = candidates.filter {
                URL(fileURLWithPath: $0.path).lastPathComponent == staleFilename
            }
            let preferredCandidates = sameFilename.isEmpty ? candidates : sameFilename

            guard !preferredCandidates.isEmpty else { return .noMatch }
            guard preferredCandidates.count == 1, let keeper = preferredCandidates.first else {
                print("⚠️ Ambiguous relocated track match for \(stale.title); deferring deletion to preserve its references")
                return .ambiguous
            }

            try self.mergeTrackReferences(
                db: db,
                from: stale.stableId,
                to: keeper.stableId
            )
            print("🔁 Preserved references across authoritative relocation: \(stale.path) -> \(keeper.path)")
            return .migrated(to: keeper.stableId)
        }
    }

    /// Both lookups are served by `idx_track_path`.
    ///
    /// There used to be a third step here: load every row and standardize each
    /// one in Swift, to catch legacy rows whose stored spelling differed from
    /// Foundation's standardized form. Its only caller is
    /// `LibraryIndexer.existingTrack(stableId:path:)`, which reaches it for
    /// every file whose stable ID is not already in the database - that is,
    /// every new file - so a first import decoded the whole (growing) track
    /// table once per file, and adding 500 tracks to a 5,000-track library
    /// cost roughly 2.5 million row decodes.
    ///
    /// The fallback is no longer needed: the startup migration rewrites every
    /// stored path into its standardized spelling, and `stable_id` is a hash
    /// of that same standardized path - so a legacy row is already found by
    /// the `getTrack(byStableId:)` lookup that runs before this one.
    func getTrack(byPath path: String) throws -> Track? {
        let standardizedPath = Self.standardizedPath(path)
        return try read { db in
            if let exact = try Track.filter(Column("path") == path).fetchOne(db) {
                return exact
            }

            guard standardizedPath != path else { return nil }
            return try Track.filter(Column("path") == standardizedPath).fetchOne(db)
        }
    }

    func setTrackArtists(trackStableId: String, artistIds: [Int64]) throws {
        defer { invalidateArtistDisplayNameCache() }
        try write { db in
            try self.replaceTrackArtists(trackStableId: trackStableId, artistIds: artistIds, in: db)
        }
    }

    func setAlbumArtists(albumId: Int64, artistIds: [Int64]) throws {
        try write { db in
            try self.replaceAlbumArtists(albumId: albumId, artistIds: artistIds, in: db)
        }
    }

    private func replaceTrackArtists(
        trackStableId: String,
        artistIds: [Int64],
        in db: Database
    ) throws {
        try db.execute(sql: "DELETE FROM track_artist WHERE track_stable_id = ?", arguments: [trackStableId])

        for (position, artistId) in artistIds.enumerated() {
            try db.execute(
                sql: """
                    INSERT OR IGNORE INTO track_artist (track_stable_id, artist_id, position)
                    VALUES (?, ?, ?)
                """,
                arguments: [trackStableId, artistId, position]
            )
        }
    }

    private func replaceAlbumArtists(
        albumId: Int64,
        artistIds: [Int64],
        in db: Database
    ) throws {
        // Preserve the album's primary owner `album.artist_id` so a compilation
        // or guest track without an explicit albumArtist tag never wipes out
        // the album's primary artist link (which previously caused
        // cleanupOrphanedLibraryEntries to cascade-delete the album, #144).
        let primaryAlbumArtistId = try Int64.fetchOne(
            db,
            sql: "SELECT artist_id FROM album WHERE id = ?",
            arguments: [albumId]
        )

        var mergedIds: [Int64] = []
        var seen = Set<Int64>()
        if let primaryAlbumArtistId, seen.insert(primaryAlbumArtistId).inserted {
            mergedIds.append(primaryAlbumArtistId)
        }
        for artistId in artistIds where seen.insert(artistId).inserted {
            mergedIds.append(artistId)
        }

        if artistIds.isEmpty {
            // Only ensure the primary album artist link exists; don't wipe others.
            for (position, artistId) in mergedIds.enumerated() {
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO album_artist_link (album_id, artist_id, position)
                        VALUES (?, ?, ?)
                    """,
                    arguments: [albumId, artistId, position]
                )
            }
            return
        }

        try db.execute(sql: "DELETE FROM album_artist_link WHERE album_id = ?", arguments: [albumId])

        for (position, artistId) in mergedIds.enumerated() {
            try db.execute(
                sql: """
                    INSERT OR IGNORE INTO album_artist_link (album_id, artist_id, position)
                    VALUES (?, ?, ?)
                """,
                arguments: [albumId, artistId, position]
            )
        }
    }

    func getAllTracks() throws -> [Track] {
        try Perf.measure("DB getAllTracks") {
            try read { db in
                try Track.order(Column("id").desc).fetchAll(db)
            }
        }
    }

    /// Rows added since the newest one the caller already has, newest
    /// first like getAllTracks. A scan in progress only ever adds rows (its
    /// updates and removals are applied by the full reload when it ends), so
    /// this is all the library list needs while one runs.
    func getTracks(newerThan id: Int64) throws -> [Track] {
        try Perf.measure("DB getTracks(newerThan:)") {
            try read { db in
                try Track.filter(Column("id") > id).order(Column("id").desc).fetchAll(db)
            }
        }
    }

    func getTrack(byStableId stableId: String) throws -> Track? {
        return try read { db in
            return try Track.filter(Column("stable_id") == stableId).fetchOne(db)
        }
    }

    /// Whether the row predates the genre/BPM/year columns and has not been
    /// re-parsed since. See the migration that adds `tag_refresh_pending`.
    ///
    /// The indexer asks this for every unchanged file on every scan, and once
    /// the backfill is done the answer is always false - so one "is anything
    /// still pending?" check is cached and the per-row lookup only runs while
    /// some row is. Nothing sets the flag again outside the migration; the
    /// cache still expires so a database reopened or replaced is re-checked.
    func trackNeedsTagRefresh(stableId: String) throws -> Bool {
        guard try anyTrackNeedsTagRefresh() else { return false }

        return try read { db in
            try Bool.fetchOne(
                db,
                sql: "SELECT tag_refresh_pending FROM track WHERE stable_id = ?",
                arguments: [stableId]
            ) ?? false
        }
    }

    /// Cached "is any row still waiting for the tag refresh?" - see
    /// `trackNeedsTagRefresh`.
    func anyTrackNeedsTagRefresh() throws -> Bool {
        let now = Date()
        tagRefreshStateLock.lock()
        let state = tagRefreshState
        tagRefreshStateLock.unlock()
        let anyPending: Bool
        if let state, now.timeIntervalSince(state.checkedAt) < (state.anyPending ? 60 : 600) {
            anyPending = state.anyPending
        } else {
            anyPending = try read { db in
                try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM track WHERE tag_refresh_pending != 0)"
                ) ?? false
            }
            tagRefreshStateLock.lock()
            tagRefreshState = (anyPending, now)
            tagRefreshStateLock.unlock()
        }
        return anyPending
    }

    /// Number of tracks whose stored path is `rootPath` or lies under it.
    /// A COUNT on the database instead of decoding every row to filter in
    /// Swift. Stored paths are canonical (see `standardizedPath`), so the
    /// root is canonicalised the same way; `substr` rather than LIKE keeps
    /// the match exact - case-sensitive, and `%`/`_` in folder names are
    /// not wildcards.
    func countTracks(underPath rootPath: String) throws -> Int {
        let root = Self.canonicalPath(rootPath)
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return try read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM track WHERE path = ? OR substr(path, 1, length(?)) = ?",
                arguments: [root, prefix, prefix]
            ) ?? 0
        }
    }

    /// Drops the one-time genre/BPM/year refresh for a row whose file could
    /// not be re-parsed; the row keeps its existing metadata.
    func clearTagRefreshPending(stableId: String) throws {
        try write { db in
            try db.execute(
                sql: "UPDATE track SET tag_refresh_pending = 0 WHERE stable_id = ?",
                arguments: [stableId]
            )
        }
    }

    // MARK: - Artist operations

    func upsertArtist(name: String) throws -> Artist {
        return try write { db in
            if let existing = try Artist.filter(Column("name") == name).fetchOne(db) {
                return existing
            }

            let artist = Artist(name: name)
            return try artist.insertAndFetch(db)!
        }
    }

    func getAllArtists() throws -> [Artist] {
        return try read { db in
            return try Artist.order(Column("name")).fetchAll(db)
        }
    }

    /// Artists that own at least one album, i.e. the album artists.
    ///
    /// A track's featured guests are recorded in `track_artist` only, so they
    /// are excluded here - that is the point: a 12-track album with ten guests
    /// otherwise contributes ten single-track artists to the browse list.
    /// Files with no album-artist tag fall back to their track artists when
    /// indexed, so nothing with a real album goes missing.
    func getAlbumArtists() throws -> [Artist] {
        return try read { db in
            return try Artist.fetchAll(db, sql: """
                SELECT artist.*
                FROM artist
                WHERE artist.id IN (SELECT artist_id FROM album_artist_link)
                   OR artist.id IN (SELECT artist_id FROM album WHERE artist_id IS NOT NULL)
                ORDER BY artist.name COLLATE NOCASE
            """)
        }
    }

    /// The artists the Artists screen should list, honouring the user's
    /// album-artist preference.
    func getBrowsableArtists(mode: ArtistListMode) throws -> [Artist] {
        switch mode {
        case .albumArtists: return try getAlbumArtists()
        case .allArtists: return try getAllArtists()
        }
    }

    func searchArtists(query: String, limit: Int = 20) throws -> [Artist] {
        return try read { db in
            let pattern = "%\(query)%"
            return try Artist
                .filter(Column("name").like(pattern))
                .order(Column("name"))
                .limit(limit)
                .fetchAll(db)
        }
    }

    // MARK: - Album operations

    func upsertAlbum(title: String, artistId: Int64?, year: Int?, albumArtist: String?, candidateArtistIds: [Int64] = []) throws -> Album {
        return try write { db in
            let normalizedTitle = self.normalizeAlbumTitle(title)

            // Match albums by title and primary artist. The same album title can exist for different artists.
            if let existing = try Album
                .filter(Column("title") == normalizedTitle && Column("artist_id") == artistId)
                .fetchOne(db) {
                return existing
            }

            // If no exact match, try case-insensitive and similar matches.
            // Only albums by this track's artists can match anyway, so
            // filter in SQL instead of fetching every album per track
            // (that scan made large imports quadratic)
            var relevantArtistIds = Set(candidateArtistIds)
            if let artistId { relevantArtistIds.insert(artistId) }
            let existingAlbums = try Album
                .filter(relevantArtistIds.contains(Column("artist_id")))
                .fetchAll(db)

            for existing in existingAlbums {
                let existingNormalized = self.normalizeAlbumTitle(existing.title)

                // Match by normalized title (case-insensitive)
                guard existing.artistId == artistId else { continue }

                if existingNormalized.lowercased() == normalizedTitle.lowercased() {
                    return existing
                }

                // Conflicting years mean genuinely different albums
                if let existingYear = existing.year, let year, existingYear != year { continue }

                // Check for very similar titles (minor differences)
                if self.areSimilarTitles(existingNormalized, normalizedTitle) {
                    return existing
                }
            }

            // Fallback: a same-titled album whose primary artist is any of this
            // track's artists. Groups featured tracks (whose primary artist
            // differs, e.g. "Guest; Main") into the main album instead of
            // spawning one album per collab string (issue #81)
            if !candidateArtistIds.isEmpty {
                let candidates = Set(candidateArtistIds)
                for existing in existingAlbums {
                    guard let existingArtistId = existing.artistId,
                          candidates.contains(existingArtistId) else { continue }
                    // Same title but conflicting years = genuinely different albums
                    if let existingYear = existing.year, let year, existingYear != year { continue }

                    let existingNormalized = self.normalizeAlbumTitle(existing.title)
                    if existingNormalized.lowercased() == normalizedTitle.lowercased() ||
                        self.areSimilarTitles(existingNormalized, normalizedTitle) {
                        return existing
                    }
                }
            }

            // No existing match found, create new album
            let album = Album(artistId: artistId, title: normalizedTitle, year: year, albumArtist: albumArtist)
            return try album.insertAndFetch(db)!
        }
    }

    private func areSimilarTitles(_ title1: String, _ title2: String) -> Bool {
        // Use folding to handle diacritics while preserving all Unicode characters
        let clean1 = title1.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .components(separatedBy: .punctuationCharacters).joined()
            .components(separatedBy: .whitespaces).joined()
        let clean2 = title2.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .components(separatedBy: .punctuationCharacters).joined()
            .components(separatedBy: .whitespaces).joined()

        // Only check equality/substring matching if both cleaned strings are
        // non-empty (prevents punctuation-only titles from collapsing together)
        guard !clean1.isEmpty && !clean2.isEmpty else {
            return false
        }

        // If they're identical after removing punctuation and whitespace, consider them the same
        if clean1 == clean2 {
            return true
        }

        // Check if both strings use similar character sets (prevent cross-script matching)
        let hasLatin1 = clean1.rangeOfCharacter(from: .letters) != nil && clean1.rangeOfCharacter(from: CharacterSet(charactersIn: "a"..."z")) != nil
        let hasLatin2 = clean2.rangeOfCharacter(from: .letters) != nil && clean2.rangeOfCharacter(from: CharacterSet(charactersIn: "a"..."z")) != nil

        // Only allow substring matching if both are Latin or both are non-Latin
        if hasLatin1 != hasLatin2 {
            return false
        }

        // Avoid merging distinct short titles (e.g. "I" vs "II", "Vol 1" vs "Vol 10")
        let minLength = min(clean1.count, clean2.count)
        guard minLength >= 5 else {
            return false
        }

        // Check if one is a substring of the other (for cases like "Album" vs "Album - Extended")
        if clean1.contains(clean2) || clean2.contains(clean1) {
            let lengthDiff = abs(clean1.count - clean2.count)
            // Only consider similar if the difference is small (less than 30% difference)
            let maxLength = max(clean1.count, clean2.count)
            return lengthDiff <= max(3, maxLength / 3)
        }

        return false
    }

    private func normalizeAlbumTitle(_ title: String) -> String {
        var normalized = title.trimmingCharacters(in: .whitespacesAndNewlines)

        // Remove common variations that cause duplicates
        let patternsToRemove = [
            " (Deluxe Edition)",
            " (Deluxe)",
            " (Extended Version)",
            " (Remastered)",
            " [Explicit]",
            " - EP",
            " EP"
        ]

        for pattern in patternsToRemove {
            if normalized.hasSuffix(pattern) {
                normalized = String(normalized.dropLast(pattern.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Remove extra whitespace
        normalized = normalized.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)

        return normalized.isEmpty ? title : normalized
    }

    func getAllAlbums() throws -> [Album] {
        return try read { db in
            return try Album.order(Column("title")).fetchAll(db)
        }
    }

    func getAlbumsByArtistId(_ artistId: Int64) throws -> [Album] {
        return try read { db in
            // A UNION of two indexed lookups, not `LEFT JOIN ... WHERE
            // album.artist_id = ? OR link.artist_id = ?`: an OR across both
            // tables cannot use either index, so that form read every album
            // for every call - and the Spotlight index and Siri ask once per
            // artist, which made this the largest main-thread cost a few
            // seconds after each launch on a big library. Same rows.
            return try Album.fetchAll(
                db,
                sql: """
                    SELECT album.*
                    FROM album
                    WHERE album.id IN (
                        SELECT id FROM album WHERE artist_id = ?
                        UNION
                        SELECT album_id FROM album_artist_link WHERE artist_id = ?
                    )
                    ORDER BY album.title
                """,
                arguments: [artistId, artistId]
            )
        }
    }

    /// `getAlbumsByArtistId` for every artist at once, keyed by artist id -
    /// one query instead of one per artist. Each list is ordered by title,
    /// like the single-artist call.
    func getAlbumsByArtist() throws -> [Int64: [Album]] {
        return try read { db in
            let rows = try Row.fetchCursor(db, sql: """
                SELECT album.*, owner.artist_id AS owner_artist_id
                FROM (
                    SELECT id AS album_id, artist_id FROM album WHERE artist_id IS NOT NULL
                    UNION
                    SELECT album_id, artist_id FROM album_artist_link
                ) AS owner
                JOIN album ON album.id = owner.album_id
                ORDER BY owner.artist_id, album.title
            """)
            var result: [Int64: [Album]] = [:]
            while let row = try rows.next() {
                let artistId: Int64 = row["owner_artist_id"]
                result[artistId, default: []].append(try Album(row: row))
            }
            return result
        }
    }

    func searchAlbums(query: String, limit: Int = 30) throws -> [Album] {
        return try read { db in
            let pattern = "%\(query)%"
            return try Album
                .filter(Column("title").like(pattern))
                .order(Column("title"))
                .limit(limit)
                .fetchAll(db)
        }
    }

    func getArtist(byId id: Int64) throws -> Artist? {
        return try read { db in
            return try Artist.filter(Column("id") == id).fetchOne(db)
        }
    }

    func getTracksByStableIds(_ stableIds: [String]) throws -> [Track] {
        return try read { db in
            return try Track.filter(stableIds.contains(Column("stable_id"))).order(Column("id").desc).fetchAll(db)
        }
    }

    func getTracksByStableIdsPreservingOrder(_ stableIds: [String]) throws -> [Track] {
        guard !stableIds.isEmpty else { return [] }

        let tracks = try getTracksByStableIds(stableIds)
        let tracksByStableId = Dictionary(uniqueKeysWithValues: tracks.map { ($0.stableId, $0) })
        return stableIds.compactMap { tracksByStableId[$0] }
    }

    func getAllArtistNamesById() throws -> [Int64: String] {
        return try read { db in
            let artists = try Artist.fetchAll(db)
            var result: [Int64: String] = [:]
            result.reserveCapacity(artists.count)

            for artist in artists {
                if let id = artist.id {
                    result[id] = artist.name
                }
            }

            return result
        }
    }

    // SwiftUI rows call getArtistDisplayName on every render - cache the
    // joined names so scrolling doesn't hit the database per visible row
    private let artistDisplayNameCacheLock = NSLock()
    private var artistDisplayNameCache: [String: String] = [:]

    /// See `trackNeedsTagRefresh`.
    private let tagRefreshStateLock = NSLock()
    private var tagRefreshState: (anyPending: Bool, checkedAt: Date)?

    func invalidateArtistDisplayNameCache() {
        artistDisplayNameCacheLock.lock()
        artistDisplayNameCache.removeAll()
        artistDisplayNameCacheLock.unlock()
    }

    func getArtistDisplayName(forTrackStableId stableId: String, fallbackArtistId: Int64?) throws -> String? {
        artistDisplayNameCacheLock.lock()
        let cached = artistDisplayNameCache[stableId]
        artistDisplayNameCacheLock.unlock()
        if let cached { return cached }

        return try read { db in
            let names = try String.fetchAll(
                db,
                sql: """
                    SELECT artist.name
                    FROM track_artist
                    JOIN artist ON artist.id = track_artist.artist_id
                    WHERE track_artist.track_stable_id = ?
                    ORDER BY track_artist.position
                """,
                arguments: [stableId]
            )

            if !names.isEmpty {
                let display = names.joined(separator: " / ")
                self.artistDisplayNameCacheLock.lock()
                self.artistDisplayNameCache[stableId] = display
                self.artistDisplayNameCacheLock.unlock()
                return display
            }

            // Fallback results depend on fallbackArtistId, so don't cache them
            guard let fallbackArtistId else { return nil }
            return try Artist.fetchOne(db, key: fallbackArtistId)?.name
        }
    }

    func getArtistDisplayNames(
        forTrackStableIds stableIds: [String],
        fallbackArtistIdsByStableId: [String: Int64] = [:]
    ) throws -> [String: String] {
        guard !stableIds.isEmpty else { return [:] }

        artistDisplayNameCacheLock.lock()
        let cachedValues = stableIds.reduce(into: [String: String]()) { result, stableId in
            if let cached = artistDisplayNameCache[stableId] {
                result[stableId] = cached
            }
        }
        artistDisplayNameCacheLock.unlock()

        let missingStableIds = stableIds.filter { cachedValues[$0] == nil }
        guard !missingStableIds.isEmpty else { return cachedValues }

        var result = cachedValues

        try read { db in
            var groupedNames: [String: [String]] = [:]
            let chunkSize = 500

            for start in stride(from: 0, to: missingStableIds.count, by: chunkSize) {
                let end = min(start + chunkSize, missingStableIds.count)
                let chunk = Array(missingStableIds[start..<end])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")

                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT track_artist.track_stable_id AS stable_id, artist.name AS artist_name
                        FROM track_artist
                        JOIN artist ON artist.id = track_artist.artist_id
                        WHERE track_artist.track_stable_id IN (\(placeholders))
                        ORDER BY track_artist.track_stable_id, track_artist.position
                    """,
                    arguments: StatementArguments(chunk)
                )

                for row in rows {
                    let stableId: String = row["stable_id"]
                    let artistName: String = row["artist_name"]
                    groupedNames[stableId, default: []].append(artistName)
                }
            }

            for (stableId, names) in groupedNames where !names.isEmpty {
                result[stableId] = names.joined(separator: " / ")
            }

            let fallbackArtistIds = Set(missingStableIds.compactMap { stableId in
                result[stableId] == nil ? fallbackArtistIdsByStableId[stableId] : nil
            })

            if !fallbackArtistIds.isEmpty {
                let artists = try Artist
                    .filter(fallbackArtistIds.contains(Column("id")))
                    .fetchAll(db)
                let namesById = Dictionary(uniqueKeysWithValues: artists.compactMap { artist in
                    artist.id.map { ($0, artist.name) }
                })

                for stableId in missingStableIds where result[stableId] == nil {
                    if let artistId = fallbackArtistIdsByStableId[stableId],
                       let name = namesById[artistId] {
                        result[stableId] = name
                    }
                }
            }
        }

        artistDisplayNameCacheLock.lock()
        for (stableId, displayName) in result {
            artistDisplayNameCache[stableId] = displayName
        }
        artistDisplayNameCacheLock.unlock()

        return result
    }

    func getFavoriteTracks(excludingFormats: [String] = []) throws -> [Track] {
        let favoriteIds = try getFavorites()
        let orderedTracks = try getTracksByStableIdsPreservingOrder(favoriteIds)
        guard !excludingFormats.isEmpty else { return orderedTracks }

        let excludedFormats = Set(excludingFormats.map { $0.lowercased() })
        return orderedTracks.filter { track in
            let ext = URL(fileURLWithPath: track.path).pathExtension.lowercased()
            return !excludedFormats.contains(ext)
        }
    }

    func getTracksPaginated(limit: Int, offset: Int, excludingFormats: [String] = []) throws -> [Track] {
        return try read { db in
            let sanitizedFormats = excludingFormats
                .map { $0.lowercased().filter { $0.isLetter || $0.isNumber } }
                .filter { !$0.isEmpty }

            var sql = "SELECT * FROM track"
            if !sanitizedFormats.isEmpty {
                let formatClauses = sanitizedFormats.map { "LOWER(path) NOT LIKE '%.\($0)'" }
                sql += " WHERE " + formatClauses.joined(separator: " AND ")
            }

            sql += " ORDER BY title LIMIT \(max(limit, 0)) OFFSET \(max(offset, 0))"
            return try Track.fetchAll(db, sql: sql)
        }
    }

    func getTrackCount(excludingFormats: [String] = []) throws -> Int {
        return try read { db in
            let sanitizedFormats = excludingFormats
                .map { $0.lowercased().filter { $0.isLetter || $0.isNumber } }
                .filter { !$0.isEmpty }

            var sql = "SELECT COUNT(*) FROM track"
            if !sanitizedFormats.isEmpty {
                let formatClauses = sanitizedFormats.map { "LOWER(path) NOT LIKE '%.\($0)'" }
                sql += " WHERE " + formatClauses.joined(separator: " AND ")
            }

            return try Int.fetchOne(db, sql: sql) ?? 0
        }
    }

    func getTracksByAlbumId(_ albumId: Int64) throws -> [Track] {
        return try read { db in
            // Fetch all tracks for this album
            let tracks = try Track
                .filter(Column("album_id") == albumId)
                .fetchAll(db)

            // Sort in Swift to ensure proper integer sorting.
            // Disc number FIRST: sorting by track number alone interleaved
            // multi-disc albums into D1T1, D2T1, D1T2, D2T2 everywhere this
            // array was used as a playback queue. The album screen regrouped
            // by disc for display but still handed the flat array to the
            // player, so what you saw and what you heard disagreed.
            let sortedTracks = tracks.sorted { track1, track2 in
                let discNo1 = track1.discNo ?? 1
                let discNo2 = track2.discNo ?? 1

                if discNo1 != discNo2 {
                    return discNo1 < discNo2
                }

                let trackNo1 = track1.trackNo ?? 999
                let trackNo2 = track2.trackNo ?? 999

                if trackNo1 != trackNo2 {
                    return trackNo1 < trackNo2
                }

                // Tiebreaker: sort by title
                return track1.title < track2.title
            }

            return sortedTracks
        }
    }

    func getTracksByArtistId(_ artistId: Int64) throws -> [Track] {
        return try read { db in
            // Two indexed lookups joined by UNION - see getAlbumsByArtistId.
            // The OR form scanned the whole track table (and its joined
            // credits) on every artist page, artist search result and
            // artist mix. Same rows, same order.
            return try Track.fetchAll(
                db,
                sql: """
                    SELECT track.*
                    FROM track
                    WHERE track.id IN (
                        SELECT id FROM track WHERE artist_id = ?
                        UNION
                        SELECT track.id
                        FROM track_artist
                        JOIN track ON track.stable_id = track_artist.track_stable_id
                        WHERE track_artist.artist_id = ?
                    )
                    ORDER BY track.title
                """,
                arguments: [artistId, artistId]
            )
        }
    }

    // MARK: - Search operations

    private func rankedTrackSearch(in db: Database, query: String, limit: Int?) throws -> [Track] {
        let signpost = Perf.begin("DB track search")
        defer { Perf.end("DB track search", signpost) }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            var request = Track.order(Column("title"))
            if let limit { request = request.limit(limit) }
            return try request.fetchAll(db)
        }

        let literalRequest = Track
            .filter(Column("title").like("%\(trimmed)%"))
            .order(Column("title"))
        let literal = try (limit.map { literalRequest.limit($0) } ?? literalRequest).fetchAll(db)
        if !literal.isEmpty { return literal }

        // Siri transcription and spelling errors rarely survive a SQL LIKE.
        // Rank the full library only after the cheap literal lookup misses.
        //
        // Only ids and titles are read for the ranking, the query is
        // normalized once, and a title too long or too short to reach the
        // threshold skips the edit distance. Every row used to be decoded
        // and the query re-normalized per title: a search that matched no
        // title - any artist-name search in the Search tab - took seconds
        // on a 20,000-song library. Same matches, same order: the scan
        // order is kept for the (stable) sort below.
        let fuzzyQuery = CosmosFuzzyQuery(trimmed)
        var scored: [(id: Int64, score: Double)] = []
        for row in try Row.fetchAll(db, sql: "SELECT id, title FROM track") {
            let title: String = row["title"]
            if let score = fuzzyQuery.similarity(to: title, minimum: 0.58) {
                scored.append((row["id"], score))
            }
        }
        let tracksById: [Int64: Track] = try {
            guard !scored.isEmpty else { return [:] }
            let fetched = try Track.filter(scored.map(\.id).contains(Column("id"))).fetchAll(db)
            return Dictionary(fetched.compactMap { track in track.id.map { ($0, track) } }, uniquingKeysWith: { first, _ in first })
        }()
        let ranked = scored.compactMap { entry in
            tracksById[entry.id].map { (track: $0, score: entry.score) }
        }
        .filter { $0.score >= 0.58 }
        .sorted {
            if abs($0.score - $1.score) > 0.0001 { return $0.score > $1.score }
            return $0.track.title.localizedCaseInsensitiveCompare($1.track.title) == .orderedAscending
        }

        let best = ranked.first?.score ?? 0
        let closeMatches = ranked.filter { $0.score >= max(0.58, best - 0.10) }.map(\.track)
        return Array(closeMatches.prefix(limit ?? 5))
    }

    func searchTracks(query: String) throws -> [Track] {
        return try read { db in
            try self.rankedTrackSearch(in: db, query: query, limit: nil)
        }
    }

    func searchAlbums(query: String) throws -> [Album] {
        return try read { db in
            let searchPattern = "%\(query)%"
            return try Album
                .filter(Column("title").like(searchPattern))
                .order(Column("title"))
                .fetchAll(db)
        }
    }

    func searchArtists(query: String) throws -> [Artist] {
        return try read { db in
            let searchPattern = "%\(query)%"
            return try Artist
                .filter(Column("name").like(searchPattern))
                .order(Column("name"))
                .fetchAll(db)
        }
    }

    func searchPlaylists(query: String) throws -> [Playlist] {
        return try read { db in
            let searchPattern = "%\(query)%"
            return try Playlist
                .filter(Column("title").like(searchPattern))
                .order(Column("title"))
                .fetchAll(db)
        }
    }

    // MARK: - Favorites operations

    func addToFavorites(trackStableId: String) throws {
        print("🗃️ Database: Adding to favorites - \(trackStableId)")
        try write { db in
            let favorite = Favorite(trackStableId: trackStableId)
            try favorite.insert(db)
            print("🗃️ Database: Successfully inserted favorite")
        }
    }

    /// Inserts many favorites in a single transaction. Restoring them one at a
    /// time meant one committed (and fsync'd) write per track, which on a cold
    /// launch with a synced library was a long stall.
    func addToFavorites(trackStableIds: [String]) throws {
        guard !trackStableIds.isEmpty else { return }
        try write { db in
            for trackStableId in trackStableIds {
                try Favorite(trackStableId: trackStableId).insert(db)
            }
        }
        print("🗃️ Database: Inserted \(trackStableIds.count) favorite(s) in one transaction")
    }

    func removeFromFavorites(trackStableId: String) throws {
        print("🗃️ Database: Removing from favorites - \(trackStableId)")
        let deletedCount = try write { db in
            return try Favorite.filter(Column("track_stable_id") == trackStableId).deleteAll(db)
        }
        print("🗃️ Database: Deleted \(deletedCount) favorite(s)")
    }

    func isFavorite(trackStableId: String) throws -> Bool {
        return try read { db in
            return try Favorite.filter(Column("track_stable_id") == trackStableId).fetchOne(db) != nil
        }
    }

    func getFavorites() throws -> [String] {
        let favorites = try read { db in
            return try Favorite.fetchAll(db).map { $0.trackStableId }
        }
        // The count only: the ids themselves made a 200 KB string for 3,000
        // likes, built on the main thread each time Home, Library or Liked
        // Songs asked how many there are.
        print("🗃️ Database: Retrieved \(favorites.count) favorites")
        return favorites
    }

    func deduplicatePlaylistItems() throws {
        print("🔍 Checking for duplicate playlist items...")

        let removedCount = try write { db in
            let playlists = try Playlist.fetchAll(db)
            var totalRemoved = 0

            for playlist in playlists {
                guard let playlistId = playlist.id else { continue }

                // Get all items for this playlist in position order so the earliest
                // occurrence is deterministically kept.
                let items = try PlaylistItem
                    .filter(Column("playlist_id") == playlistId)
                    .order(Column("position"))
                    .fetchAll(db)

                var seenStableIds: Set<String> = []
                var seenPaths: Set<String> = []
                var itemsToRemove: [PlaylistItem] = []

                for item in items {
                    if !seenStableIds.insert(item.trackStableId).inserted {
                        itemsToRemove.append(item)
                        print("⚠️ Playlist '\(playlist.title)': Found duplicate stableId '\(item.trackStableId)' at position \(item.position)")
                        continue
                    }

                    if let track = try Track.filter(Column("stable_id") == item.trackStableId).fetchOne(db) {
                        let canonical = Self.canonicalPath(track.path)
                        if !seenPaths.insert(canonical).inserted {
                            itemsToRemove.append(item)
                            print("⚠️ Playlist '\(playlist.title)': Found duplicate for '\(track.title)' at position \(item.position)")
                        }
                    }
                }

                // Remove duplicates
                for item in itemsToRemove {
                    try PlaylistItem
                        .filter(Column("playlist_id") == playlistId && Column("position") == item.position)
                        .deleteAll(db)
                    totalRemoved += 1
                }

                if !itemsToRemove.isEmpty {
                    print("✅ Removed \(itemsToRemove.count) duplicate items from playlist '\(playlist.title)'")
                    try self.compactPlaylistPositions(playlistId: playlistId, in: db)
                }
            }

            return totalRemoved
        }

        if removedCount > 0 {
            print("✅ Removed \(removedCount) duplicate playlist items across all playlists")
        } else {
            print("✅ No duplicate playlist items found")
        }
    }

    func cleanupOrphanedPlaylistItems() throws {
        print("🧹 Cleaning up orphaned playlist items...")

        // SAFETY CHECK: Verify database is healthy before cleanup
        let trackCount = try read { db in
            try Track.fetchCount(db)
        }

        if trackCount == 0 {
            print("⚠️ SAFETY: Skipping playlist cleanup - no tracks in database (possible database error)")
            print("⚠️ This prevents accidental deletion of all playlist items")
            return
        }

        let deletedCount = try write { db in
            let affectedPlaylistIds = try Int64.fetchAll(db, sql: """
                SELECT DISTINCT playlist_id FROM playlist_item
                WHERE NOT EXISTS (
                    SELECT 1 FROM track
                    WHERE track.stable_id = playlist_item.track_stable_id
                )
                """)
            // One anti-join replaces one track lookup (and potentially one
            // delete) per playlist item.
            try db.execute(sql: """
                DELETE FROM playlist_item
                WHERE NOT EXISTS (
                    SELECT 1 FROM track
                    WHERE track.stable_id = playlist_item.track_stable_id
                )
                """)
            let count = db.changesCount
            for playlistId in affectedPlaylistIds {
                try self.compactPlaylistPositions(playlistId: playlistId, in: db)
            }
            return count
        }

        if deletedCount > 0 {
            print("✅ Cleaned up \(deletedCount) orphaned playlist items")
        } else {
            print("✅ No orphaned playlist items found")
        }
    }

    func deleteTrack(byStableId stableId: String) async throws {
        // Prevent a removal under the new stable ID from racing startup's
        // migration of the old bookmark key onto that same ID.
        await waitForExternalBookmarkMigration()

        print("🗃️ Database: Deleting track with stable ID - \(stableId)")
        defer { invalidateArtistDisplayNameCache() }
        let deletedCount = try write { db in
            let affectedPlaylistIds = try Int64.fetchAll(
                db,
                sql: "SELECT DISTINCT playlist_id FROM playlist_item WHERE track_stable_id = ?",
                arguments: [stableId]
            )
            // Remove from playlist items first
            let playlistItemsDeleted = try PlaylistItem.filter(Column("track_stable_id") == stableId).deleteAll(db)
            if playlistItemsDeleted > 0 {
                print("🗑️ Removed track from \(playlistItemsDeleted) playlist position(s)")
                for playlistId in affectedPlaylistIds {
                    try self.compactPlaylistPositions(playlistId: playlistId, in: db)
                }
            }

            // Remove from favorites if it exists
            let favoritesDeleted = try Favorite.filter(Column("track_stable_id") == stableId).deleteAll(db)
            if favoritesDeleted > 0 {
                print("🗃️ Database: Removed \(favoritesDeleted) favorite entries for track")
            }

            if playlistItemsDeleted > 0 {
                print("🗃️ Database: Removed \(playlistItemsDeleted) playlist entries for track")
            }

            // Remove multi-artist link rows - track_artist has no FK to track,
            // so these do NOT cascade. Leaving them kept deleted tracks'
            // artists alive forever (issue #74)
            try db.execute(sql: "DELETE FROM track_artist WHERE track_stable_id = ?", arguments: [stableId])

            // Delete the track
            return try Track.filter(Column("stable_id") == stableId).deleteAll(db)
        }
        print("🗃️ Database: Deleted \(deletedCount) track(s)")

        // Clean up orphaned albums and artists after track deletion
        try cleanupOrphanedLibraryEntries()

        // Remove stored bookmark so the file won't be re-imported
        await removeExternalFileBookmark(for: stableId)
    }

    /// Deletes many tracks in a single SQLite write transaction + one orphan
    /// cleanup pass, avoiding N× full-table scans on bulk deletions.
    func deleteTracks(byStableIds stableIds: [String]) async throws {
        let uniqueIds = Array(Set(stableIds))
        guard !uniqueIds.isEmpty else { return }
        await waitForExternalBookmarkMigration()
        defer { invalidateArtistDisplayNameCache() }

        try write { db in
            var affectedPlaylistIds = Set<Int64>()
            let chunkSize = 400
            for start in stride(from: 0, to: uniqueIds.count, by: chunkSize) {
                let chunk = Array(uniqueIds[start..<min(start + chunkSize, uniqueIds.count)])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let playlistIds = try Int64.fetchAll(
                    db,
                    sql: "SELECT DISTINCT playlist_id FROM playlist_item WHERE track_stable_id IN (\(placeholders))",
                    arguments: StatementArguments(chunk)
                )
                affectedPlaylistIds.formUnion(playlistIds)
                _ = try PlaylistItem.filter(chunk.contains(Column("track_stable_id"))).deleteAll(db)
                _ = try Favorite.filter(chunk.contains(Column("track_stable_id"))).deleteAll(db)
                try db.execute(
                    sql: "DELETE FROM track_artist WHERE track_stable_id IN (\(placeholders))",
                    arguments: StatementArguments(chunk)
                )
                _ = try Track.filter(chunk.contains(Column("stable_id"))).deleteAll(db)
            }
            for playlistId in affectedPlaylistIds {
                try self.compactPlaylistPositions(playlistId: playlistId, in: db)
            }
        }

        try cleanupOrphanedLibraryEntries()

        for stableId in uniqueIds {
            await removeExternalFileBookmark(for: stableId)
        }
    }

    /// Resolves a representative artwork track and track count for every artist
    /// across owned albums (`album.artist_id` ∪ `album_artist_link`) and
    /// credited tracks (`track.artist_id` ∪ `track_artist`), preferring tracks
    /// with artwork while falling back to any track on the album/artist so
    /// offline artist avatars fall back to album covers consistently (#144).
    func getRepresentativeArtworkTracksByArtist(
        from tracks: [Track]
    ) throws -> (artworkTrackByArtist: [Int64: Track], trackCountByArtist: [Int64: Int]) {
        guard !tracks.isEmpty else { return ([:], [:]) }

        var trackByStableId: [String: Track] = Dictionary(minimumCapacity: tracks.count)
        var preferredTrackByAlbum: [Int64: Track] = [:]
        var tracksByAlbum: [Int64: [Track]] = [:]

        for track in tracks {
            trackByStableId[track.stableId] = track
            if let albumId = track.albumId {
                tracksByAlbum[albumId, default: []].append(track)
                if let existing = preferredTrackByAlbum[albumId] {
                    if !existing.hasArtwork && track.hasArtwork {
                        preferredTrackByAlbum[albumId] = track
                    }
                } else {
                    preferredTrackByAlbum[albumId] = track
                }
            }
        }

        let (albumArtistPairs, trackArtistPairs): ([(Int64, Int64)], [(String, Int64)]) = try read { db in
            let albums = try Row.fetchAll(db, sql: """
                SELECT id AS album_id, artist_id FROM album WHERE artist_id IS NOT NULL
                UNION
                SELECT album_id, artist_id FROM album_artist_link
            """).compactMap { row -> (Int64, Int64)? in
                guard let albumId: Int64 = row["album_id"],
                      let artistId: Int64 = row["artist_id"] else { return nil }
                return (albumId, artistId)
            }

            let trackArtists = try Row.fetchAll(db, sql: """
                SELECT track_stable_id, artist_id FROM track_artist
            """).compactMap { row -> (String, Int64)? in
                guard let stableId: String = row["track_stable_id"],
                      let artistId: Int64 = row["artist_id"] else { return nil }
                return (stableId, artistId)
            }

            return (albums, trackArtists)
        }

        var artworkByArtist: [Int64: Track] = [:]
        var trackIdsByArtist: [Int64: Set<String>] = [:]

        func consider(_ track: Track, for artistId: Int64) {
            if let existing = artworkByArtist[artistId] {
                if !existing.hasArtwork && track.hasArtwork {
                    artworkByArtist[artistId] = track
                }
            } else {
                artworkByArtist[artistId] = track
            }
        }

        // 1. Owned albums (album.artist_id + album_artist_link)
        for (albumId, artistId) in albumArtistPairs {
            if let repTrack = preferredTrackByAlbum[albumId] {
                consider(repTrack, for: artistId)
            }
            if let albumTracks = tracksByAlbum[albumId] {
                for t in albumTracks {
                    trackIdsByArtist[artistId, default: []].insert(t.stableId)
                }
            }
        }

        // 2. Direct track.artist_id
        for track in tracks {
            guard let artistId = track.artistId else { continue }
            consider(track, for: artistId)
            trackIdsByArtist[artistId, default: []].insert(track.stableId)
        }

        // 3. Multi-artist track_artist links
        for (stableId, artistId) in trackArtistPairs {
            guard let track = trackByStableId[stableId] else { continue }
            consider(track, for: artistId)
            trackIdsByArtist[artistId, default: []].insert(stableId)
        }

        let counts = trackIdsByArtist.mapValues(\.count)
        return (artworkByArtist, counts)
    }

    private func removeExternalFileBookmark(for stableId: String) async {
        do {
            if try await ExternalBookmarkStore.shared.removeBookmark(for: stableId) {
                print("🔖 Removed external file bookmark for stableId: \(stableId)")
            }
        } catch {
            print("⚠️ Failed to remove external file bookmark: \(error.localizedDescription)")
        }
    }

    /// Repairs libraries indexed before multi-artist splitting: artist rows
    /// like "A; B" or "A\\B" are split into individual artists and every
    /// reference re-linked (issue #16). Idempotent - split rows are deleted,
    /// so later launches find nothing to do.
    func migrateSplitCombinedArtistNames() throws {
        defer { invalidateArtistDisplayNameCache() }
        try write { db in
            let combinedArtists = try Artist.fetchAll(db).filter {
                $0.name.contains(";") || $0.name.contains("\\\\")
            }

            for combinedArtist in combinedArtists {
                guard let combinedId = combinedArtist.id else { continue }

                // Same separators as LibraryIndexer.parseArtistNames
                var parts = [combinedArtist.name]
                for delimiter in [";", "\\\\", "\u{0}"] {
                    parts = parts.flatMap { $0.components(separatedBy: delimiter) }
                }
                var seen = Set<String>()
                let names: [String] = parts.compactMap {
                    let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    let key = trimmed.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                    guard !trimmed.isEmpty, !seen.contains(key) else { return nil }
                    seen.insert(key)
                    return trimmed
                }
                guard names.count > 1 else { continue }

                var artistIds: [Int64] = []
                for name in names {
                    if let existing = try Artist.filter(Column("name") == name).fetchOne(db),
                       let id = existing.id {
                        artistIds.append(id)
                    } else if let inserted = try Artist(name: name).insertAndFetch(db),
                              let id = inserted.id {
                        artistIds.append(id)
                    }
                }
                guard let primaryId = artistIds.first else { continue }

                // Re-link track_artist rows to the individual artists
                let trackRows = try Row.fetchAll(
                    db,
                    sql: "SELECT track_stable_id, position FROM track_artist WHERE artist_id = ?",
                    arguments: [combinedId]
                )
                for row in trackRows {
                    let stableId: String = row["track_stable_id"]
                    let basePosition: Int = row["position"]
                    for (index, artistId) in artistIds.enumerated() {
                        try db.execute(
                            sql: "INSERT OR IGNORE INTO track_artist (track_stable_id, artist_id, position) VALUES (?, ?, ?)",
                            arguments: [stableId, artistId, basePosition * 100 + index]
                        )
                    }
                }
                try db.execute(sql: "DELETE FROM track_artist WHERE artist_id = ?", arguments: [combinedId])

                // Re-link album_artist_link rows
                let albumRows = try Row.fetchAll(
                    db,
                    sql: "SELECT album_id, position FROM album_artist_link WHERE artist_id = ?",
                    arguments: [combinedId]
                )
                for row in albumRows {
                    let albumId: Int64 = row["album_id"]
                    let basePosition: Int = row["position"]
                    for (index, artistId) in artistIds.enumerated() {
                        try db.execute(
                            sql: "INSERT OR IGNORE INTO album_artist_link (album_id, artist_id, position) VALUES (?, ?, ?)",
                            arguments: [albumId, artistId, basePosition * 100 + index]
                        )
                    }
                }
                try db.execute(sql: "DELETE FROM album_artist_link WHERE artist_id = ?", arguments: [combinedId])

                // Repoint primary references BEFORE deleting the combined row:
                // album.artist_id cascades on artist deletion, so a stale
                // reference would take whole albums down with it
                try db.execute(sql: "UPDATE track SET artist_id = ? WHERE artist_id = ?", arguments: [primaryId, combinedId])
                try db.execute(sql: "UPDATE album SET artist_id = ? WHERE artist_id = ?", arguments: [primaryId, combinedId])

                try db.execute(sql: "DELETE FROM artist WHERE id = ?", arguments: [combinedId])
                print("🎤 Split combined artist '\(combinedArtist.name)' into: \(names.joined(separator: ", "))")
            }
        }
    }

    /// Merges albums that were split because their tracks' artist strings
    /// differed (featured guests - issue #81): same normalized title, at
    /// least one shared artist, and no conflicting year. Keeps the entry
    /// with the most tracks. Idempotent - merged duplicates are deleted.
    func migrateMergeSplitAlbums() throws {
        try write { db in
            let albums = try Album.fetchAll(db)
            var groups: [String: [Album]] = [:]
            for album in albums {
                groups[self.normalizeAlbumTitle(album.title).lowercased(), default: []].append(album)
            }

            for (_, group) in groups where group.count > 1 {
                // An album's full artist set: primary artist, linked album
                // artists, and every artist credited on its tracks
                func artistSet(for albumId: Int64, primary: Int64?) throws -> Set<Int64> {
                    var ids = Set(try Int64.fetchAll(db, sql: """
                        SELECT artist_id FROM album_artist_link WHERE album_id = ?
                        UNION SELECT artist_id FROM track WHERE album_id = ? AND artist_id IS NOT NULL
                        UNION SELECT ta.artist_id FROM track_artist ta
                              JOIN track t ON t.stable_id = ta.track_stable_id
                              WHERE t.album_id = ?
                    """, arguments: [albumId, albumId, albumId]))
                    if let primary { ids.insert(primary) }
                    return ids
                }

                let ranked: [(album: Album, trackCount: Int)] = try group.compactMap { album in
                    guard let id = album.id else { return nil }
                    let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM track WHERE album_id = ?", arguments: [id]) ?? 0
                    return (album, count)
                }.sorted { $0.trackCount > $1.trackCount }

                guard let keeper = ranked.first, let keeperId = keeper.album.id else { continue }
                var keeperArtists = try artistSet(for: keeperId, primary: keeper.album.artistId)

                for entry in ranked.dropFirst() {
                    guard let dupId = entry.album.id else { continue }
                    let dupArtists = try artistSet(for: dupId, primary: entry.album.artistId)
                    // Only merge albums that share an artist - same-titled
                    // albums by unrelated artists are legitimately separate
                    guard !keeperArtists.isDisjoint(with: dupArtists) else { continue }
                    if let keeperYear = keeper.album.year, let dupYear = entry.album.year,
                       keeperYear != dupYear { continue }

                    try db.execute(sql: "UPDATE track SET album_id = ? WHERE album_id = ?", arguments: [keeperId, dupId])
                    try db.execute(sql: """
                        INSERT OR IGNORE INTO album_artist_link (album_id, artist_id, position)
                        SELECT ?, artist_id, position + 1000 FROM album_artist_link WHERE album_id = ?
                    """, arguments: [keeperId, dupId])
                    try db.execute(sql: "DELETE FROM album WHERE id = ?", arguments: [dupId])
                    keeperArtists.formUnion(dupArtists)
                    print("💿 Merged split album '\(entry.album.title)' into '\(keeper.album.title)'")
                }
            }
        }
    }

    /// Purges stale link rows, empty albums, and artists nothing references.
    /// Runs after every track deletion and once at startup, so libraries
    /// damaged by the old deleteTrack (which leaked track_artist rows and
    /// kept empty artists alive - issue #74) heal on next launch.
    func cleanupOrphanedLibraryEntries() throws {
        try write { db in
            // Link rows for tracks that no longer exist - track_artist has no
            // FK to track, so these never cascade and must be purged manually
            try db.execute(sql: """
                DELETE FROM track_artist
                WHERE track_stable_id NOT IN (SELECT stable_id FROM track)
            """)

            // Delete albums that have no tracks referencing them
            try db.execute(sql: """
                DELETE FROM album
                WHERE id NOT IN (
                    SELECT DISTINCT album_id
                    FROM track
                    WHERE album_id IS NOT NULL
                )
            """)

            // Link rows for albums that no longer exist - the FK cascade
            // covers this when foreign keys are on, but don't rely on it
            // (older app versions may have written without the pragma)
            try db.execute(sql: """
                DELETE FROM album_artist_link
                WHERE album_id NOT IN (SELECT id FROM album)
            """)

            // Ensure every surviving album's primary artist_id is represented
            // in album_artist_link so album artists never lose their link.
            try db.execute(sql: """
                INSERT OR IGNORE INTO album_artist_link (album_id, artist_id, position)
                SELECT id, artist_id, 0
                FROM album
                WHERE artist_id IS NOT NULL
            """)

            // Delete artists that nothing references. Crucially include
            // album.artist_id so ON DELETE CASCADE on album(artist_id) can
            // NEVER silently cascade-delete albums whose tracks still exist
            // (issue #144).
            try db.execute(sql: """
                DELETE FROM artist
                WHERE id NOT IN (
                    SELECT DISTINCT artist_id
                    FROM track
                    WHERE artist_id IS NOT NULL
                    UNION
                    SELECT DISTINCT artist_id
                    FROM track_artist
                    UNION
                    SELECT DISTINCT artist_id
                    FROM album_artist_link
                    UNION
                    SELECT DISTINCT artist_id
                    FROM album
                    WHERE artist_id IS NOT NULL
                )
            """)
        }
    }

    // MARK: - Playlist operations

    private static func folderPlaylist(
        in db: Database,
        matchingPath folderPath: String
    ) throws -> Playlist? {
        let normalizedFolderPath = standardizedPath(folderPath)

        if let exact = try Playlist
            .filter([folderPath, normalizedFolderPath].contains(Column("folder_path")))
            .filter(Column("is_folder_synced") == true)
            .fetchOne(db) {
            return exact
        }

        let persistenceKey = folderPersistenceKey(forPath: normalizedFolderPath)
        return try Playlist
            .filter(Column("is_folder_synced") == true)
            .fetchAll(db)
            .first { playlist in
                guard let existingPath = playlist.folderPath else { return false }
                return Self.folderPath(existingPath, matchesPersistenceKey: persistenceKey)
            }
    }

    /// The slug a playlist titled `title` is stored under. Slugs are UNIQUE,
    /// so titles differing only in case (or a space for a dash) are the same
    /// playlist as far as the database goes.
    static func playlistSlug(for title: String) -> String {
        title
            .lowercased()
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: " ", with: "-")
    }

    /// The listener's playlist already titled `title` (any case), which a
    /// new one of that name joins rather than duplicates. Matched on the
    /// title, not the slug: a renamed playlist keeps its original slug (it
    /// is the iCloud state's identity), so "Rock" renamed "Jazz" still holds
    /// "rock" - matching that sent songs for a new "Rock" into "Jazz". Folder
    /// playlists mirror their folder and are never joined.
    func playlist(matchingTitle title: String) throws -> Playlist? {
        let wanted = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return try read { db in
            try Playlist
                .filter(Column("is_folder_synced") == false)
                .fetchAll(db)
                .first { $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == wanted }
        }
    }

    /// `title`, or "title 2", "title 3"... when a playlist already has it -
    /// for playlists named by the app (a saved mix), never meant to merge
    /// into one the listener made.
    func availablePlaylistTitle(_ title: String) throws -> String {
        var candidate = title
        var suffix = 2
        while try playlist(matchingTitle: candidate) != nil {
            candidate = "\(title) \(suffix)"
            suffix += 1
        }
        return candidate
    }

    func createPlaylist(title: String) throws -> Playlist {
        return try write { db in
            // Only the slug may be taken (a renamed playlist, a folder of the
            // same name): the UNIQUE key gets a suffix, as folder playlists'
            // do, rather than failing the creation.
            let generatedSlug = Self.playlistSlug(for: title)
            let baseSlug = generatedSlug.isEmpty ? "playlist" : generatedSlug
            var slug = baseSlug
            var suffix = 2
            while try Playlist.filter(Column("slug") == slug).fetchOne(db) != nil {
                slug = "\(baseSlug)-\(suffix)"
                suffix += 1
            }
            let now = Int64(Date().timeIntervalSince1970)
            let playlist = Playlist(
                id: nil,
                slug: slug,
                title: title,
                createdAt: now,
                updatedAt: now,
                lastPlayedAt: 0,
                folderPath: nil,
                isFolderSynced: false,
                lastFolderSync: nil
            )
            return try playlist.insertAndFetch(db)!
        }
    }

    func createFolderPlaylist(title: String, folderPath: String) throws -> Playlist {
        return try write { db in
            let normalizedFolderPath = Self.standardizedPath(folderPath)
            let persistenceKey = Self.folderPersistenceKey(forPath: normalizedFolderPath)
            let folderName = URL(fileURLWithPath: normalizedFolderPath).lastPathComponent

            // New tombstones use a container-independent key for local
            // Documents folders. Also honor the absolute-path form written by
            // recent builds and the bare folder name written by legacy builds.
            let tombstones = try String.fetchAll(
                db,
                sql: "SELECT folder_path FROM deleted_folder_playlist"
            )
            let wasDeleted = tombstones.contains { tombstone in
                tombstone == persistenceKey
                    || tombstone == folderName
                    || tombstone == folderPath
                    || tombstone == normalizedFolderPath
                    || Self.folderPath(tombstone, matchesPersistenceKey: persistenceKey)
            }

            if wasDeleted {
                print("⛔ Folder playlist '\(folderName)' was previously deleted by user, skipping recreation")
                throw DatabaseError.folderPlaylistDeleted
            }

            let now = Int64(Date().timeIntervalSince1970)

            // Match local folders by their Documents-relative identity as
            // well as their literal path. On a restored device, repair the
            // surviving playlist row to point at the current container.
            if var existingPlaylist = try Self.folderPlaylist(in: db, matchingPath: normalizedFolderPath) {
                if existingPlaylist.folderPath != normalizedFolderPath {
                    existingPlaylist.folderPath = normalizedFolderPath
                    existingPlaylist.updatedAt = Int64(Date().timeIntervalSince1970)
                    try existingPlaylist.update(db)
                    print("📁 Updated relocated folder playlist path: \(normalizedFolderPath)")
                }
                print("📁 Folder playlist already exists: \(existingPlaylist.title)")
                return existingPlaylist
            }

            // Slugs are unique database keys, but folder titles are not unique.
            // Preserve manual playlists and same-named folders as separate rows.
            let generatedBaseSlug = title.lowercased().replacingOccurrences(of: " ", with: "-")
            let baseSlug = generatedBaseSlug.isEmpty ? "folder" : generatedBaseSlug
            var slug = baseSlug
            if try Playlist.filter(Column("slug") == slug).fetchOne(db) != nil {
                let pathHash = String(Self.generatePathStableId(forPath: normalizedFolderPath).prefix(12))
                slug = "\(baseSlug)-folder-\(pathHash)"
                var suffix = 2
                while try Playlist.filter(Column("slug") == slug).fetchOne(db) != nil {
                    slug = "\(baseSlug)-folder-\(pathHash)-\(suffix)"
                    suffix += 1
                }
            }

            let playlist = Playlist(
                id: nil,
                slug: slug,
                title: title,
                createdAt: now,
                updatedAt: now,
                lastPlayedAt: 0,
                folderPath: normalizedFolderPath,
                isFolderSynced: true,
                lastFolderSync: now
            )
            print("📁 Creating folder-synced playlist: \(title) -> \(normalizedFolderPath)")
            return try playlist.insertAndFetch(db)!
        }
    }

    enum DatabaseError: Error {
        case folderPlaylistDeleted
    }

    func getAllPlaylists() throws -> [Playlist] {
        return try read { db in
            return try Playlist.order(Column("last_played_at").desc, Column("updated_at").desc).fetchAll(db)
        }
    }

    func searchPlaylists(query: String, limit: Int = 15) throws -> [Playlist] {
        return try read { db in
            let pattern = "%\(query)%"
            return try Playlist
                .filter(Column("title").like(pattern))
                .order(Column("title"))
                .limit(limit)
                .fetchAll(db)
        }
    }

    func searchTracks(query: String, limit: Int = 50) throws -> [Track] {
        return try read { db in
            try self.rankedTrackSearch(in: db, query: query, limit: limit)
        }
    }

    func getFolderPlaylist(forPath folderPath: String) throws -> Playlist? {
        return try read { db in
            try Self.folderPlaylist(in: db, matchingPath: folderPath)
        }
    }

    func addToPlaylist(playlistId: Int64, trackStableId: String) throws {
        print("🎵 Adding track \(trackStableId) to playlist \(playlistId)")
        try write { db in
            // Check if track is already in playlist
            let existingItem = try PlaylistItem
                .filter(Column("playlist_id") == playlistId && Column("track_stable_id") == trackStableId)
                .fetchOne(db)

            if existingItem != nil {
                print("⚠️ Track already in playlist")
                return
            }

            // Get the next position in the playlist
            let maxPosition = try PlaylistItem
                .filter(Column("playlist_id") == playlistId)
                .select(max(Column("position")))
                .asRequest(of: Int.self)
                .fetchOne(db) ?? 0

            let playlistItem = PlaylistItem(playlistId: playlistId, position: maxPosition + 1, trackStableId: trackStableId)
            print("🎵 Creating playlist item with position \(maxPosition + 1)")
            try playlistItem.insert(db)
            let now = Int64(Date().timeIntervalSince1970)
            _ = try Playlist
                .filter(Column("id") == playlistId)
                .updateAll(db, Column("updated_at").set(to: now))
            print("✅ Successfully added track to playlist")
        }
    }

    func removeFromPlaylist(playlistId: Int64, trackStableId: String) throws {
        try write { db in
            let deleted = try PlaylistItem
                .filter(Column("playlist_id") == playlistId && Column("track_stable_id") == trackStableId)
                .deleteAll(db)
            if deleted > 0 {
                let now = Int64(Date().timeIntervalSince1970)
                _ = try Playlist
                    .filter(Column("id") == playlistId)
                    .updateAll(db, Column("updated_at").set(to: now))
            }
        }
    }

    func reorderPlaylistItems(playlistId: Int64, from sourceIndex: Int, to destinationIndex: Int) throws {
        print("🔄 Database: Reordering playlist items from \(sourceIndex) to \(destinationIndex)")
        try write { db in
            // Get all playlist items ordered by position
            let items = try PlaylistItem
                .filter(Column("playlist_id") == playlistId)
                .order(Column("position"))
                .fetchAll(db)

            guard sourceIndex >= 0 && sourceIndex < items.count &&
                  destinationIndex >= 0 && destinationIndex < items.count else {
                print("❌ Invalid indices for reordering")
                return
            }

            // Remove the item from the source position
            var mutableItems = items
            let movedItem = mutableItems.remove(at: sourceIndex)

            // Insert at the destination position
            mutableItems.insert(movedItem, at: destinationIndex)

            // Two-phase update using temporary negative positions so
            // PRIMARY KEY (playlist_id, position) never collides regardless of
            // how large existing positions have grown.
            print("🔄 Phase 1: Shifting positions to avoid conflicts")
            for (index, item) in mutableItems.enumerated() {
                _ = try PlaylistItem
                    .filter(Column("playlist_id") == playlistId &&
                           Column("track_stable_id") == item.trackStableId)
                    .updateAll(db, Column("position").set(to: -(index + 1)))
            }

            // Phase 2: Set final positions
            print("🔄 Phase 2: Setting final positions")
            for (index, item) in mutableItems.enumerated() {
                _ = try PlaylistItem
                    .filter(Column("playlist_id") == playlistId &&
                           Column("track_stable_id") == item.trackStableId)
                    .updateAll(db, Column("position").set(to: index))
            }

            let now = Int64(Date().timeIntervalSince1970)
            _ = try Playlist
                .filter(Column("id") == playlistId)
                .updateAll(db, Column("updated_at").set(to: now))

            print("✅ Successfully reordered playlist items")
        }
    }

    /// Replaces a playlist's items and metadata from a newer cloud state file
    /// in a single transaction (preserving exact order, removals, and renames).
    func replacePlaylistFromCloud(
        playlistId: Int64,
        title: String,
        updatedAt: Int64,
        trackStableIds: [String]
    ) throws {
        try write { db in
            _ = try PlaylistItem
                .filter(Column("playlist_id") == playlistId)
                .deleteAll(db)

            var seen = Set<String>()
            let uniqueTrackIds = trackStableIds.filter { seen.insert($0).inserted }
            for (index, trackId) in uniqueTrackIds.enumerated() {
                let item = PlaylistItem(playlistId: playlistId, position: index, trackStableId: trackId)
                try item.insert(db)
            }

            _ = try Playlist
                .filter(Column("id") == playlistId)
                .updateAll(
                    db,
                    Column("title").set(to: title),
                    Column("updated_at").set(to: updatedAt)
                )
        }
    }

    func getPlaylistItems(playlistId: Int64) throws -> [PlaylistItem] {
        return try read { db in
            return try PlaylistItem
                .filter(Column("playlist_id") == playlistId)
                .order(Column("position"))
                .fetchAll(db)
        }
    }

    /// Each playlist's songs in playlist order, for many playlists in one
    /// query - what `getPlaylistItems` followed by
    /// `getTracksByStableIdsPreservingOrder` gives for one, without two
    /// queries per playlist (Library, Home and the playlist grid each did
    /// that for every playlist they show). Items whose song is gone are
    /// left out and a song listed twice appears twice, as there.
    func getTracksForPlaylists(_ playlistIds: [Int64]) throws -> [Int64: [Track]] {
        guard !playlistIds.isEmpty else { return [:] }
        return try read { db in
            var result: [Int64: [Track]] = [:]
            // Chunked: SQLite caps the number of bound parameters.
            for start in stride(from: 0, to: playlistIds.count, by: 500) {
                let chunk = Array(playlistIds[start..<min(start + 500, playlistIds.count)])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                // A cursor, decoded row by row as Track.fetchAll does: fetchAll
                // would first copy every row - thirty columns each - and made
                // this slower than the per-playlist queries it replaces.
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT track.*, playlist_item.playlist_id AS item_playlist_id
                        FROM playlist_item
                        JOIN track ON track.stable_id = playlist_item.track_stable_id
                        WHERE playlist_item.playlist_id IN (\(placeholders))
                        ORDER BY playlist_item.playlist_id, playlist_item.position
                    """,
                    arguments: StatementArguments(chunk)
                )
                while let row = try rows.next() {
                    let playlistId: Int64 = row["item_playlist_id"]
                    result[playlistId, default: []].append(try Track(row: row))
                }
            }
            return result
        }
    }

    /// Per playlist: how many items it has, and the total length of the
    /// songs still in the library - what a playlist entity shows - in one
    /// grouped query rather than loading every playlist's songs.
    func getPlaylistItemStats() throws -> [Int64: (itemCount: Int, durationMs: Int)] {
        return try read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT playlist_item.playlist_id AS playlist_id,
                       COUNT(*) AS item_count,
                       COALESCE(SUM(track.duration_ms), 0) AS duration_ms
                FROM playlist_item
                LEFT JOIN track ON track.stable_id = playlist_item.track_stable_id
                GROUP BY playlist_item.playlist_id
            """)
            var result: [Int64: (itemCount: Int, durationMs: Int)] = [:]
            for row in rows {
                result[row["playlist_id"]] = (row["item_count"], row["duration_ms"])
            }
            return result
        }
    }

    func isTrackInPlaylist(playlistId: Int64, trackStableId: String) throws -> Bool {
        return try read { db in
            return try PlaylistItem
                .filter(Column("playlist_id") == playlistId && Column("track_stable_id") == trackStableId)
                .fetchOne(db) != nil
        }
    }

    func deletePlaylist(playlistId: Int64) throws {
        print("🗑️ Database: Deleting playlist with ID - \(playlistId)")
        let deletedCount = try write { db in
            // Check if this is a folder-synced playlist
            if let playlist = try Playlist.filter(Column("id") == playlistId).fetchOne(db),
               let folderPath = playlist.folderPath,
               playlist.isFolderSynced {
                let persistenceKey = Self.folderPersistenceKey(forPath: folderPath)

                // Add to deleted folder playlists table to prevent recreation
                let now = Int64(Date().timeIntervalSince1970)
                try db.execute(
                    sql: "INSERT OR REPLACE INTO deleted_folder_playlist (folder_path, deleted_at) VALUES (?, ?)",
                    arguments: [persistenceKey, now]
                )
                print("📝 Marked folder playlist '\(persistenceKey)' as deleted to prevent recreation")
            }

            return try Playlist.filter(Column("id") == playlistId).deleteAll(db)
        }
        print("🗑️ Database: Deleted \(deletedCount) playlist(s)")
    }

    func getAllFolderPlaylists() throws -> [Playlist] {
        return try read { db in
            try Playlist.filter(Column("is_folder_synced") == true).fetchAll(db)
        }
    }

    /// Clears the "don't recreate" tombstones so folder playlists come back
    /// on the next scan when the user re-enables auto-creation
    func clearDeletedFolderPlaylistTombstones() throws {
        try write { db in
            try db.execute(sql: "DELETE FROM deleted_folder_playlist")
        }
    }

    func renamePlaylist(playlistId: Int64, newTitle: String) throws {
        print("✏️ Database: Renaming playlist \(playlistId) to '\(newTitle)'")
        let now = Int64(Date().timeIntervalSince1970)
        let updatedCount = try write { db in
            return try Playlist
                .filter(Column("id") == playlistId)
                .updateAll(db,
                    Column("title").set(to: newTitle),
                    Column("updated_at").set(to: now)
                )
        }
        print("✏️ Database: Updated \(updatedCount) playlist(s)")
    }

    func syncPlaylistWithFolder(playlistId: Int64, trackStableIds: [String]) throws {
        print("🔄 Syncing playlist \(playlistId) with folder tracks (additive-only sync)")

        try write { db in
            // Get current playlist items
            let currentItems = try PlaylistItem.filter(Column("playlist_id") == playlistId).fetchAll(db)
            let currentTrackIds = Set(currentItems.map { $0.trackStableId })
            let requestedTrackIds = Set(trackStableIds)
            let indexedTrackIds: Set<String>
            if requestedTrackIds.isEmpty {
                indexedTrackIds = []
            } else {
                indexedTrackIds = Set(
                    try Track
                        .filter(Array(requestedTrackIds).contains(Column("stable_id")))
                        .select(Column("stable_id"))
                        .asRequest(of: String.self)
                        .fetchAll(db)
                )
            }

            // Only add tracks that are in the folder but not in the playlist
            // This preserves user additions and doesn't remove files. Only IDs
            // backed by a track row are eligible because playlist_item has no
            // foreign key to enforce that invariant for us.
            let tracksToAdd = indexedTrackIds.subtracting(currentTrackIds)

            print("🔄 Folder sync: Adding \(tracksToAdd.count) new tracks from folder")

            // Add new tracks from folder
            let maxPositionQuery = try PlaylistItem
                .filter(Column("playlist_id") == playlistId)
                .select(max(Column("position")))
                .asRequest(of: Int?.self)
                .fetchOne(db)

            let maxPosition: Int
            if let position = maxPositionQuery, let unwrappedPosition = position {
                maxPosition = unwrappedPosition
            } else {
                maxPosition = -1
            }

            var position = maxPosition + 1
            for trackId in tracksToAdd {
                let item = PlaylistItem(playlistId: playlistId, position: position, trackStableId: trackId)
                try item.insert(db)
                position += 1
            }

            // Update last folder sync timestamp
            let now = Int64(Date().timeIntervalSince1970)
            _ = try Playlist
                .filter(Column("id") == playlistId)
                .updateAll(db, Column("last_folder_sync").set(to: now))
        }
    }

    func getFolderSyncedPlaylists() throws -> [Playlist] {
        return try read { db in
            return try Playlist.filter(Column("is_folder_synced") == true).fetchAll(db)
        }
    }

    func updatePlaylistAccessed(playlistId: Int64) throws {
        print("⏰ Database: Updating playlist \(playlistId) last accessed time")
        let now = Int64(Date().timeIntervalSince1970)
        let updatedCount = try write { db in
            return try Playlist
                .filter(Column("id") == playlistId)
                .updateAll(db, Column("updated_at").set(to: now))
        }
        print("⏰ Database: Updated \(updatedCount) playlist(s)")
    }

    func updatePlaylistLastPlayed(playlistId: Int64) throws {
        print("🎵 Database: Updating playlist \(playlistId) last played time")
        let now = Int64(Date().timeIntervalSince1970)
        let updatedCount = try write { db in
            return try Playlist
                .filter(Column("id") == playlistId)
                .updateAll(db, Column("last_played_at").set(to: now))
        }
        print("🎵 Database: Updated \(updatedCount) playlist(s) last played time")
    }

    func updatePlaylistCustomCover(playlistId: Int64, imagePath: String?) throws {
        print("🎨 Database: Updating playlist \(playlistId) custom cover to '\(imagePath ?? "nil")'")
        let now = Int64(Date().timeIntervalSince1970)
        let updatedCount = try write { db in
            return try Playlist
                .filter(Column("id") == playlistId)
                .updateAll(db,
                    Column("custom_cover_image_path").set(to: imagePath),
                    Column("updated_at").set(to: now)
                )
        }
        print("🎨 Database: Updated \(updatedCount) playlist(s) custom cover")
    }

    // MARK: - EQ Operations

    func getAllEQPresets() async throws -> [EQPreset] {
        return try read { db in
            return try EQPreset.order(Column("name")).fetchAll(db)
        }
    }

    func getEQPreset(id: Int64) async throws -> EQPreset? {
        return try read { db in
            return try EQPreset.filter(Column("id") == id).fetchOne(db)
        }
    }

    func saveEQPreset(_ preset: EQPreset) async throws -> EQPreset {
        return try write { db in
            return try preset.insertAndFetch(db) ?? preset
        }
    }

    func deleteEQPreset(_ preset: EQPreset) async throws {
        _ = try write { db in
            try preset.delete(db)
        }
    }

    func getBands(for preset: EQPreset) async throws -> [EQBand] {
        guard let presetId = preset.id else { return [] }
        return try read { db in
            return try EQBand
                .filter(Column("preset_id") == presetId)
                .order(Column("band_index"))
                .fetchAll(db)
        }
    }

    func saveEQBand(_ band: EQBand) async throws {
        try write { db in
            try band.save(db)
        }
    }

    func getEQSettings() async throws -> EQSettings? {
        return try read { db in
            return try EQSettings.fetchOne(db)
        }
    }

    func saveEQSettings(_ settings: EQSettings) async throws {
        try write { db in
            // Delete existing settings first (there should only be one row)
            try EQSettings.deleteAll(db)
            try settings.save(db)
        }
    }

    // MARK: - Per-Device EQ Operations

    func getAllEQAudioDevices() async throws -> [EQAudioDevice] {
        return try read { db in
            try EQAudioDevice
                .order(
                    Column("match_scope").asc,
                    Column("last_connected_at").desc,
                    Column("name").collating(.localizedCaseInsensitiveCompare).asc
                )
                .fetchAll(db)
        }
    }

    func getEQAudioDevice(id: Int64) async throws -> EQAudioDevice? {
        return try read { db in
            try EQAudioDevice.fetchOne(db, key: id)
        }
    }

    @discardableResult
    func upsertEQAudioDevice(_ device: EQAudioDevice) async throws -> EQAudioDevice {
        return try write { db in
            if var existing = try EQAudioDevice
                .filter(Column("device_key") == device.deviceKey)
                .fetchOne(db) {
                existing.name = device.name
                existing.portKind = device.portKind
                existing.matchScope = device.matchScope
                if let uid = device.portUID, !uid.isEmpty {
                    existing.portUID = uid
                }
                if !device.isCustom {
                    existing.isCustom = false
                }
                if let lastConnected = device.lastConnectedAt {
                    existing.lastConnectedAt = max(existing.lastConnectedAt ?? 0, lastConnected)
                }
                existing.updatedAt = device.updatedAt
                try existing.update(db)
                return existing
            }

            if let uid = device.portUID, !uid.isEmpty,
               device.matchScope == .specificDevice,
               var existingByUID = try EQAudioDevice
                .filter(Column("port_uid") == uid && Column("match_scope") == DeviceMatchScope.specificDevice.rawValue)
                .fetchOne(db) {
                existingByUID.name = device.name
                existingByUID.portKind = device.portKind
                existingByUID.isCustom = false
                if let lastConnected = device.lastConnectedAt {
                    existingByUID.lastConnectedAt = max(existingByUID.lastConnectedAt ?? 0, lastConnected)
                }
                existingByUID.updatedAt = device.updatedAt
                try existingByUID.update(db)
                return existingByUID
            }

            var inserted = device
            try inserted.insert(db)
            inserted.id = db.lastInsertedRowID
            return inserted
        }
    }

    func deleteEQAudioDevice(id: Int64) async throws {
        try write { db in
            _ = try EQAudioDevice.deleteOne(db, key: id)
        }
    }

    func getAllEQDeviceProfiles() async throws -> [EQDeviceProfile] {
        return try read { db in
            try EQDeviceProfile
                .order(Column("updated_at").desc)
                .fetchAll(db)
        }
    }

    @discardableResult
    func saveEQDeviceProfile(_ profile: EQDeviceProfile) async throws -> EQDeviceProfile {
        return try write { db in
            if var existing = try EQDeviceProfile
                .filter(Column("device_id") == profile.deviceId)
                .fetchOne(db) {
                existing.isEnabled = profile.isEnabled
                existing.eqEnabled = profile.eqEnabled
                existing.presetId = profile.presetId
                existing.globalGain = profile.globalGain
                existing.reverbEnabled = profile.reverbEnabled
                existing.reverbPreset = profile.reverbPreset
                existing.reverbWetDryMix = profile.reverbWetDryMix
                existing.updatedAt = profile.updatedAt
                try existing.update(db)
                return existing
            }

            var inserted = profile
            try inserted.insert(db)
            inserted.id = db.lastInsertedRowID
            return inserted
        }
    }

    func deleteEQDeviceProfile(forDeviceId deviceId: Int64) async throws {
        try write { db in
            _ = try EQDeviceProfile
                .filter(Column("device_id") == deviceId)
                .deleteAll(db)
        }
    }
}

private extension String {
    var cosmosSearchNormalized: String {
        let folded = folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: .current
        )
        // One scalar view, not a String per scalar joined afterwards: this
        // runs on every title in the library during a fuzzy search.
        var scalars = String.UnicodeScalarView()
        for scalar in folded.unicodeScalars {
            scalars.append(CharacterSet.alphanumerics.contains(scalar) ? scalar : " ")
        }
        let searchable = String(scalars)
        return searchable
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .joined(separator: " ")
    }

    func cosmosSearchSimilarity(to other: String) -> Double {
        CosmosFuzzyQuery(self).similarity(to: other, minimum: nil) ?? 0
    }
}

/// A query normalized once and compared with many titles - see
/// `rankedTrackSearch`. `similarity` is exactly `cosmosSearchSimilarity`.
private struct CosmosFuzzyQuery {
    let characters: [Character]
    let string: String

    init(_ query: String) {
        string = query.cosmosSearchNormalized
        characters = Array(string)
    }

    /// The similarity of the query to `other`, 0...1; nil when `minimum` is
    /// given and the title cannot reach it. The edit distance is at least
    /// the difference in length, so a title whose length alone rules it
    /// out is never compared character by character.
    func similarity(to other: String, minimum: Double?) -> Double? {
        let rightString = other.cosmosSearchNormalized
        let left = characters
        let right = Array(rightString)
        guard !left.isEmpty, !right.isEmpty else { return minimum == nil ? 0 : nil }
        let leftString = string
        if leftString == rightString { return 1 }
        if rightString.contains(leftString) { return 0.95 }

        let longest = Double(max(left.count, right.count))
        if let minimum, 1 - Double(abs(left.count - right.count)) / longest < minimum { return nil }

        // Two rows reused for the whole table rather than two arrays
        // allocated per character of the query.
        var previous = Array(0...right.count)
        var current = Array(repeating: 0, count: right.count + 1)
        for (leftIndex, leftCharacter) in left.enumerated() {
            current[0] = leftIndex + 1
            for (rightIndex, rightCharacter) in right.enumerated() {
                current[rightIndex + 1] = Swift.min(
                    current[rightIndex] + 1,
                    previous[rightIndex + 1] + 1,
                    previous[rightIndex] + (leftCharacter == rightCharacter ? 0 : 1)
                )
            }
            swap(&previous, &current)
        }
        let score = 1 - Double(previous[right.count]) / longest
        if let minimum, score < minimum { return nil }
        return score
    }
}

// MARK: - Suspension coordination (0xdead10cc)

/// Suspends GRDB when the app is about to be suspended by iOS.
///
/// The database lives in the app group container. If SQLite still holds a
/// file lock when the process is suspended, the kernel kills the app with
/// 0xdead10cc - the most frequent crash across all shipped versions.
///
/// Background audio keeps the process alive and legitimately writing (play
/// counts, queue state), so the database is only suspended while the app is
/// backgrounded AND playback is genuinely idle. Decoder loads and queue
/// advances remain active even though `PlayerEngine.isPlaying` briefly becomes
/// false during cleanup. It resumes on foregrounding or synchronously when a
/// playback transition starts (e.g. from the lock screen or a remote command).
@MainActor
final class DatabaseSuspensionCoordinator {
    static let shared = DatabaseSuspensionCoordinator()

    private var observers: [NSObjectProtocol] = []
    private var isInBackground = false
    private var isPlaybackActivityActive = false
    /// Requests (Siri, shortcuts) that need the database awake while they
    /// run. A count, separate from playback: playback state updates set the
    /// flag above freely, and with one shared flag they switched it off in
    /// the middle of a request, whose next write then failed.
    private var holds = 0
    private var isSuspended = false

    private init() {}

    /// `assumingIdlePlayback`: for a launch that stayed in the background.
    /// Keeps what PlayerEngine has reported so far instead of reading it -
    /// which would build the player for a background task that never plays
    /// (PlayerEngine reports every change through setPlaybackActivityActive,
    /// started or not).
    func start(assumingIdlePlayback: Bool = false) {
        guard observers.isEmpty else { return }

        let backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { @Sendable _ in
            Task { @MainActor in
                let coordinator = DatabaseSuspensionCoordinator.shared
                coordinator.isInBackground = true
                coordinator.apply()
            }
        }
        observers.append(backgroundObserver)

        let foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: nil
        ) { @Sendable _ in
            Task { @MainActor in
                let coordinator = DatabaseSuspensionCoordinator.shared
                coordinator.isInBackground = false
                coordinator.apply()
                // apply() is a no-op when the database was never suspended -
                // the app was backgrounded while playing - so the scan that a
                // *previous* suspension abandoned would otherwise stay
                // abandoned. Resuming is only appropriate here, in the
                // foreground; see resumeScanIfAppropriate().
                coordinator.resumeScanIfAppropriate()
            }
        }
        observers.append(foregroundObserver)

        // A CarPlay-only or other background launch starts here without ever
        // posting didEnterBackground, so assuming the foreground left the
        // database unsuspended until a full foreground/background cycle.
        isInBackground = UIApplication.shared.applicationState == .background
        if !assumingIdlePlayback {
            isPlaybackActivityActive = PlayerEngine.shared.keepsDatabaseActive
        }
        apply()
    }

    /// GRDB only suspends databases that exist when the notification is
    /// posted. A launch straight into the background suspends before the
    /// database is opened, which then stayed live - holding its app-group
    /// file lock through the suspension that follows (0xdead10cc).
    func databaseDidOpen() {
        guard isSuspended else { return }
        NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
        print("🛑 Database suspended on opening (backgrounded, not playing)")
    }

    /// Called directly from PlayerEngine's activity properties. This must be
    /// synchronous on the main actor: dispatching through an unstructured Task
    /// let a transient `isPlaying = false` suspend GRDB during the load's 10 ms
    /// cleanup yield, aborting writes before the later resume task could run.
    func setPlaybackActivityActive(_ active: Bool) {
        guard active != isPlaybackActivityActive else { return }
        isPlaybackActivityActive = active
        apply()
    }

    /// Keeps the database awake until the matching `endHold()`.
    func beginHold() {
        holds += 1
        apply()
    }

    func endHold() {
        holds = max(0, holds - 1)
        apply()
    }

    private func apply() {
        let shouldSuspend = isInBackground && !isPlaybackActivityActive && holds == 0
        guard shouldSuspend != isSuspended else { return }
        isSuspended = shouldSuspend

        // Take the scanner down BEFORE suspending, never after. Suspension
        // makes in-flight writes throw SQLITE_INTERRUPT/SQLITE_ABORT, and the
        // indexer's per-file error handling had no way to tell those from a
        // corrupt file: backgrounding the app mid-scan recorded a burst of
        // bogus file failures, which withheld lastLibraryScanDate and made the
        // whole library re-scan on the next launch. Stopping first means those
        // writes are never attempted; the scan is simply abandoned and retried
        // when the app returns to the foreground.
        //
        // The database is not kept alive for the scan instead: it lives in the
        // app group container, and a held SQLite lock at suspension is the
        // 0xdead10cc kill this whole class exists to prevent.
        if shouldSuspend, let indexer = LibraryIndexer.sharedIfInitialized, indexer.isIndexing {
            print("⏸️ Stopping the library scan before suspending the database")
            indexer.stop()
        }

        NotificationCenter.default.post(
            name: shouldSuspend ? Database.suspendNotification : Database.resumeNotification,
            object: nil
        )
        print(shouldSuspend
            ? "🛑 Database suspended (backgrounded, not playing)"
            : "▶️ Database resumed")

        // ...and pick that scan back up, now that the database is live again.
        if !shouldSuspend {
            resumeScanIfAppropriate()
        }
    }

    /// Restarts a scan that a suspension abandoned - but only in the
    /// foreground.
    ///
    /// A stopped scan publishes no completion, so nothing else would ever run
    /// its favourites sync, iCloud playlist restoration or maintenance: the
    /// app's own foreground handler only starts a scan when the scan-interval
    /// cooldown allows one, which never covers a manual sync or a library set
    /// to "manual only". Hence resuming at all.
    ///
    /// The background check is what keeps that from turning into a treadmill.
    /// This coordinator watches every `isPlaying` change, so while the app is
    /// backgrounded each pause suspends the database and stops the scan, and
    /// each resume starts a brand new one - `resumeInterruptedScan()` calls
    /// `start()`, not a checkpoint resume. A few transport taps from the lock
    /// screen or a car therefore re-ran a full library scan several times over,
    /// each one throwing away the progress of the last, while audio was
    /// playing. The abandoned mode is remembered either way, so nothing is
    /// lost by waiting for the app to come back to the foreground.
    fileprivate func resumeScanIfAppropriate() {
        guard !isSuspended, !isInBackground else { return }
        LibraryIndexer.sharedIfInitialized?.resumeInterruptedScan()
    }
}

/// Idempotent `UIBackgroundTaskIdentifier` wrapper whose expiration handler
/// always ends the task cleanly on the main actor.
@MainActor
final class MainActorBackgroundTaskToken {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private var onExpire: (@MainActor () -> Void)?

    var isValid: Bool { identifier != .invalid }

    init(name: String, onExpire: (@MainActor () -> Void)? = nil) {
        self.onExpire = onExpire
        self.identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor in
                self?.expire()
            }
        }
    }

    private func expire() {
        let handler = onExpire
        onExpire = nil
        handler?()
        end()
    }

    func end() {
        onExpire = nil
        guard identifier != .invalid else { return }
        let id = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }
}
