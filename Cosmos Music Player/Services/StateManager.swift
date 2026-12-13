//
//  StateManager.swift
//  Cosmos Music Player
//
//  Manages JSON state files for favorites and playlists in iCloud Drive
//

import Foundation

class StateManager: @unchecked Sendable {
    static let shared = StateManager()
    
    private var resolvedContainerURL: URL?
    private let containerLock = NSLock()

    private init() {
        // Deliberately empty. Resolving the ubiquity container is expensive -
        // Apple documents url(forUbiquityContainerIdentifier:) as slow enough
        // that it must not be called on the main thread, and on a first install
        // it blocks while the container is registered. This singleton is a
        // stored property of the main-actor AppCoordinator, so doing it here
        // froze the UI during launch. It is resolved lazily instead, by which
        // point the callers that need it run off the main actor.
    }

    /// The iCloud container URL, cached only after a successful resolution.
    ///
    /// A nil result is deliberately not cached. The container commonly is not
    /// ready during the first moments of launch, and treating that transient
    /// state as final leaves every later direct library scan local-only until
    /// the process is restarted.
    private var iCloudContainerURL: URL? {
        guard FileManager.default.ubiquityIdentityToken != nil else {
            containerLock.lock()
            resolvedContainerURL = nil
            containerLock.unlock()
            return nil
        }

        containerLock.lock()
        if let resolvedContainerURL {
            containerLock.unlock()
            return resolvedContainerURL
        }
        containerLock.unlock()

        // Do not hold the lock across this potentially slow system call. Two
        // simultaneous first callers may both resolve, but they cache the same
        // container and neither blocks unrelated state reads behind the other.
        guard let containerURL = FileManager.default.url(forUbiquityContainerIdentifier: nil) else {
            return nil
        }

        containerLock.lock()
        resolvedContainerURL = containerURL
        containerLock.unlock()
        return containerURL
    }

    /// Resolves the container ahead of time so the first real caller doesn't
    /// pay for it. Call from a background context during launch.
    func prewarmiCloudContainer() {
        _ = iCloudContainerURL
    }

    /// Exposes the successfully cached container to the coordinator, while
    /// retaining the retry-on-nil behavior above.
    func resolveiCloudContainerURL() -> URL? {
        iCloudContainerURL
    }

    private func getAppFolderURL() -> URL? {
        guard let containerURL = iCloudContainerURL else { return nil }
        return containerURL.appendingPathComponent("Documents", isDirectory: true)
    }
    
    func createAppFolderIfNeeded() throws {
        guard let appFolderURL = getAppFolderURL() else {
            throw StateManagerError.iCloudNotAvailable
        }
        
        if !FileManager.default.fileExists(atPath: appFolderURL.path) {
            try FileManager.default.createDirectory(at: appFolderURL, 
                                                 withIntermediateDirectories: true, 
                                                 attributes: nil)
        }
    }
    
    // MARK: - Favorites
    
    func saveFavorites(_ favorites: [String]) throws {
        print("💾 StateManager: Saving \(favorites.count) favorites - \(favorites)")
        let favoritesState = FavoritesState(favorites: favorites)
        
        // Always save to local Documents first (survives app reinstall)
        try saveToLocalDocuments(favoritesState)
        
        // Also try to save to iCloud Drive if available
        do {
            try createAppFolderIfNeeded()
            guard let appFolderURL = getAppFolderURL() else {
                print("⚠️ iCloud not available, favorites saved locally only")
                return
            }
            
            let favoritesURL = appFolderURL.appendingPathComponent("favorites.json")
            try saveJSONAtomically(favoritesState, to: favoritesURL, coordinated: true)
            print("✅ Favorites saved to both local and iCloud")
        } catch {
            print("⚠️ Failed to save to iCloud, but local save succeeded: \(error)")
        }
    }
    
    private func saveToLocalDocuments(_ favoritesState: FavoritesState) throws {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let localFavoritesURL = documentsURL.appendingPathComponent("cosmos-favorites.json")
        try saveJSONAtomically(favoritesState, to: localFavoritesURL)
        print("📱 Favorites saved locally to: \(localFavoritesURL.path)")
    }
    
