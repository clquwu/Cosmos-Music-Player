//
//  AppCoordinator.swift
//  Cosmos Music Player
//
//  Main app coordinator that manages all services
//

import Foundation
import Combine
import Intents
import UIKit
import AVFoundation
import WidgetKit

extension Dictionary {
    func compactMapKeys<T>(_ transform: (Key) throws -> T?) rethrows -> [T: Value] {
        var result: [T: Value] = [:]
        for (key, value) in self {
            if let transformedKey = try transform(key) {
                result[transformedKey] = value
            }
        }
        return result
    }
}

enum iCloudStatus: Equatable {
    case available
    case notSignedIn
    case containerUnavailable
    case offline
    case authenticationRequired
    case error(Error)
    
    static func == (lhs: iCloudStatus, rhs: iCloudStatus) -> Bool {
        switch (lhs, rhs) {
        case (.available, .available),
             (.notSignedIn, .notSignedIn),
             (.containerUnavailable, .containerUnavailable),
             (.offline, .offline),
             (.authenticationRequired, .authenticationRequired):
            return true
        case (.error, .error):
            return true
        default:
            return false
        }
    }
}

@MainActor
class AppCoordinator: ObservableObject {
    static let shared = AppCoordinator()
    
    @Published var isInitialized = false
    @Published var initializationError: Error?
    @Published var isiCloudAvailable = false
    @Published var iCloudStatus: iCloudStatus = .offline

    @Published var showSyncAlert = false
    
    private var isInitialSyncCompleted = false
    
    let databaseManager = DatabaseManager.shared
    let stateManager = StateManager.shared
    let libraryIndexer = LibraryIndexer.shared
    let playerEngine = PlayerEngine.shared
    let cloudDownloadManager = CloudDownloadManager.shared
    let fileCleanupManager = FileCleanupManager.shared
    
    private var cancellables = Set<AnyCancellable>()
    private var postIndexMaintenanceTask: Task<Void, Never>?
    
    private init() {
        setupBindings()
    }
    
    func initialize() async {
        let signpost = Perf.begin("AppCoordinator.initialize")
        defer { Perf.end("AppCoordinator.initialize", signpost) }
        print("🚀 AppCoordinator.initialize() started")

        // Started before the iCloud work below, which can take seconds: a
        // Play from the lock screen or CarPlay in that window should resume
        // the saved song, not find nothing loaded. Not awaited: when the
        // database cannot be read yet the restore retries for ~2.4 s, and
        // waiting for it here (and again at the end, which started a second
        // round of retries) delayed every launch step behind it by up to
        // ~5 s. Nothing below needs the restored session; CarPlay and the
        // intents await ensureSavedStateRestored() themselves.
        Task { @MainActor [playerEngine] in
            await playerEngine.ensureSavedStateRestored()
        }

        // Resolve the iCloud container once, off the main actor, before
        // anything asks for it. Everything downstream then hits the cache.
        await Task.detached(priority: .userInitiated) {
            StateManager.shared.prewarmiCloudContainer()
        }.value

        // Check iCloud status
        let status = await checkiCloudStatus()
        iCloudStatus = status

        // Notify CloudDownloadManager about status change
        NotificationCenter.default.post(name: NSNotification.Name("iCloudAuthStatusChanged"), object: nil)

        // Check if we should auto-scan based on last scan date (or once if this
        // launch ran the one-time orphan-album recovery for issue #144).
        let settings = DeleteSettings.load()
        print("📅 Current lastLibraryScanDate: \(settings.lastLibraryScanDate?.description ?? "nil")")
        let needsOneTimeOrphanRecovery = databaseManager.didFlagOrphanAlbumsForRecoveryThisLaunch
        let shouldAutoScan = needsOneTimeOrphanRecovery || shouldPerformAutoScan(
            lastScanDate: settings.lastLibraryScanDate,
            interval: settings.libraryScanInterval
        )

        if needsOneTimeOrphanRecovery {
            print("🩺 One-time orphan-album recovery triggered on this launch - running refresh scan")
        } else if shouldAutoScan {
            print("🔄 App launched after long time - starting automatic library scan")
        } else {
            print("⏭️ Recent app launch - skipping automatic scan (use manual sync button)")
        }

        switch status {
        case .available:
            isiCloudAvailable = true
            await forceiCloudFolderCreation()
            await syncFavorites()

            // Only auto-scan if it's been a while or never scanned
            if shouldAutoScan {
                await startLibraryIndexing()
            }
            print("App initialized with iCloud sync")

        case .notSignedIn:
            isiCloudAvailable = false
            initializationError = AppCoordinatorError.iCloudNotSignedIn
            // Still initialize in local mode for functionality
            if shouldAutoScan {
                await startOfflineLibraryIndexing()
            }
            print("App initialized in local mode - iCloud not signed in")

        case .containerUnavailable, .error(_):
            isiCloudAvailable = false
            initializationError = AppCoordinatorError.iCloudContainerInaccessible
            // Still initialize in local mode for functionality
            if shouldAutoScan {
                await startOfflineLibraryIndexing()
            }
            print("App initialized in local mode - iCloud container unavailable")

        case .authenticationRequired:
            isiCloudAvailable = false
            showSyncAlert = true
            if shouldAutoScan {
                await startOfflineLibraryIndexing()
            }
            print("App initialized in local mode - iCloud authentication required")

        case .offline:
            isiCloudAvailable = false
            // No error - this is true offline mode
            if shouldAutoScan {
                await startOfflineLibraryIndexing()
            }
            print("App initialized in offline mode")
        }

        // A restore that failed at the start (database still opening) gets
        // one more try now that startup work is done; one still in flight is
        // simply joined. Again not awaited - publishing initialization does
        // not depend on it, and the player's playback-intent generation keeps
        // an already-arrived Siri or CarPlay selection winning.
        Task { @MainActor [playerEngine] in
            await playerEngine.ensureSavedStateRestored()
        }

        // When launch skips auto-scanning (the default daily cooldown), the
        // database already holds the library, so playlist edits made during
        // this session should sync to local/iCloud backups and the widget
        // rather than being dropped behind `hasCompletedInitialIndexing`.
        if !shouldAutoScan {
            hasCompletedInitialIndexing = true

            // If startup relocated container UUIDs or canonicalized legacy
            // stable IDs, persist the updated playlist & favorite backups now
            // while `startupStableIdRemapping` is active.
            if !databaseManager.startupStableIdRemapping.isEmpty {
                syncLibraryMetadataAfterChange()
            }

            // Catch newly dropped files in local Documents / Share Extension
            // immediately even within the 24-hour full-scan cooldown.
            libraryIndexer.checkForNewLocalDocumentsFiles()
        }

        // Notices songs deleted from iCloud Drive / Documents without waiting
        // for the next scheduled scan (which may be a day or a week away).
        ICloudDeletionMonitor.shared.activate()

        isInitialized = true
    }

    private func shouldPerformAutoScan(lastScanDate: Date?, interval: LibraryScanInterval) -> Bool {
        // A library that has never been scanned has to be indexed once, even
        // under "manual only" - otherwise a fresh install shows nothing and
        // there is no obvious way to find out why.
        guard let lastScanDate = lastScanDate else {
            print("🆕 Never scanned before - will perform scan")
            return true
        }

        guard let cooldownHours = interval.cooldownHours else {
            print("⏭️ Automatic scanning is off - use the sync button")
            return false
        }

        // iOS kills backgrounded apps freely, so most "launches" are cold
        // starts. Without this window a large library was fully rescanned
        // nearly every time the app was opened.
        let hoursSinceLastScan = Date().timeIntervalSince(lastScanDate) / 3600
        let shouldScan = hoursSinceLastScan >= cooldownHours

        if shouldScan {
            print("⏰ Last scan was \(String(format: "%.1f", hoursSinceLastScan))h ago (limit \(cooldownHours)h) - will scan")
        } else {
            print("⏰ Last scan was \(String(format: "%.1f", hoursSinceLastScan))h ago (limit \(cooldownHours)h) - skipping")
        }

        return shouldScan
    }
    
