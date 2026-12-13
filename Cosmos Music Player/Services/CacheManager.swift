//
//  CacheManager.swift
//  Cosmos Music Player
//
//  Measures and safely purges on-disk caches (artwork, artist photos,
//  artist metadata, lyrics, and network/temp caches) without touching
//  user audio libraries, playlists, favorites, or preferences (issue #133).
//

import Foundation

enum CacheCategory: String, CaseIterable, Identifiable, Sendable {
    case artwork
    case artistPhotos
    case artistMetadata
    case lyrics
    case networkAndTemp

    var id: String { rawValue }
}

struct CacheStorageBreakdown: Equatable, Sendable {
    var artworkBytes: Int64 = 0
    var artistPhotosBytes: Int64 = 0
    var artistMetadataBytes: Int64 = 0
    var lyricsBytes: Int64 = 0
    var networkAndTempBytes: Int64 = 0

    var totalBytes: Int64 {
        artworkBytes + artistPhotosBytes + artistMetadataBytes + lyricsBytes + networkAndTempBytes
    }

    func bytes(for category: CacheCategory) -> Int64 {
        switch category {
        case .artwork: return artworkBytes
        case .artistPhotos: return artistPhotosBytes
        case .artistMetadata: return artistMetadataBytes
        case .lyrics: return lyricsBytes
        case .networkAndTemp: return networkAndTempBytes
        }
    }
}

enum CacheManager {
    /// Computes on-disk cache sizes off the main thread.
    nonisolated static func measureStorage() async -> CacheStorageBreakdown {
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let documentsURL = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            let cachesURL = fm.urls(for: .cachesDirectory, in: .userDomainMask).first

            var breakdown = CacheStorageBreakdown()

            if let documentsURL {
                breakdown.artworkBytes = directorySize(at: documentsURL.appendingPathComponent("ArtworkCache", isDirectory: true))
                    + fileSize(at: documentsURL.appendingPathComponent("ArtworkMapping.plist"))

                breakdown.artistMetadataBytes = directorySize(at: documentsURL.appendingPathComponent("HybridMusicCache", isDirectory: true))
                    + directorySize(at: documentsURL.appendingPathComponent("DiscogsCache", isDirectory: true))
                    + directorySize(at: documentsURL.appendingPathComponent("SpotifyCache", isDirectory: true))

                breakdown.lyricsBytes = directorySize(at: documentsURL.appendingPathComponent("lyrics-cache", isDirectory: true))
            }

            if let cachesURL {
                breakdown.artistPhotosBytes = directorySize(at: cachesURL.appendingPathComponent("ArtistPhotos", isDirectory: true))
            }

            let exportTempURL = fm.temporaryDirectory.appendingPathComponent("PlaylistExport", isDirectory: true)
            breakdown.networkAndTempBytes = Int64(URLCache.shared.currentDiskUsage)
                + directorySize(at: exportTempURL)

            return breakdown
        }.value
    }

    /// Clears a single cache category and refreshes visible UI where needed.
    static func clear(_ category: CacheCategory) async {
        switch category {
        case .artwork:
            await ArtworkManager.shared.clearAllDiskCache()
            await MainActor.run {
                NotificationCenter.default.post(name: NSNotification.Name("LibraryNeedsRefresh"), object: nil)
            }

        case .artistPhotos:
            await ArtistPhotoStore.shared.clearAll()
            await MainActor.run {
                NotificationCenter.default.post(name: NSNotification.Name("LibraryNeedsRefresh"), object: nil)
            }

        case .artistMetadata:
            await HybridMusicAPIService.shared.clearAllCache()
            await DiscogsAPIService.shared.clearAllCache()
            await SpotifyAPIService.shared.clearAllCache()

        case .lyrics:
            await LyricsManager.shared.clearAllCache()

        case .networkAndTemp:
            URLCache.shared.removeAllCachedResponses()
            await Task.detached(priority: .utility) {
                let exportTempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("PlaylistExport", isDirectory: true)
                try? FileManager.default.removeItem(at: exportTempURL)
            }.value
        }
    }

    /// Clears every cache category safely without touching music files,
    /// database rows, playlists, favorites, custom covers, or settings.
    static func clearAll() async {
        await ArtworkManager.shared.clearAllDiskCache()
        await ArtistPhotoStore.shared.clearAll()
        await HybridMusicAPIService.shared.clearAllCache()
        await DiscogsAPIService.shared.clearAllCache()
        await SpotifyAPIService.shared.clearAllCache()
        await LyricsManager.shared.clearAllCache()
        URLCache.shared.removeAllCachedResponses()
        await Task.detached(priority: .utility) {
            let exportTempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("PlaylistExport", isDirectory: true)
            try? FileManager.default.removeItem(at: exportTempURL)
        }.value

        await MainActor.run {
            NotificationCenter.default.post(name: NSNotification.Name("LibraryNeedsRefresh"), object: nil)
        }
    }

    /// Formats a byte count cleanly using system file-size units.
    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(bytes, 0), countStyle: .file)
    }

    private nonisolated static func fileSize(at url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [.fileAllocatedSizeKey, .fileSizeKey]) else {
            return 0
        }
        if let size = values.fileAllocatedSize { return Int64(size) }
        if let size = values.fileSize { return Int64(size) }
        return 0
    }

    private nonisolated static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileAllocatedSizeKey, .fileSizeKey]
        let keySet = Set(keys)
        guard fm.fileExists(atPath: url.path),
              let enumerator = fm.enumerator(
                at: url,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
              ) else {
            return 0
        }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: keySet),
                  values.isRegularFile == true else {
                continue
            }
            if let size = values.fileAllocatedSize {
                total += Int64(size)
            } else if let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}