    func loadFavorites() throws -> [String] {
        print("📂 StateManager: Loading favorites...")

        // Prefer iCloud Drive first so edits from another device (e.g. Mac) are
        // picked up instead of being shadowed by local cosmos-favorites.json (issue #121).
        if let appFolderURL = getAppFolderURL() {
            let favoritesURL = appFolderURL.appendingPathComponent("favorites.json")
            print("📂 StateManager: Checking iCloud file at: \(favoritesURL.path)")

            if ubiquitousItemExists(at: favoritesURL) {
                do {
                    let data = try readUbiquitousFile(at: favoritesURL)
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    let favoritesState = try decoder.decode(FavoritesState.self, from: data)
                    print("☁️ Loaded favorites from iCloud: \(favoritesState.favorites.count) items")
                    if !favoritesState.favorites.isEmpty {
                        return favoritesState.favorites
                    }
                    print("📂 iCloud favorites file is empty, checking local backup...")
                } catch {
                    print("⚠️ Failed to load favorites from iCloud, falling back to local: \(error)")
                }
            } else {
                print("📭 No iCloud favorites file found")
            }
        }

        // Fall back to local Documents when iCloud is unavailable or empty
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let localFavoritesURL = documentsURL.appendingPathComponent("cosmos-favorites.json")
        print("📂 StateManager: Checking local file at: \(localFavoritesURL.path)")

        if FileManager.default.fileExists(atPath: localFavoritesURL.path) {
            do {
                let data = try Data(contentsOf: localFavoritesURL)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let favoritesState = try decoder.decode(FavoritesState.self, from: data)
                print("📱 Loaded favorites from local storage: \(favoritesState.favorites.count) items")
                return favoritesState.favorites
            } catch {
                print("⚠️ Failed to load local favorites: \(error)")
            }
        } else {
            print("📂 StateManager: Local file does not exist")
        }

        print("📭 No favorites found (neither iCloud nor local)")
        return []
    }
    
    // MARK: - Playlists
    
    func savePlaylist(_ playlist: PlaylistState) throws {
        // Always save to local Documents first (survives app reinstall)
        try savePlaylistToLocalDocuments(playlist)
        
        // Also try to save to iCloud Drive if available
        do {
            try createAppFolderIfNeeded()
            guard let appFolderURL = getAppFolderURL() else {
                print("⚠️ iCloud not available, playlist saved locally only")
                return
            }
            
            let playlistsFolder = appFolderURL.appendingPathComponent("playlists", isDirectory: true)
            if !FileManager.default.fileExists(atPath: playlistsFolder.path) {
                try FileManager.default.createDirectory(at: playlistsFolder, 
                                                     withIntermediateDirectories: true, 
                                                     attributes: nil)
            }
            
            let playlistURL = playlistsFolder.appendingPathComponent("playlist-\(playlist.slug).json")
            try saveJSONAtomically(playlist, to: playlistURL, coordinated: true)
            print("✅ Playlist saved to both local and iCloud")
        } catch {
            print("⚠️ Failed to save playlist to iCloud, but local save succeeded: \(error)")
        }
    }
    
    private func savePlaylistToLocalDocuments(_ playlist: PlaylistState) throws {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let localPlaylistsFolder = documentsURL.appendingPathComponent("cosmos-playlists", isDirectory: true)
        
        if !FileManager.default.fileExists(atPath: localPlaylistsFolder.path) {
            try FileManager.default.createDirectory(at: localPlaylistsFolder, 
                                                 withIntermediateDirectories: true, 
                                                 attributes: nil)
        }
        
        let localPlaylistURL = localPlaylistsFolder.appendingPathComponent("playlist-\(playlist.slug).json")
        try saveJSONAtomically(playlist, to: localPlaylistURL)
        print("📱 Playlist saved locally to: \(localPlaylistURL.path)")
    }
    