    // url(forUbiquityContainerIdentifier:) blocks while iCloud sets the
    // container up - seconds on a first install - and Apple's documentation is
    // explicit that it must not be called on the main thread. This whole check
    // therefore runs off the main actor; only the resulting status is published.
    nonisolated private func checkiCloudStatus() async -> iCloudStatus {
        // Check if user is signed into iCloud
        guard FileManager.default.ubiquityIdentityToken != nil else {
            return .notSignedIn
        }
        
        // Resolve through StateManager so this successful availability check
        // populates the exact cache used by LibraryIndexer. A separate direct
        // lookup could report success while StateManager retained an earlier
        // nil result, leaving fallback scans local-only for the whole process.
        guard StateManager.shared.checkiCloudAvailability(),
              let containerURL = StateManager.shared.resolveiCloudContainerURL() else {
            return .containerUnavailable
        }
        
        // Check if we can actually access the container
        do {
            let resourceValues = try containerURL.resourceValues(forKeys: [.isUbiquitousItemKey])
            if resourceValues.isUbiquitousItem != true {
                return .containerUnavailable
            }
        } catch {
            return .error(error)
        }
        
        print("NSUbiquitousContainers:",
              Bundle.main.object(forInfoDictionaryKey: "NSUbiquitousContainers") ?? "nil")
        
        // Validate the iCloud Documents folder used for music storage (instead
        // of creating an unused sibling directory outside Documents/).
        do {
            let musicFolderURL = containerURL.appendingPathComponent("Documents", isDirectory: true)
            if !FileManager.default.fileExists(atPath: musicFolderURL.path) {
                try FileManager.default.createDirectory(
                    at: musicFolderURL,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
            }
            print("iCloud container set up at: \(musicFolderURL)")
            return .available
        } catch {
            return .error(error)
        }
    }

    /// Re-evaluates iCloud availability when returning to the foreground, on
    /// `.NSUbiquityIdentityDidChange`, or before a manual sync, so a transient
    /// launch error or auth interruption recovers without restarting the app
    /// (issue #145).
    func refreshiCloudStatusIfNeeded(force: Bool = false) async {
        guard force || iCloudStatus != .available || !isiCloudAvailable else { return }
        await Task.detached(priority: .utility) {
            StateManager.shared.prewarmiCloudContainer()
        }.value
        let status = await checkiCloudStatus()
        let wasAvailable = isiCloudAvailable
        iCloudStatus = status
        isiCloudAvailable = (status == .available)
        if isiCloudAvailable {
            showSyncAlert = false
            initializationError = nil
            cloudDownloadManager.attemptRecovery()
            await forceiCloudFolderCreation()
        }
        if wasAvailable != isiCloudAvailable || force {
            NotificationCenter.default.post(name: NSNotification.Name("iCloudAuthStatusChanged"), object: nil)
        }
        if isiCloudAvailable && !wasAvailable {
            ICloudDeletionMonitor.shared.activate()
        }
    }
    
    // nonisolated so the blocking work inside - a coordinated iCloud read and
    // the database writes - runs off the main actor. It used to run inline on
    // the main thread during launch, which is a large part of why a first
    // install appeared frozen.
    nonisolated private func syncFavorites() async {
        print("🔄 Starting favorites sync...")
        do {
            print("📂 Loading saved favorites from storage...")
            let rawSavedFavorites = try stateManager.loadFavorites()
            let remapping = databaseManager.startupStableIdRemapping
            var seenSaved = Set<String>()
            let savedFavorites = rawSavedFavorites
                .map { remapping[$0] ?? $0 }
                .filter { seenSaved.insert($0).inserted }
            print("🗃️ Getting favorites from database...")
            let databaseFavorites = try databaseManager.getFavorites()

            print("📊 Favorites sync - Saved: \(savedFavorites.count), Database: \(databaseFavorites.count)")
            print("📊 Saved favorites: \(savedFavorites)")
            print("📊 Database favorites: \(databaseFavorites)")

            // Only sync if we actually have saved favorites to restore
            if !savedFavorites.isEmpty {
                print("🔄 Restoring saved favorites to database...")
                // One transaction for the whole restore rather than one per track.
                let existing = Set(databaseFavorites)
                let missing = savedFavorites.filter { !existing.contains($0) }
                try databaseManager.addToFavorites(trackStableIds: missing)
                
                // Get final state after restoration
                print("🔍 Getting final state after restoration...")
                let finalFavorites = try databaseManager.getFavorites()
                print("📊 Final favorites count: \(finalFavorites.count)")
                print("📊 Final favorites list: \(finalFavorites)")
                
                // Only save if there were actual changes (including remapped IDs)
                if finalFavorites != rawSavedFavorites {
                    print("💾 Saving updated favorites...")
                    try stateManager.saveFavorites(finalFavorites)
                    print("💾 Updated saved favorites")
                } else {
                    print("✅ Favorites already in sync")
                }
            } else if !databaseFavorites.isEmpty {
                // If no saved favorites but database has some, save them
                print("💾 No saved favorites, saving database favorites to storage...")
                try stateManager.saveFavorites(databaseFavorites)
                print("💾 Saved database favorites to storage")
            } else {
                print("📭 No favorites to sync")
            }
            
        } catch {
            print("❌ Failed to sync favorites: \(error)")
        }
        
        // Mark initial sync as completed to allow future saves
        await MainActor.run { self.isInitialSyncCompleted = true }
        print("✅ Initial favorites sync completed")
    }
    
    private func startLibraryIndexing(isManualSync: Bool = false) async {
        libraryIndexer.start(isManualSync: isManualSync)
    }
    
    private func startOfflineLibraryIndexing(isManualSync: Bool = false) async {
        // In offline mode, we don't use NSMetadataQuery (iCloud specific)
        // Instead, we scan the app's Documents directory for music files
        libraryIndexer.startOfflineMode(isManualSync: isManualSync)
    }
    
    private func setupBindings() {
        // Recover iCloud status automatically when identity changes or app foregrounds.
        NotificationCenter.default.publisher(for: .NSUbiquityIdentityDidChange)
            .sink { [weak self] _ in
                Task { @MainActor in
                    await self?.refreshiCloudStatusIfNeeded(force: true)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isInitialized else { return }
                    await self.refreshiCloudStatusIfNeeded()
                    self.libraryIndexer.checkForNewLocalDocumentsFiles()
                }
            }
            .store(in: &cancellables)
        libraryIndexer.$completedScanGeneration
            .compactMap { $0 }
            .sink { [weak self] generation in
                Task { @MainActor in
                    guard let self,
                          self.libraryIndexer.completedScanGeneration == generation else {
                        return
                    }
                    await self.onIndexingCompleted(
                        generation: generation,
                        allowDestructiveMaintenance: self.libraryIndexer.lastCompletedScanWasAuthoritative
                    )
                }
            }
            .store(in: &cancellables)

        // Listen for background color changes to update widget theme
        NotificationCenter.default.publisher(for: NSNotification.Name("BackgroundColorChanged"))
            .sink { [weak self] _ in
                Task { @MainActor in
                    print("🎨 Background color changed - updating widget theme")
                    // Update playlist widget colors without rewriting iCloud JSONs
                    self?.refreshWidgetPlaylists()
                    // Update now playing widget color
                    self?.playerEngine.updateWidgetData()
                }
            }
            .store(in: &cancellables)
    }
    
    func handleiCloudAuthenticationError() {
        guard iCloudStatus != .authenticationRequired else { return }
        
        iCloudStatus = .authenticationRequired
        isiCloudAvailable = false
        showSyncAlert = true
        
        // Stop any ongoing iCloud operations
        libraryIndexer.switchToOfflineMode()
        
        // Notify CloudDownloadManager about status change
        NotificationCenter.default.post(name: NSNotification.Name("iCloudAuthStatusChanged"), object: nil)
        
        
        print("🔐 iCloud authentication error detected - switched to offline mode")
    }
    
    private func onIndexingCompleted(
        generation: Int,
        allowDestructiveMaintenance: Bool
    ) async {
        guard libraryIndexer.completedScanGeneration == generation else { return }

        // Cancel an older delayed cleanup immediately, even if restoration
        // below later fails before a replacement can be scheduled.
        postIndexMaintenanceTask?.cancel()
        postIndexMaintenanceTask = nil

        do {
            // Merge iCloud favorites before writing back so external edits
            // (e.g. from a Mac) are never overwritten after a scan (issue #121).
            if isiCloudAvailable && iCloudStatus == .available {
                await syncFavorites()
            } else {
                let favorites = try databaseManager.getFavorites()
                if !favorites.isEmpty && isInitialSyncCompleted {
                    try stateManager.saveFavorites(favorites)
                    print("Saved \(favorites.count) favorites locally")
                }
            }

            // Restore playlists from iCloud after indexing is complete
            await restorePlaylistsFromiCloud()

            // Retry once after the first restoration pass
            await retryPlaylistRestoration()

            // Deduplicate playlist items (fixes folder-synced playlists with duplicate entries)
            do {
                try databaseManager.deduplicatePlaylistItems()
            } catch {
                print("⚠️ Failed to deduplicate playlist items: \(error)")
            }

            let hasPendingDownloads = libraryIndexer.lastCompletedScanHadPendingDownloads

            // Clean up orphaned playlist items only when the scan completed
            // cleanly with no pending iCloud downloads; otherwise tracks still
            // downloading (not yet in the track table) would be stripped from
            // playlists.
            if allowDestructiveMaintenance && !hasPendingDownloads {
                do {
                    try databaseManager.cleanupOrphanedPlaylistItems()
                } catch {
                    print("⚠️ Failed to cleanup orphaned playlist items: \(error)")
                }
            } else {
                print("🛡️ Skipping orphaned playlist item cleanup - scan incomplete or downloads still pending")
            }

            // Mark initial indexing as complete
            hasCompletedInitialIndexing = true
            print("✅ Initial indexing completed - playlist sync enabled")

            // Update iCloud/local playlist backups only when the library scan
            // was complete; on partial/pending scans, refresh the widget only
            // so cloud playlist backups are not overwritten with missing tracks.
            if allowDestructiveMaintenance && !hasPendingDownloads {
                syncPlaylistsToCloud()
            } else {
                let playlists = (try? databaseManager.getAllPlaylists()) ?? []
                await updateWidgetPlaylists(playlists: playlists)
            }

            // Run heavier, potentially destructive maintenance only after a
            // clean scan. A failed or partial generation still restores cloud
            // state above, but cannot prove that an absent file was deleted.
            guard libraryIndexer.completedScanGeneration == generation else { return }
            scheduleDeferredPostIndexMaintenance(
                generation: generation,
                isAuthoritative: allowDestructiveMaintenance
            )
        } catch {
            print("Failed to save favorites after indexing: \(error)")
        }
    }

    private func scheduleDeferredPostIndexMaintenance(
        generation: Int,
        isAuthoritative: Bool
    ) {
        // A newer completion, including a failure, invalidates maintenance
        // queued by an older generation.
        postIndexMaintenanceTask?.cancel()
        postIndexMaintenanceTask = nil

        guard isAuthoritative else {
            print("🛡️ Skipping destructive maintenance after a failed or partial scan")
            return
        }

        postIndexMaintenanceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 15_000_000_000)
            } catch {
                return
            }