    func loadPlaylist(slug: String) throws -> PlaylistState? {
        guard let appFolderURL = getAppFolderURL() else {
            throw StateManagerError.iCloudNotAvailable
        }

        let playlistsFolder = appFolderURL.appendingPathComponent("playlists", isDirectory: true)
        let playlistURL = playlistsFolder.appendingPathComponent("playlist-\(slug).json")

        guard ubiquitousItemExists(at: playlistURL) else {
            return nil
        }

        do {
            let data = try readUbiquitousFile(at: playlistURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let playlist = try decoder.decode(PlaylistState.self, from: data)
            return playlist
        } catch is DecodingError {
            print("⚠️ Corrupted cloud playlist '\(slug)' - trying local backup")
            if let localPlaylist = try? loadPlaylistFromLocalDocuments(slug: slug) {
                print("✅ Recovered playlist '\(slug)' from local backup")
                return localPlaylist
            }
            throw StateManagerError.invalidData
        } catch {
            print("⚠️ Failed to load cloud playlist '\(slug)': \(error)")
            throw error
        }
    }

    private func loadPlaylistFromLocalDocuments(slug: String) throws -> PlaylistState? {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let localPlaylistsFolder = documentsURL.appendingPathComponent("cosmos-playlists", isDirectory: true)
        let localPlaylistURL = localPlaylistsFolder.appendingPathComponent("playlist-\(slug).json")

        guard FileManager.default.fileExists(atPath: localPlaylistURL.path) else {
            return nil
        }

        let data = try Data(contentsOf: localPlaylistURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PlaylistState.self, from: data)
    }
    
    func getAllPlaylists() throws -> [PlaylistState] {
        guard let appFolderURL = getAppFolderURL() else {
            throw StateManagerError.iCloudNotAvailable
        }
        
        let playlistsFolder = appFolderURL.appendingPathComponent("playlists", isDirectory: true)
        
        guard FileManager.default.fileExists(atPath: playlistsFolder.path) else {
            return []
        }
        
        var dirCoordinatorError: NSError?
        var dirResult: Result<[URL], Error> = .success([])
        NSFileCoordinator().coordinate(readingItemAt: playlistsFolder, options: [], error: &dirCoordinatorError) { folderURL in
            dirResult = Result {
                try FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil)
            }
        }
        if let dirCoordinatorError {
            throw dirCoordinatorError
        }
        let rawEntries = try dirResult.get()

        // Include both materialized `playlist-*.json` files and undownloaded
        // `.playlist-*.json.icloud` placeholders so playlists created or evicted
        // on another device are still discovered and fetched (issue #121).
        var seenPaths = Set<String>()
        var playlistFiles: [URL] = []
        for entry in rawEntries {
            let resolvedURL: URL?
            if entry.pathExtension == "json" {
                resolvedURL = entry
            } else if let unplaceholder = unplaceholderURL(for: entry), unplaceholder.pathExtension == "json" {
                resolvedURL = unplaceholder
            } else {
                resolvedURL = nil
            }
            if let resolvedURL, seenPaths.insert(resolvedURL.standardizedFileURL.path).inserted {
                playlistFiles.append(resolvedURL)
            }
        }
        
        var playlists: [PlaylistState] = []
        var corruptedFiles: [URL] = []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        for fileURL in playlistFiles {
            do {
                let data = try readUbiquitousFile(at: fileURL)
                let playlist = try decoder.decode(PlaylistState.self, from: data)
                playlists.append(playlist)
            } catch is DecodingError {
                print("⚠️ Corrupted playlist JSON \(fileURL.lastPathComponent)")

                // Only actual JSON corruption should fall back to local backup
                // or quarantine — transient download/coordinator errors must
                // never overwrite a newer iCloud file with a stale local copy.
                let slug = fileURL.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "playlist-", with: "")
                if let recoveredPlaylist = try? loadPlaylistFromLocalDocuments(slug: slug) {
                    print("✅ Recovered playlist from local backup: \(slug)")
                    playlists.append(recoveredPlaylist)
                    try? savePlaylist(recoveredPlaylist)
                } else {
                    corruptedFiles.append(fileURL)
                    print("❌ Unable to recover playlist: \(fileURL.lastPathComponent)")
                }
            } catch {
                if let nsError = error as NSError?,
                   nsError.domain == NSPOSIXErrorDomain && nsError.code == 81 {
                    print("🔐 Authentication required for playlist file: \(fileURL.lastPathComponent)")
                    throw StateManagerError.iCloudNotAvailable
                }
                print("⚠️ Skipping unreadable cloud playlist \(fileURL.lastPathComponent) without overwriting: \(error)")
            }
        }