            guard let self,
                  !self.libraryIndexer.isIndexing,
                  self.libraryIndexer.completedScanGeneration == generation,
                  self.libraryIndexer.lastCompletedScanWasAuthoritative else {
                return
            }
            await self.runPostIndexMaintenance()
            if self.libraryIndexer.completedScanGeneration == generation {
                self.postIndexMaintenanceTask = nil
            }
        }
    }

    private func runPostIndexMaintenance() async {
        print("🔄 AppCoordinator: Starting deferred post-index maintenance...")
        await verifyDatabaseRelationships()
        await fileCleanupManager.checkForOrphanedFiles(
            skippingIncompleteRoots: libraryIndexer.lastCompletedScanIncompleteRoots
        )
        await pruneCachesForDeletedContent()
        print("✅ AppCoordinator: Deferred post-index maintenance completed")
    }

    /// Drops cached data belonging to content that no longer exists. Deleting a
    /// track removes its database rows, but the artwork it pulled in and the
    /// artist metadata fetched for it used to live on disk forever.
    private func pruneCachesForDeletedContent() async {
        do {
            // Fetching every track is a full table read; keep it off the main
            // actor so maintenance never stutters the UI on a large library.
            let validStableIds = try await Task.detached(priority: .utility) {
                Set(try DatabaseManager.shared.getAllTracks().map(\.stableId))
            }.value

            // An empty library here almost always means the scan failed or the
            // database is unreadable, not that the user deleted everything.
            // Passing an empty set through would erase the entire artwork
            // cache, so treat it the same way the playlist cleanup does.
            guard !validStableIds.isEmpty else {
                print("⚠️ SAFETY: Skipping cache pruning - no tracks in database")
                return
            }

            await ArtworkManager.shared.cleanupOrphanedArtwork(validStableIds: validStableIds)
        } catch {
            print("⚠️ Failed to prune artwork cache: \(error)")
        }

        // Artist metadata is keyed by artist name rather than track id, so it
        // is pruned by age rather than by liveness.
        await DiscogsAPIService.shared.purgeExpiredDiskCache()
        await HybridMusicAPIService.shared.purgeExpiredDiskCache()
        await SpotifyAPIService.shared.purgeExpiredDiskCache()
    }
    
    // Creating the container folder and writing the placeholder files are
    // synchronous iCloud file operations; keep them off the main actor.
    nonisolated private func forceiCloudFolderCreation() async {
        do {
            try stateManager.createAppFolderIfNeeded()
            if let folderURL = stateManager.getMusicFolderURL() {
                print("🏗️ iCloud folder created/verified at: \(folderURL)")
                
                // Create test files to trigger iCloud Drive visibility (as per research)
                let tempFile = folderURL.appendingPathComponent(".cosmos-placeholder")
                let testFile = folderURL.appendingPathComponent("Welcome.txt")
                
                let tempContent = "Cosmos Music Player folder - you can delete this file"
                let welcomeContent = "Welcome to Cosmos Music Player!\n\nYou can add your FLAC music files directly to this folder in the Files app.\n\nThe app will automatically detect and index any music files you add here.\n\nEnjoy your music!"
                
                try tempContent.write(to: tempFile, atomically: true, encoding: .utf8)
                try welcomeContent.write(to: testFile, atomically: true, encoding: .utf8)
                print("📄 Created placeholder and welcome files to ensure folder visibility")
            }
        } catch {
            print("⚠️ Failed to create iCloud folder: \(error)")
        }
    }
    
    /// Persists updated local/iCloud favorites and playlist backups after
    /// startup stable-ID migrations or user-initiated track deletions.
    func syncLibraryMetadataAfterChange() {
        Task.detached(priority: .utility) { [databaseManager, stateManager] in
            if let favorites = try? databaseManager.getFavorites() {
                try? stateManager.saveFavorites(favorites)
            }
        }
        if hasCompletedInitialIndexing {
            syncPlaylistsToCloud()
        }
    }

    // Reads every playlist file out of the iCloud container and writes the
    // results to the database - all blocking work, so it runs off the main actor.
    nonisolated private func restorePlaylistsFromiCloud() async {
        // Skip if iCloud is not available or authentication required
        guard await isiCloudAvailable, await iCloudStatus == .available else {
            print("⚠️ Skipping playlist restoration - iCloud not available or authentication required")
            return
        }
        
        do {
            print("🔄 Starting playlist restoration from iCloud...")
            let playlistStates = try stateManager.getAllPlaylists()
            print("📂 Found \(playlistStates.count) playlists in iCloud storage")
            let existingPlaylists = try databaseManager.getAllPlaylists()
            var existingBySlug = Dictionary(uniqueKeysWithValues: existingPlaylists.map { ($0.slug, $0) })

            for playlistState in playlistStates {
                if let existingPlaylist = existingBySlug[playlistState.slug] {
                    // Playlist exists - sync tracks from cloud to database
                    print("🔄 Syncing existing playlist from cloud: \(playlistState.title)")

                    guard let playlistId = existingPlaylist.id else { continue }

                    // Skip folder-synced playlists - they manage their own content
                    if existingPlaylist.isFolderSynced {
                        print("📁 Skipping folder-synced playlist: \(playlistState.title)")
                        continue
                    }

                    let remapping = databaseManager.startupStableIdRemapping
                    var seenCloudIds = Set<String>()
                    let orderedCloudTrackIds = playlistState.items
                        .map { remapping[$0.trackId] ?? $0.trackId }
                        .filter { seenCloudIds.insert($0).inserted }
                    let existingTrackIds = Set(try databaseManager
                        .getTracksByStableIds(orderedCloudTrackIds)
                        .map { $0.stableId })
                    let validCloudTrackIds = orderedCloudTrackIds.filter { existingTrackIds.contains($0) }

                    // If the cloud file is strictly newer than the local DB row
                    // (e.g. edited from a Mac), adopt its exact order, removals,
                    // and title so external edits aren't overwritten (issue #121).
                    let cloudUpdatedAt = Int64(playlistState.updatedAt.timeIntervalSince1970)
                    let cloudIsNewer = cloudUpdatedAt > existingPlaylist.updatedAt
                    let canReplaceSafely = playlistState.items.isEmpty || !validCloudTrackIds.isEmpty

                    if cloudIsNewer && canReplaceSafely {
                        try databaseManager.replacePlaylistFromCloud(
                            playlistId: playlistId,
                            title: playlistState.title,
                            updatedAt: cloudUpdatedAt,
                            trackStableIds: validCloudTrackIds
                        )
                        print("☁️ Applied newer cloud playlist '\(playlistState.title)' (\(validCloudTrackIds.count) tracks)")
                    } else {
                        // Local DB is same age or newer - append missing cloud tracks in order
                        let currentItems = try databaseManager.getPlaylistItems(playlistId: playlistId)
                        let currentTrackIds = Set(currentItems.map { $0.trackStableId })
                        let tracksToAdd = validCloudTrackIds.filter { !currentTrackIds.contains($0) }

                        if !tracksToAdd.isEmpty {
                            print("➕ Adding \(tracksToAdd.count) missing tracks from cloud to '\(playlistState.title)'")
                            for trackId in tracksToAdd {
                                try databaseManager.addToPlaylist(playlistId: playlistId, trackStableId: trackId)
                            }
                        } else {
                            print("✅ Playlist '\(playlistState.title)' is already in sync")
                        }
                    }
                } else {
                    let remapping = databaseManager.startupStableIdRemapping
                    var seenCloudIds = Set<String>()
                    let orderedCloudTrackIds = playlistState.items
                        .map { remapping[$0.trackId] ?? $0.trackId }
                        .filter { seenCloudIds.insert($0).inserted }
                    let existingTrackIds = Set(try databaseManager
                        .getTracksByStableIds(orderedCloudTrackIds)
                        .map { $0.stableId })
                    let validCloudTrackIds = orderedCloudTrackIds.filter { existingTrackIds.contains($0) }

                    // Avoid creating an empty zombie playlist when none of the
                    // cloud file's tracks exist in the local library yet (issue #130).
                    if !orderedCloudTrackIds.isEmpty && validCloudTrackIds.isEmpty {
                        print("⏭️ Deferring restore of '\(playlistState.title)' - none of its \(orderedCloudTrackIds.count) tracks are in the library yet")
                        continue
                    }

                    print("➕ Restoring new playlist: \(playlistState.title)")
                    let playlist = try databaseManager.createPlaylist(title: playlistState.title)
                    existingBySlug[playlist.slug] = playlist

                    guard let playlistId = playlist.id else { continue }
                    let cloudUpdatedAt = Int64(playlistState.updatedAt.timeIntervalSince1970)
                    try databaseManager.replacePlaylistFromCloud(
                        playlistId: playlistId,
                        title: playlistState.title,
                        updatedAt: cloudUpdatedAt,
                        trackStableIds: validCloudTrackIds
                    )
                    print("✅ Restored playlist '\(playlistState.title)' with \(validCloudTrackIds.count) tracks")
                }
            }
            print("✅ Playlist restoration completed")
        } catch {
            print("❌ Failed to restore playlists from iCloud: \(error)")
            
            // Check if this is an authentication error
            if let stateError = error as? StateManagerError, stateError == .iCloudNotAvailable {
                print("🔐 StateManager authentication error - switching to offline mode")
                await handleiCloudAuthenticationError()
            }
        }
    }
    
    private func verifyDatabaseRelationships() async {
        do {
            print("🔍 Verifying database relationships...")
            let tracks = try databaseManager.getAllTracks()
            let albums = try databaseManager.getAllAlbums()
            let artists = try databaseManager.getAllArtists()
            
            print("📊 Database stats - Tracks: \(tracks.count), Albums: \(albums.count), Artists: \(artists.count)")
            
            let validArtistIds = Set(artists.compactMap(\.id))
            let validAlbumIds = Set(albums.compactMap(\.id))

            var tracksWithoutArtist = 0
            var tracksWithoutAlbum = 0
            var invalidArtistRefs = 0
            var invalidAlbumRefs = 0
            
            for track in tracks {
                // Check artist relationship
                if let artistId = track.artistId {
                    if !validArtistIds.contains(artistId) {
                        invalidArtistRefs += 1
                    }
                } else {
                    tracksWithoutArtist += 1
                }
                
                // Check album relationship  
                if let albumId = track.albumId {
                    if !validAlbumIds.contains(albumId) {
                        invalidAlbumRefs += 1
                    }
                } else {
                    tracksWithoutAlbum += 1
                }
            }
            
            print("🔍 Verification complete:")
            print("   - Tracks without artist: \(tracksWithoutArtist)")
            print("   - Tracks without album: \(tracksWithoutAlbum)")
            print("   - Invalid artist refs: \(invalidArtistRefs)")
            print("   - Invalid album refs: \(invalidAlbumRefs)")
            
        } catch {
            print("❌ Failed to verify database relationships: \(error)")
        }
    }
    
    // Same as restorePlaylistsFromiCloud: iCloud reads plus per-track database
    // writes, so it must not hold the main actor.
    nonisolated private func retryPlaylistRestoration() async {
        // Skip if iCloud is not available or authentication required
        guard await isiCloudAvailable, await iCloudStatus == .available else {
            print("⚠️ Skipping retry playlist restoration - iCloud not available or authentication required")
            return
        }
        
        do {
            print("🔄 Retrying playlist restoration after database fixes...")
            let playlistStates = try stateManager.getAllPlaylists()
            let existingPlaylists = try databaseManager.getAllPlaylists()
            
            for playlistState in playlistStates {
                if let existingPlaylist = existingPlaylists.first(where: { $0.slug == playlistState.slug }),
                   let playlistId = existingPlaylist.id {
                    
                    // Check if playlist is empty and try to restore tracks
                    let currentItems = try databaseManager.getPlaylistItems(playlistId: playlistId)
                    if currentItems.isEmpty {
                        print("🔄 Playlist '\(playlistState.title)' is empty, attempting to restore tracks...")

                        let remapping = databaseManager.startupStableIdRemapping
                        var seenIds = Set<String>()
                        let cloudTrackIds = playlistState.items
                            .map { remapping[$0.trackId] ?? $0.trackId }
                            .filter { seenIds.insert($0).inserted }
                        let existingTrackIds = Set(try databaseManager
                            .getTracksByStableIds(cloudTrackIds)
                            .map { $0.stableId })

                        for trackId in cloudTrackIds where existingTrackIds.contains(trackId) {
                            try databaseManager.addToPlaylist(playlistId: playlistId, trackStableId: trackId)
                            print("✅ Added track to playlist after fix: \(trackId)")
                        }
                    } else {
                        print("⚡ Playlist '\(playlistState.title)' already has \(currentItems.count) items")
                    }
                }
            }
            print("✅ Playlist restoration retry completed")
        } catch {
            print("❌ Failed to retry playlist restoration: \(error)")
            
            // Check if this is an authentication error
            if let stateError = error as? StateManagerError, stateError == .iCloudNotAvailable {
                print("🔐 StateManager authentication error in retry - switching to offline mode")
                await handleiCloudAuthenticationError()
            }
        }
    }
    
    
    // MARK: - Public API
    
    func getAllTracks() throws -> [Track] {
        return try databaseManager.getAllTracks()
    }
    
    func manualSync() async {
        print("🔄 Manual sync triggered - attempting library indexing")

        // Check if we're already indexing
        if libraryIndexer.isIndexing {
            print("⚠️ Library indexing already in progress - skipping manual sync")
            return
        }

        // Re-check iCloud status before scanning so a transient failure at
        // launch or earlier auth error recovers cleanly (#145).
        await refreshiCloudStatusIfNeeded()

        // For manual sync, always attempt to re-index to catch new files and
        // immediately reconcile deleted files / orphaned albums (#144).
        print("📋 Performing manual sync - user requested fresh library scan")
        if isiCloudAvailable {
            await startLibraryIndexing(isManualSync: true)
        } else {
            await startOfflineLibraryIndexing(isManualSync: true)
        }
    }
    
    func getAllAlbums() throws -> [Album] {
        return try databaseManager.getAllAlbums()
    }
    
    func toggleFavorite(trackStableId: String) throws {
        print("🔄 Toggle favorite for track: \(trackStableId)")
        
        let wasLiked = try databaseManager.isFavorite(trackStableId: trackStableId)
        print("📊 Track was liked before toggle: \(wasLiked)")
        
        if wasLiked {
            try databaseManager.removeFromFavorites(trackStableId: trackStableId)
            print("❌ Removed from favorites: \(trackStableId)")
        } else {
            try databaseManager.addToFavorites(trackStableId: trackStableId)
            print("❤️ Added to favorites: \(trackStableId)")
        }

        // Notify observers that favorites changed
        NotificationCenter.default.post(name: NSNotification.Name("FavoritesChanged"), object: nil)

        // Verify the database operation worked
        let isNowLiked = try databaseManager.isFavorite(trackStableId: trackStableId)
        print("📊 Track is now liked after toggle: \(isNowLiked)")
        
        // Get current favorites count from database
        let currentFavorites = try databaseManager.getFavorites()
        print("📊 Total favorites in database after toggle: \(currentFavorites.count)")
        
        // Always save favorites (both locally and to iCloud if available)
        Task {
            do {
                let favorites = try databaseManager.getFavorites()
                print("📊 Favorites to save: \(favorites.count) - \(favorites)")
                try stateManager.saveFavorites(favorites)
                print("💾 Favorites saved: \(favorites.count) total")
                
                // Verify save worked by loading back
                let loadedFavorites = try stateManager.loadFavorites()
                print("📊 Loaded favorites after save: \(loadedFavorites.count) - \(loadedFavorites)")
            } catch {
                print("❌ Failed to save favorites: \(error)")
            }
        }
    }
    
    func isFavorite(trackStableId: String) throws -> Bool {
        return try databaseManager.isFavorite(trackStableId: trackStableId)
    }
    
    func getFavorites() throws -> [String] {
        return try databaseManager.getFavorites()
    }
    
    // MARK: - Playlist operations
    
    func addToPlaylist(playlistId: Int64, trackStableId: String) throws {
        try databaseManager.addToPlaylist(playlistId: playlistId, trackStableId: trackStableId)
        syncPlaylistsToCloud()
    }
    
    func removeFromPlaylist(playlistId: Int64, trackStableId: String) throws {
        try databaseManager.removeFromPlaylist(playlistId: playlistId, trackStableId: trackStableId)
        syncPlaylistsToCloud()
    }

    func reorderPlaylistItems(playlistId: Int64, from sourceIndex: Int, to destinationIndex: Int) throws {
        try databaseManager.reorderPlaylistItems(playlistId: playlistId, from: sourceIndex, to: destinationIndex)
        syncPlaylistsToCloud()
    }

    func createPlaylist(title: String) throws -> Playlist {
        let playlist = try databaseManager.createPlaylist(title: title)
        syncPlaylistsToCloud()
        return playlist
    }

    func createFolderPlaylist(title: String, folderPath: String) throws -> Playlist {
        let playlist = try databaseManager.createFolderPlaylist(title: title, folderPath: folderPath)
        syncPlaylistsToCloud()
        return playlist
    }

    func syncPlaylistWithFolder(playlistId: Int64, trackStableIds: [String]) throws {
        try databaseManager.syncPlaylistWithFolder(playlistId: playlistId, trackStableIds: trackStableIds)
        syncPlaylistsToCloud()
    }

    func getFolderSyncedPlaylists() throws -> [Playlist] {
        return try databaseManager.getFolderSyncedPlaylists()
    }

    func isTrackInPlaylist(playlistId: Int64, trackStableId: String) throws -> Bool {
        return try databaseManager.isTrackInPlaylist(playlistId: playlistId, trackStableId: trackStableId)
    }
    
    func deletePlaylist(playlistId: Int64) throws {
        // Get playlist info before deleting from database
        let playlists = try databaseManager.getAllPlaylists()
        guard let playlist = playlists.first(where: { $0.id == playlistId }) else {
            throw AppCoordinatorError.playlistNotFound
        }
        
        let playlistSlug = playlist.slug
        
        // Delete from database
        try databaseManager.deletePlaylist(playlistId: playlistId)
        
        // Delete from iCloud and local storage
        try stateManager.deletePlaylist(slug: playlistSlug)

        // Remove any custom cover stored in the shared app-group container
        if let customPath = playlist.customCoverImagePath,
           !customPath.isEmpty,
           let containerURL = FileManager.default.containerURL(
               forSecurityApplicationGroupIdentifier: "group.dev.clq.Cosmos-Music-Player"
           ) {
            try? FileManager.default.removeItem(at: containerURL.appendingPathComponent(customPath))
        }

        // Refresh widgets and notify all screens (Home, Library, Playlists)
        syncPlaylistsToCloud()
        NotificationCenter.default.post(name: NSNotification.Name("LibraryNeedsRefresh"), object: nil)
        
        print("✅ Playlist '\(playlist.title)' deleted from database and cloud storage")
    }

    func renamePlaylist(playlistId: Int64, newTitle: String) throws {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try databaseManager.renamePlaylist(playlistId: playlistId, newTitle: trimmed)
        syncPlaylistsToCloud()
        NotificationCenter.default.post(name: NSNotification.Name("LibraryNeedsRefresh"), object: nil)
        print("✅ Playlist renamed to '\(trimmed)'")
    }

    func updatePlaylistAccessed(playlistId: Int64) throws {
        try databaseManager.updatePlaylistAccessed(playlistId: playlistId)
    }
    
    func updatePlaylistLastPlayed(playlistId: Int64) throws {
        try databaseManager.updatePlaylistLastPlayed(playlistId: playlistId)
        // Refresh widget ordering without rewriting iCloud playlist JSON files
        refreshWidgetPlaylists()
    }

    private func refreshWidgetPlaylists() {
        Task { @MainActor in
            let playlists = (try? databaseManager.getAllPlaylists()) ?? []
            await updateWidgetPlaylists(playlists: playlists)
        }
    }
    
    private var isSyncingPlaylists = false
    private var needsPlaylistResync = false
    private var hasCompletedInitialIndexing = false

    private func syncPlaylistsToCloud() {
        Task { @MainActor in
            // Safety: Don't sync until initial indexing is complete (or skipped
            // on a cooldown launch where the library is already indexed).
            guard hasCompletedInitialIndexing else {
                print("⏳ Skipping playlist sync - waiting for initial indexing to complete")
                return
            }

            // Coalesce concurrent sync requests (e.g. bulk playlist adds)
            // instead of dropping later edits while a sync is in flight.
            guard !isSyncingPlaylists else {
                needsPlaylistResync = true
                print("⏭️ Coalescing playlist sync - will re-run after current pass")
                return
            }

            isSyncingPlaylists = true
            defer {
                isSyncingPlaylists = false
                if needsPlaylistResync {
                    needsPlaylistResync = false
                    syncPlaylistsToCloud()
                }
            }

            do {
                let playlists = try databaseManager.getAllPlaylists()

                // A library with no tracks at all is the signature of a failed
                // scan or an unreadable database - never of the user having
                // curated their way down to zero. Only in that state do we
                // refuse to overwrite the cloud copies. Computed once here
                // rather than per playlist.
                let libraryLooksUnreadable = ((try? databaseManager.getTrackCount()) ?? 0) == 0
                let preserveUnindexedItems = libraryIndexer.lastCompletedScanHadPendingDownloads

                struct PlaylistSyncSnapshot: Sendable {
                    let slug: String
                    let title: String
                    let createdAt: Date
                    let isFolderSynced: Bool
                    let validTrackIds: [String]
                }

                var snapshots: [PlaylistSyncSnapshot] = []
                for playlist in playlists {
                    guard let playlistId = playlist.id else { continue }
                    let dbPlaylistItems = try databaseManager.getPlaylistItems(playlistId: playlistId)
                    var seenOrdered = Set<String>()
                    let orderedTrackIds = dbPlaylistItems
                        .map { $0.trackStableId }
                        .filter { seenOrdered.insert($0).inserted }
                    let validTrackIds: [String]
                    if preserveUnindexedItems {
                        validTrackIds = orderedTrackIds
                    } else {
                        let existingTrackIds = Set((try? databaseManager.getTracksByStableIds(orderedTrackIds).map { $0.stableId }) ?? [])
                        validTrackIds = orderedTrackIds.filter { existingTrackIds.contains($0) }
                    }
                    snapshots.append(PlaylistSyncSnapshot(
                        slug: playlist.slug,
                        title: playlist.title,
                        createdAt: Date(timeIntervalSince1970: TimeInterval(playlist.createdAt)),
                        isFolderSynced: playlist.isFolderSynced,
                        validTrackIds: validTrackIds
                    ))
                }

                // Perform coordinated iCloud reads/writes off the main actor.
                let stateManager = self.stateManager
                let writtenCount = try await Task.detached(priority: .utility) { () throws -> Int in
                    var written = 0
                    for snapshot in snapshots {
                        var existingCloud: PlaylistState?
                        do {
                            existingCloud = try stateManager.loadPlaylist(slug: snapshot.slug)
                        } catch StateManagerError.staleCloudCopy {
                            print("🛡️ Skipping overwrite for '\(snapshot.title)' - newer iCloud copy has not finished downloading")
                            continue
                        } catch {
                            existingCloud = nil
                        }

                        // SAFETY CHECK: don't overwrite cloud data when the library
                        // itself looks unreadable.
                        if !snapshot.isFolderSynced && snapshot.validTrackIds.isEmpty && libraryLooksUnreadable {
                            if let existingCloud, !existingCloud.items.isEmpty {
                                print("⚠️ Skipping sync for '\(snapshot.title)' - library is empty but cloud has \(existingCloud.items.count) tracks")
                                continue
                            }
                        }

                        // Skip rewriting unchanged cloud files so `addedAt` and
                        // `updatedAt` timestamps stay intact and unnecessary
                        // iCloud writes are avoided (issue #121).
                        if let existingCloud,
                           existingCloud.title == snapshot.title,
                           existingCloud.items.map(\.trackId) == snapshot.validTrackIds {
                            continue
                        }

                        // Preserve original addedAt dates for existing tracks.
                        let existingAddedAt: [String: Date] = Dictionary(
                            (existingCloud?.items ?? []).map { ($0.trackId, $0.addedAt) },
                            uniquingKeysWith: { first, _ in first }
                        )
                        let now = Date()
                        let stateItems = snapshot.validTrackIds.map { ($0, existingAddedAt[$0] ?? now) }

                        let playlistState = PlaylistState(
                            slug: snapshot.slug,
                            title: snapshot.title,
                            createdAt: snapshot.createdAt,
                            items: stateItems
                        )
                        try stateManager.savePlaylist(playlistState)
                        written += 1
                    }
                    return written
                }.value
                print("✅ Playlists synced to iCloud (\(writtenCount)/\(playlists.count) updated)")

                // Update widget playlist data with artwork
                await updateWidgetPlaylists(playlists: playlists)

            } catch {
                print("❌ Failed to sync playlists to iCloud: \(error)")
            }
        }
    }

    private func updateWidgetPlaylists(playlists: [Playlist]) async {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.dev.clq.Cosmos-Music-Player"
        ) else {
            print("⚠️ Widget: Failed to get shared container URL")
            return
        }

        // Sort playlists by most recently played (lastPlayedAt descending)
        let sortedPlaylists = playlists.sorted { playlist1, playlist2 in
            return playlist1.lastPlayedAt > playlist2.lastPlayedAt
        }

        // Show only the top 3 most recently played playlists
        let playlistsToShow = Array(sortedPlaylists.prefix(3))
        print("📊 Widget: Showing top 3 most recently played playlists out of \(playlists.count) total")

        var widgetPlaylists: [WidgetPlaylistData] = []

        for playlist in playlistsToShow {
            guard let playlistId = playlist.id else { continue }

            do {
                // Get playlist items IN ORDER (same as app displays)
                let playlistItems = try databaseManager.getPlaylistItems(playlistId: playlistId)

                let orderedTrackIds = playlistItems.map { $0.trackStableId }
                let orderedTracks = try databaseManager.getTracksByStableIdsPreservingOrder(orderedTrackIds)

                // Get first 4 tracks for artwork mashup (in correct playlist order)
                let artworkTracks = Array(orderedTracks.prefix(4))
                var artworkPaths: [String] = []

                // Save artwork for each track
                for (index, track) in artworkTracks.enumerated() {
                    if let artwork = await ArtworkManager.shared.getArtwork(for: track),
                       let artworkData = artwork.jpegData(compressionQuality: 0.8) {
                        let filename = "playlist_\(playlistId)_\(index).jpg"
                        let fileURL = containerURL.appendingPathComponent(filename)

                        try? artworkData.write(to: fileURL, options: .atomic)
                        artworkPaths.append(filename)
                        print("✅ Widget: Saved artwork '\(track.title)' for playlist '\(playlist.title)' tile \(index)")
                    }
                }

                // Get theme color from settings
                let settings = DeleteSettings.load()
                let colorHex = settings.backgroundColorChoice.rawValue

                let widgetPlaylist = WidgetPlaylistData(
                    id: String(playlistId),
                    name: playlist.title,
                    trackCount: orderedTracks.count,
                    colorHex: colorHex,
                    artworkPaths: artworkPaths,
                    customCoverImagePath: playlist.customCoverImagePath
                )
                widgetPlaylists.append(widgetPlaylist)

            } catch {
                print("❌ Failed to process playlist \(playlist.title): \(error)")
            }
        }

        PlaylistDataManager.shared.savePlaylists(widgetPlaylists)
        print("✅ Widget playlist data updated with \(widgetPlaylists.count) playlists")

        // Force widget to reload immediately
        WidgetCenter.shared.reloadAllTimelines()
        print("🔄 Widget timeline reload triggered")
    }
    
    func playTrack(_ track: Track, queue: [Track] = []) async {
        await playerEngine.playTrack(track, queue: queue)
    }

    // MARK: - Siri Intent Handling

    func handleSiriPlayIntent(userActivity: NSUserActivity) async {
        guard let rawUserInfo = userActivity.userInfo else { return }

        // Convert [AnyHashable: Any] to [String: Any]
        let userInfo = rawUserInfo.compactMapKeys { $0 as? String }

        if let mediaTypeRaw = userInfo["mediaType"] as? Int,
           let mediaType = INMediaItemType(rawValue: mediaTypeRaw) {

            switch mediaType {
            case .song:
                await handleSongPlayback(userInfo: userInfo)
            case .album, .artist:
                // Albums and artists are no longer supported - play all music instead
                await handleGeneralMusicPlayback(userInfo: userInfo)
            case .playlist:
                await handlePlaylistPlayback(userInfo: userInfo)
            case .music:
                await handleGeneralMusicPlayback(userInfo: userInfo)
            default:
                print("❌ Unsupported media type from Siri")
            }
        } else if let mediaIdentifiers = userInfo["mediaIdentifiers"] as? [String] {
            // Direct media identifiers provided
            await handleDirectPlayback(identifiers: mediaIdentifiers)
        }
    }

    private func handleSongPlayback(userInfo: [String: Any]) async {
        do {
            if let mediaName = userInfo["mediaName"] as? String {
                let tracks = try databaseManager.searchTracks(query: mediaName)
                if let firstTrack = tracks.first {
                    await playerEngine.playTrack(firstTrack, queue: tracks)
                }
            } else {
                // Play all songs or favorites
                let tracks = try databaseManager.getAllTracks()
                if let firstTrack = tracks.first {
                    await playerEngine.playTrack(firstTrack, queue: tracks)
                }
            }
        } catch {
            print("❌ Error playing song: \(error)")
        }
    }


    private func handlePlaylistPlayback(userInfo: [String: Any]) async {
        do {
            if let playlistName = userInfo["mediaName"] as? String {
                let playlists = try databaseManager.searchPlaylists(query: playlistName)
                if let firstPlaylist = playlists.first, let playlistId = firstPlaylist.id {
                    let playlistItems = try databaseManager.getPlaylistItems(playlistId: playlistId)
                    let trackStableIds = playlistItems.map { $0.trackStableId }
                    let tracks = try databaseManager.getTracksByStableIdsPreservingOrder(trackStableIds)
                    if let firstTrack = tracks.first {
                        await playerEngine.playTrack(firstTrack, queue: tracks)
                    }
                }
            }
        } catch {
            print("❌ Error playing playlist: \(error)")
        }
    }

    private func handleGeneralMusicPlayback(userInfo: [String: Any]) async {
        do {
            // Play all music - should always play all tracks, not favorites
            let tracks = try databaseManager.getAllTracks()
            print("🎵 Playing all music: \(tracks.count) tracks, starting with most recent")

            if let firstTrack = tracks.first {
                // Set up background session BEFORE starting playback for Siri
                await prepareSiriAudioSession()
                await playerEngine.playTrack(firstTrack, queue: tracks)
            }
        } catch {
            print("❌ Error playing general music: \(error)")
        }
    }


    func prepareSiriAudioSession() async {
        // Delegate to PlayerEngine to handle background session setup for Siri
        await MainActor.run {
            PlayerEngine.shared.setupBackgroundSessionForSiri()
        }
    }

    /// Playlist recency is bookkeeping, not a prerequisite for playback, so a
    /// database that is unavailable must never turn a Siri request that
    /// actually started playing into a failure.
    ///
    /// Deliberately no yield before the write. `DatabaseSuspensionCoordinator`
    /// resumes GRDB synchronously from `PlayerEngine`'s `isLoadingTrack` and
    /// `isPlaying` observers - by design, see the note on
    /// `setPlaybackActivityActive` - so by the time the awaited `playTrack`
    /// above returns, the resume has already happened twice. The `catch` is
    /// what makes this safe, not any ordering trick.
    private func recordSiriPlaylistPlaybackIfPossible(playlistId: Int64) async {
        do {
            try databaseManager.updatePlaylistLastPlayed(playlistId: playlistId)
        } catch {
            print("⚠️ Siri playback started, but playlist recency could not be updated: \(error)")
        }
    }

    private func handleDirectPlayback(identifiers: [String]) async {
        do {
            let tracks = try databaseManager.getTracksByStableIdsPreservingOrder(identifiers)
            if let firstTrack = tracks.first {
                // Set up background session BEFORE starting playback for Siri
                await prepareSiriAudioSession()
                await playerEngine.playTrack(firstTrack, queue: tracks)
            }
        } catch {
            print("❌ Error with direct playback: \(error)")
        }
    }

    func handleSiriPlaybackIntent(_ intent: INPlayMediaIntent, completion: @escaping (INIntentResponse) -> Void) async {
        // Extract media items from the intent
        guard let mediaItem = intent.mediaItems?.first, let identifier = mediaItem.identifier else {
            completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
            return
        }

        print("🎤 Handling Siri playback intent for: \(identifier)")
        SiriDiag.log("APP handleSiriPlaybackIntent identifier=\(identifier) title=\(mediaItem.title ?? "nil")")

        guard identifier != "cosmos_not_found" else {
            completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
            return
        }

        // Siri reaches a backgrounded app whose database may be suspended;
        // keep it awake for this request (SiriPlayRouter owns the newer
        // identifiers: liked songs, mixes, radios, albums, queue options).
        DatabaseSuspensionCoordinator.shared.beginHold()
        defer { DatabaseSuspensionCoordinator.shared.endHold() }
        let completion = SiriPlayRouter.applyingPlaybackOptions(of: intent, to: completion)
        if await SiriPlayRouter.handle(intent, identifier: identifier, completion: completion) {
            return
        }

        do {
            if identifier.hasPrefix("search_song_") {
                let songName = String(identifier.dropFirst(12)) // Remove "search_song_" prefix
                print("🎤 Searching for song: '\(songName)'")
                let tracks = try databaseManager.searchTracks(query: songName)
                if let firstTrack = tracks.first {
                    // Set up background session BEFORE starting playback for Siri
                    await prepareSiriAudioSession()
                    await playerEngine.playTrack(firstTrack, queue: tracks)
                    completion(INPlayMediaIntentResponse(code: .success, userActivity: nil))
                } else {
                    completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
                }
            } else if identifier.hasPrefix("search_playlist_") {
                let playlistName = String(identifier.dropFirst(16)) // Remove "search_playlist_" prefix
                print("🎤 Searching for playlist: '\(playlistName)'")
                let playlists = try databaseManager.searchPlaylists(query: playlistName)
                if let firstPlaylist = playlists.first, let playlistId = firstPlaylist.id {
                    let playlistItems = try databaseManager.getPlaylistItems(playlistId: playlistId)
                    let trackStableIds = playlistItems.map { $0.trackStableId }
                    let tracks = try databaseManager.getTracksByStableIdsPreservingOrder(trackStableIds)
                    if let firstTrack = tracks.first {
                        await prepareSiriAudioSession()
                        await playerEngine.playTrack(firstTrack, queue: tracks)
                        await recordSiriPlaylistPlaybackIfPossible(playlistId: playlistId)
                        completion(INPlayMediaIntentResponse(code: .success, userActivity: nil))
                    } else {
                        completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
                    }
                } else {
                    completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
                }
            } else if identifier == "my_playlist" {
                // Play the most recently played playlist
                let playlists = try databaseManager.getAllPlaylists()
                if let firstPlaylist = playlists.first, let playlistId = firstPlaylist.id {
                    let playlistItems = try databaseManager.getPlaylistItems(playlistId: playlistId)
                    let trackStableIds = playlistItems.map { $0.trackStableId }
                    let tracks = try databaseManager.getTracksByStableIdsPreservingOrder(trackStableIds)
                    if let firstTrack = tracks.first {
                        // Same preparation as every other playlist branch here:
                        // Siri starts playback with the app in the background,
                        // so the session has to be claimed before the engine
                        // touches it.
                        await prepareSiriAudioSession()
                        await playerEngine.playTrack(firstTrack, queue: tracks)
                        await recordSiriPlaylistPlaybackIfPossible(playlistId: playlistId)
                        completion(INPlayMediaIntentResponse(code: .success, userActivity: nil))
                    } else {
                        completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
                    }
                } else {
                    completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
                }
            } else if identifier.hasPrefix("playlist_") {
                let playlistIdString = String(identifier.dropFirst(9)) // Remove "playlist_" prefix
                print("🎤 Playing playlist with ID: '\(playlistIdString)'")
                if let playlistId = Int64(playlistIdString) {
                    let playlistItems = try databaseManager.getPlaylistItems(playlistId: playlistId)
                    let trackStableIds = playlistItems.map { $0.trackStableId }
                    let tracks = try databaseManager.getTracksByStableIdsPreservingOrder(trackStableIds)
                    print("🎤 Found \(tracks.count) tracks in playlist \(playlistId)")
                    if let firstTrack = tracks.first {
                        await prepareSiriAudioSession()
                        await playerEngine.playTrack(firstTrack, queue: tracks)
                        await recordSiriPlaylistPlaybackIfPossible(playlistId: playlistId)
                        completion(INPlayMediaIntentResponse(code: .success, userActivity: nil))
                    } else {
                        print("❌ No tracks found in playlist \(playlistId)")
                        completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
                    }
                } else {
                    print("❌ Invalid playlist ID: '\(playlistIdString)'")
                    completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
                }
            } else if identifier == "search_playlist_unknown" {
                // Generic playlist request - play first playlist
                let playlists = try databaseManager.getAllPlaylists()
                if let firstPlaylist = playlists.first, let playlistId = firstPlaylist.id {
                    let playlistItems = try databaseManager.getPlaylistItems(playlistId: playlistId)
                    let trackStableIds = playlistItems.map { $0.trackStableId }
                    let tracks = try databaseManager.getTracksByStableIdsPreservingOrder(trackStableIds)
                    if let firstTrack = tracks.first {
                        await prepareSiriAudioSession()
                        await playerEngine.playTrack(firstTrack, queue: tracks)
                        await recordSiriPlaylistPlaybackIfPossible(playlistId: playlistId)
                        completion(INPlayMediaIntentResponse(code: .success, userActivity: nil))
                    } else {
                        completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
                    }
                } else {
                    completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
                }
            } else if identifier.hasPrefix("search_album_") {
                let albumName = String(identifier.dropFirst(13))
                print("🎤 Searching for album: '\(albumName)'")
                let albums = try databaseManager.searchAlbums(query: albumName)
                if let album = albums.first, let albumId = album.id {
                    let tracks = try databaseManager.getTracksByAlbumId(albumId)
                    if let firstTrack = tracks.first {
                        await prepareSiriAudioSession()
                        await playerEngine.playTrack(firstTrack, queue: tracks)
                        completion(INPlayMediaIntentResponse(code: .success, userActivity: nil))
                        return
                    }
                }
                completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
            } else if identifier.hasPrefix("search_artist_") {
                let artistName = String(identifier.dropFirst(14))
                print("🎤 Searching for artist: '\(artistName)'")
                let tracks = try databaseManager.tracksForSpokenArtist(artistName)
                SiriDiag.log("APP artist '\(artistName)' matched \(tracks.count) songs")
                if let firstTrack = tracks.first {
                    await prepareSiriAudioSession()
                    await playerEngine.playTrack(firstTrack, queue: tracks)
                    completion(INPlayMediaIntentResponse(code: .success, userActivity: nil))
                    return
                }
                completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
            } else if identifier.hasPrefix("search_any_") {
                // iOS 27 Siri often sends untyped media requests — cascade
                // songs → albums → artists → playlists against the main DB.
                let name = String(identifier.dropFirst(11))
                print("🎤 Untyped search: '\(name)'")
                SiriDiag.log("APP search_any name=\(name)")
                let tracks = try databaseManager.searchTracks(query: name)
                if let firstTrack = tracks.first {
                    await prepareSiriAudioSession()
                    await playerEngine.playTrack(firstTrack, queue: tracks)
                    completion(INPlayMediaIntentResponse(code: .success, userActivity: nil))
                    return
                }
                if let album = try databaseManager.searchAlbums(query: name).first, let albumId = album.id {
                    let albumTracks = try databaseManager.getTracksByAlbumId(albumId)
                    if let firstTrack = albumTracks.first {
                        await prepareSiriAudioSession()
                        await playerEngine.playTrack(firstTrack, queue: albumTracks)
                        completion(INPlayMediaIntentResponse(code: .success, userActivity: nil))
                        return
                    }
                }
                let artistTracks = try databaseManager.tracksForSpokenArtist(name)
                if let firstTrack = artistTracks.first {
                    await prepareSiriAudioSession()
                    await playerEngine.playTrack(firstTrack, queue: artistTracks)
                    completion(INPlayMediaIntentResponse(code: .success, userActivity: nil))
                    return
                }
                if let playlist = try databaseManager.searchPlaylists(query: name).first, let playlistId = playlist.id {
                    let items = try databaseManager.getPlaylistItems(playlistId: playlistId)
                    let playlistTracks = try databaseManager.getTracksByStableIdsPreservingOrder(
                        items.map { $0.trackStableId }
                    )
                    if let firstTrack = playlistTracks.first {
                        await prepareSiriAudioSession()
                        await playerEngine.playTrack(firstTrack, queue: playlistTracks)
                        completion(INPlayMediaIntentResponse(code: .success, userActivity: nil))
                        return
                    }
                }
                print("❌ Untyped search found nothing for '\(name)'")
                completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
            } else if identifier == "no_favorites" {
                // User requested favorites but none exist
                print("🎵 No favorites found - user needs to add some favorites first")
                completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
            } else if identifier == "music_all" {
                // Play all music
                let tracks = try databaseManager.getAllTracks()
                if let firstTrack = tracks.first {
                    // Set up background session BEFORE starting playback for Siri
                    await prepareSiriAudioSession()
                    await playerEngine.playTrack(firstTrack, queue: tracks)
                    completion(INPlayMediaIntentResponse(code: .success, userActivity: nil))
                } else {
                    completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
                }
            } else {
                // Try to find by stable ID directly
                if let track = try databaseManager.getTrack(byStableId: identifier) {
                    // Check if this track is from favorites by looking at the intent's media items
                    let favoriteIds = try databaseManager.getFavorites()

                    if favoriteIds.contains(identifier) {
                        // This is a favorite track - queue all favorites
                        print("🎵 Playing favorite track with favorites queue")
                        let favoritesTracks = try databaseManager.getTracksByStableIdsPreservingOrder(favoriteIds)
                        await prepareSiriAudioSession()
                        await playerEngine.playTrack(track, queue: favoritesTracks)
                    } else {
                        // Regular track - queue all tracks
                        print("🎵 Playing regular track with all tracks queue")
                        let allTracks = try databaseManager.getAllTracks()
                        // Set up background session BEFORE starting playback for Siri
                        await prepareSiriAudioSession()
                        await playerEngine.playTrack(track, queue: allTracks)
                    }
                    completion(INPlayMediaIntentResponse(code: .success, userActivity: nil))
                } else {
                    completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
                }
            }
        } catch {
            print("❌ Error handling Siri playback: \(error)")
            completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
        }
    }

    /// "Add this song to favorites / to <playlist>" via the legacy
    /// INAddMediaIntent route the SiriIntentsExtension hands to the app.
    func handleSiriAddMediaIntent(_ intent: INAddMediaIntent, completion: @escaping (INIntentResponse) -> Void) async {
        let identifier = intent.mediaItems?.first?.identifier ?? "current_track"
        SiriDiag.log("APP handleSiriAddMediaIntent id=\(identifier) destination=\(String(describing: intent.mediaDestination))")

        // Siri usually reaches a backgrounded app with playback paused, where
        // DatabaseSuspensionCoordinator has GRDB suspended: every write below
        // failed with "Database is suspended" and Siri answered with a generic
        // failure. The system keeps the process running while it handles the
        // intent, so writes are safe until the coordinator is re-synced.
        DatabaseSuspensionCoordinator.shared.beginHold()
        defer { DatabaseSuspensionCoordinator.shared.endHold() }

        let track: Track?
        if identifier == "current_track" {
            // A cold launch has nothing loaded until the saved session is back.
            if playerEngine.currentTrack == nil {
                await playerEngine.ensureSavedStateRestored()
            }
            track = playerEngine.currentTrack
        } else {
            track = try? databaseManager.getTrack(byStableId: identifier)
        }
        guard let track else {
            print("❌ AddMedia: no track to act on")
            completion(INAddMediaIntentResponse(code: .failure, userActivity: nil))
            return
        }

        do {
            if case .playlist(let playlistName)? = intent.mediaDestination,
               !Self.isFavoritesDestination(playlistName) {
                let playlists = try databaseManager.searchPlaylists(query: playlistName)
                guard let playlist = playlists.first, let playlistId = playlist.id else {
                    print("❌ AddMedia: playlist '\(playlistName)' not found")
                    completion(INAddMediaIntentResponse(code: .failure, userActivity: nil))
                    return
                }
                try addToPlaylist(playlistId: playlistId, trackStableId: track.stableId)
                print("✅ AddMedia: added '\(track.title)' to playlist '\(playlist.title)'")
            } else {
                // Library/favorites destination — add to favorites, idempotent.
                if try !isFavorite(trackStableId: track.stableId) {
                    try toggleFavorite(trackStableId: track.stableId)
                }
                print("✅ AddMedia: '\(track.title)' is now a favorite")
            }
            completion(INAddMediaIntentResponse(code: .success, userActivity: nil))
        } catch {
            print("❌ AddMedia failed: \(error)")
            completion(INAddMediaIntentResponse(code: .failure, userActivity: nil))
        }
    }

    /// Siri phrases "add this to my favorites" as a playlist destination
    /// named "my favourites" — map those names onto the favorites feature
    /// instead of looking for a playlist that doesn't exist.
    private static func isFavoritesDestination(_ name: String) -> Bool {
        let lowered = name.lowercased()
        let keywords = [
            "favorite", "favourite", "liked", "loved",
            "favori", "favoris", "préféré", "préférés", "préférées",
            "prefere", "preferes", "aimé", "aimés", "aimées", "aime",
            "coup de coeur", "coups de coeur", "coup de cœur", "coups de cœur"
        ]
        return keywords.contains { lowered.contains($0) }
    }
}

enum AppCoordinatorError: Error {
    case iCloudNotAvailable
    case iCloudNotSignedIn
    case iCloudContainerInaccessible
    case databaseError
    case indexingError
    case playlistNotFound
    
    var localizedDescription: String {
        switch self {
        case .iCloudNotAvailable:
            return "iCloud Drive is not available on this device."
        case .iCloudNotSignedIn:
            return "Please sign in to iCloud to use this app. Go to Settings > [Your Name] > iCloud and enable iCloud Drive."
        case .iCloudContainerInaccessible:
            return "Cannot access iCloud Drive. Please check your internet connection and iCloud Drive settings."
        case .databaseError:
            return "Database error occurred."
        case .indexingError:
            return "Error indexing music library."
        case .playlistNotFound:
            return "Playlist not found."
        }
    }
}