        // Move corrupted files to a quarantine folder
        if !corruptedFiles.isEmpty {
            try? quarantineCorruptedFiles(corruptedFiles, in: playlistsFolder)
        }

        return playlists.sorted { $0.updatedAt > $1.updatedAt }
    }

    private func quarantineCorruptedFiles(_ files: [URL], in folder: URL) throws {
        let quarantineFolder = folder.appendingPathComponent("corrupted", isDirectory: true)

        if !FileManager.default.fileExists(atPath: quarantineFolder.path) {
            try FileManager.default.createDirectory(at: quarantineFolder,
                                                 withIntermediateDirectories: true,
                                                 attributes: nil)
        }

        for file in files {
            let destination = quarantineFolder.appendingPathComponent(file.lastPathComponent)
            try? FileManager.default.moveItem(at: file, to: destination)
            print("🗄️ Moved corrupted file to quarantine: \(file.lastPathComponent)")
        }
    }
    
    func deletePlaylist(slug: String) throws {
        // Delete from local Documents first
        try deletePlaylistFromLocalDocuments(slug: slug)
        
        // Also try to delete from iCloud Drive if available
        do {
            guard let appFolderURL = getAppFolderURL() else {
                print("⚠️ iCloud not available, playlist deleted locally only")
                return
            }
            
            let playlistsFolder = appFolderURL.appendingPathComponent("playlists", isDirectory: true)
            let playlistURL = playlistsFolder.appendingPathComponent("playlist-\(slug).json")
            
            if ubiquitousItemExists(at: playlistURL) {
                var coordinatorError: NSError?
                var deleteError: Error?
                NSFileCoordinator().coordinate(writingItemAt: playlistURL, options: .forDeleting, error: &coordinatorError) { targetURL in
                    do {
                        if FileManager.default.fileExists(atPath: targetURL.path) {
                            try FileManager.default.removeItem(at: targetURL)
                        }
                    } catch {
                        deleteError = error
                    }
                }
                if let error = coordinatorError ?? deleteError {
                    throw error
                }
                print("☁️ Playlist deleted from iCloud: \(playlistURL.path)")
            }
        } catch {
            print("⚠️ Failed to delete playlist from iCloud, but local delete succeeded: \(error)")
        }
    }
    
    private func deletePlaylistFromLocalDocuments(slug: String) throws {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let localPlaylistsFolder = documentsURL.appendingPathComponent("cosmos-playlists", isDirectory: true)
        let localPlaylistURL = localPlaylistsFolder.appendingPathComponent("playlist-\(slug).json")
        
        if FileManager.default.fileExists(atPath: localPlaylistURL.path) {
            try FileManager.default.removeItem(at: localPlaylistURL)
            print("📱 Playlist deleted locally: \(localPlaylistURL.path)")
        }
    }
    
    // MARK: - Helper methods

    func placeholderURL(for url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    func unplaceholderURL(for url: URL) -> URL? {
        let name = url.lastPathComponent
        guard name.hasPrefix("."), name.hasSuffix(".icloud") else { return nil }
        let stripped = String(name.dropFirst().dropLast(".icloud".count))
        guard !stripped.isEmpty else { return nil }
        return url.deletingLastPathComponent().appendingPathComponent(stripped)
    }

    private func ubiquitousItemExists(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
            || FileManager.default.fileExists(atPath: placeholderURL(for: url).path)
    }

    /// Reads an iCloud Drive state file through NSFileCoordinator after
    /// ensuring iCloud has fetched the current version when the local copy is
    /// stale (`.downloaded`) or a placeholder (`.notDownloaded`) (issue #121).
    private func readUbiquitousFile(at url: URL) throws -> Data {
        var targetURL = url
        targetURL.removeAllCachedResourceValues()

        let placeholder = placeholderURL(for: targetURL)
        let isPlaceholderOnly = !FileManager.default.fileExists(atPath: targetURL.path)
            && FileManager.default.fileExists(atPath: placeholder.path)

        let values = try? targetURL.resourceValues(forKeys: [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey
        ])
        let needsDownload = isPlaceholderOnly
            || (values?.isUbiquitousItem == true && values?.ubiquitousItemDownloadingStatus != .current)

        if needsDownload {
            let downloadURL = isPlaceholderOnly ? placeholder : targetURL
            try FileManager.default.startDownloadingUbiquitousItem(at: downloadURL)

            // startDownloadingUbiquitousItem is asynchronous. Wait briefly for
            // `bird` to deliver the current version so NSFileCoordinator does
            // not read a stale `.downloaded` local copy.
            let deadline = Date().addingTimeInterval(6.0)
            while Date() < deadline {
                targetURL.removeAllCachedResourceValues()
                if FileManager.default.fileExists(atPath: targetURL.path),
                   let refreshed = try? targetURL.resourceValues(forKeys: [
                       .isUbiquitousItemKey,
                       .ubiquitousItemDownloadingStatusKey,
                       .ubiquitousItemDownloadingErrorKey
                   ]) {
                    if let downloadError = refreshed.ubiquitousItemDownloadingError {
                        throw downloadError
                    }
                    if refreshed.isUbiquitousItem != true
                        || refreshed.ubiquitousItemDownloadingStatus == .current {
                        break
                    }
                }
                Thread.sleep(forTimeInterval: 0.15)
            }

            // If a newer cloud version was known to exist (`.downloaded`) and
            // still hasn't reached `.current`, fail instead of returning stale
            // bytes that a subsequent sync would write back over iCloud.
            targetURL.removeAllCachedResourceValues()
            let finalValues = try? targetURL.resourceValues(forKeys: [
                .isUbiquitousItemKey,
                .ubiquitousItemDownloadingStatusKey
            ])
            if finalValues?.isUbiquitousItem == true,
               finalValues?.ubiquitousItemDownloadingStatus == .downloaded {
                throw StateManagerError.staleCloudCopy
            }
        }

        var coordinatorError: NSError?
        var readResult: Result<Data, Error> = .failure(StateManagerError.fileNotFound)
        NSFileCoordinator().coordinate(readingItemAt: targetURL, options: [], error: &coordinatorError) { readingURL in
            readResult = Result { try Data(contentsOf: readingURL) }
        }
        if let coordinatorError {
            throw coordinatorError
        }
        return try readResult.get()
    }

    private func saveJSONAtomically<T: Codable>(_ object: T, to url: URL, coordinated: Bool = false) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        encoder.dateEncodingStrategy = .iso8601
        
        let data = try encoder.encode(object)

        if coordinated {
            // Write to temporaryDirectory so transient `.tmp` files are never
            // created inside iCloud Drive, then replace through NSFileCoordinator.
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("cosmos-\(UUID().uuidString).json")
            try data.write(to: tempURL, options: .atomic)
            defer { try? FileManager.default.removeItem(at: tempURL) }

            var coordinatorError: NSError?
            var writeError: Error?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinatorError) { targetURL in
                do {
                    _ = try FileManager.default.replaceItemAt(targetURL, withItemAt: tempURL)
                } catch {
                    writeError = error
                }
            }
            if let error = coordinatorError ?? writeError {
                throw error
            }
            return
        }

        let tempURL = url.appendingPathExtension("tmp")
        try data.write(to: tempURL)
        _ = try FileManager.default.replaceItem(at: url, withItemAt: tempURL, 
                                              backupItemName: nil, options: [], 
                                              resultingItemURL: nil)
    }
    
    func getMusicFolderURL() -> URL? {
        return getAppFolderURL()
    }
    
    func checkiCloudAvailability() -> Bool {
        // Check if user is signed into iCloud
        guard FileManager.default.ubiquityIdentityToken != nil else {
            return false
        }
        
        // Use the same retrying resolver as every consumer. This both verifies
        // availability and populates the cache a later scanner read will use.
        return resolveiCloudContainerURL() != nil
    }
}

// MARK: - Player State Persistence

struct PlayerState: Codable {
    let currentTrackStableId: String?
    let playbackTime: TimeInterval
    let isPlaying: Bool
    let queueTrackIds: [String]
    let currentIndex: Int
    let isRepeating: Bool
    let isShuffled: Bool
    let isLoopingSong: Bool
    let originalQueueTrackIds: [String]
    let lastSavedAt: Date
}

extension StateManager {
    func savePlayerState(_ playerState: PlayerState) throws {
        print("💾 StateManager: Saving player state - track: \(playerState.currentTrackStableId ?? "nil"), time: \(playerState.playbackTime)")
        
        // Always save to local Documents first (survives app reinstall)
        try savePlayerStateToLocalDocuments(playerState)
        
        // Also try to save to iCloud Drive if available
        do {
            try createAppFolderIfNeeded()
            guard let appFolderURL = getAppFolderURL() else {
                print("⚠️ iCloud not available, player state saved locally only")
                return
            }
            
            let playerStateURL = appFolderURL.appendingPathComponent("player-state.json")
            try saveJSONAtomically(playerState, to: playerStateURL, coordinated: true)
            print("✅ Player state saved to both local and iCloud")
        } catch {
            print("⚠️ Failed to save player state to iCloud, but local save succeeded: \(error)")
        }
    }
    
    private func savePlayerStateToLocalDocuments(_ playerState: PlayerState) throws {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let localPlayerStateURL = documentsURL.appendingPathComponent("cosmos-player-state.json")
        try saveJSONAtomically(playerState, to: localPlayerStateURL)
        print("📱 Player state saved locally to: \(localPlayerStateURL.path)")
    }
    
    func loadPlayerState() throws -> PlayerState? {
        print("📂 StateManager: Loading player state...")
        
        // Try loading from local Documents first (survives app reinstall)
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let localPlayerStateURL = documentsURL.appendingPathComponent("cosmos-player-state.json")
        
        print("📂 StateManager: Checking local player state at: \(localPlayerStateURL.path)")
        
        if FileManager.default.fileExists(atPath: localPlayerStateURL.path) {
            do {
                let data = try Data(contentsOf: localPlayerStateURL)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let playerState = try decoder.decode(PlayerState.self, from: data)
                print("📱 Loaded player state from local storage - track: \(playerState.currentTrackStableId ?? "nil"), time: \(playerState.playbackTime)")
                return playerState
            } catch {
                print("⚠️ Failed to load local player state: \(error)")
            }
        } else {
            print("📂 StateManager: Local player state file does not exist")
        }
        
        // Fallback to iCloud Drive if local doesn't exist
        guard let appFolderURL = getAppFolderURL() else {
            print("📭 No player state found (neither local nor iCloud)")
            return nil
        }
        
        let playerStateURL = appFolderURL.appendingPathComponent("player-state.json")
        print("📂 StateManager: Checking iCloud player state at: \(playerStateURL.path)")
        
        guard ubiquitousItemExists(at: playerStateURL) else {
            print("📭 No iCloud player state file found")
            return nil
        }
        
        do {
            let playerStateData = try readUbiquitousFile(at: playerStateURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let playerState = try decoder.decode(PlayerState.self, from: playerStateData)
            print("☁️ Loaded player state from iCloud - track: \(playerState.currentTrackStableId ?? "nil"), time: \(playerState.playbackTime)")
            return playerState
        } catch {
            print("❌ Failed to load player state from iCloud: \(error)")
            return nil
        }
    }
}

enum StateManagerError: Error {
    case iCloudNotAvailable
    case fileNotFound
    case invalidData
    case staleCloudCopy
}
