//
//  SearchM3UAndArtistCacheTests.swift
//  CosmosMusicPlayerTests
//
//  Covers:
//  - LibrarySearch (terms, diacritic/case-insensitive matches, duplicate-track fullListIndex, queueSource)
//  - TrackSearchIndex order-independent signature & metadata change sensitivity
//  - M3UParser, M3UWriter, and M3ULibraryIndex matching & ambiguity rejection
//  - ArtistPhotoStore save/load/remove & Disable Artist Lookup gating
//  - SpotifyAPI.purgeExpiredDiskCache() preserving fresh files and purging expired/corrupt ones
//

import UIKit
import XCTest
@testable import Cosmos_Music_Player

final class SearchM3UAndArtistCacheTests: XCTestCase {

    // MARK: - LibrarySearch & TrackSearchIndex

    func testLibrarySearchTermsAndAccentInsensitiveMatching() {
        XCTAssertTrue(LibrarySearch.terms(in: "   ").isEmpty)
        let terms = LibrarySearch.terms(in: "  Café   Del Mar ")
        XCTAssertEqual(terms, ["cafe", "del", "mar"])

        XCTAssertTrue(LibrarySearch.matches(terms: terms, in: "Cafe", "Del Mar (Remix)"))
        XCTAssertFalse(LibrarySearch.matches(terms: terms, in: "Cafe", "Only"))
    }

    func testLibrarySearchFullListIndexHandlesDuplicateTracksInPlaylist() {
        func makeTrack(_ id: String, title: String) -> Track {
            Track(
                id: nil, stableId: id, albumId: nil, artistId: nil,
                title: title, trackNo: nil, discNo: nil, durationMs: 120_000,
                sampleRate: 44_100, bitDepth: 16, channels: 2,
                path: "/\(id).mp3", fileSize: 100
            )
        }

        let t1 = makeTrack("dup", title: "Repeat Song")
        let t2 = makeTrack("other", title: "Other Track")
        let full = [t2, t1, t2, t1] // "dup" appears at indices 1 and 3
        let filtered = [t1, t1]     // filtered indices 0 and 1

        XCTAssertEqual(LibrarySearch.fullListIndex(ofFiltered: 0, in: filtered, within: full), 1)
        XCTAssertEqual(LibrarySearch.fullListIndex(ofFiltered: 1, in: filtered, within: full), 3)
        XCTAssertEqual(LibrarySearch.fullListIndex(ofFiltered: 99, in: filtered, within: full), 0)
    }

    func testTrackSearchIndexSignatureIsOrderIndependentYetMetadataSensitive() {
        let a = Track(
            id: 1, stableId: "a", albumId: 1, artistId: 1,
            title: "Alpha", trackNo: 1, discNo: 1, durationMs: 100_000,
            sampleRate: 44_100, bitDepth: 16, channels: 2, path: "/a.flac", fileSize: 500
        )
        let b = Track(
            id: 2, stableId: "b", albumId: 1, artistId: 1,
            title: "Beta", trackNo: 2, discNo: 1, durationMs: 200_000,
            sampleRate: 44_100, bitDepth: 16, channels: 2, path: "/b.flac", fileSize: 600
        )
        var bRenamed = b
        bRenamed.title = "Beta (Remastered)"

        XCTAssertEqual(
            TrackSearchIndex.signature(for: [a, b]),
            TrackSearchIndex.signature(for: [b, a]),
            "Sorting the same tracks must not invalidate the search index signature"
        )
        XCTAssertNotEqual(
            TrackSearchIndex.signature(for: [a, b]),
            TrackSearchIndex.signature(for: [a, bRenamed]),
            "Changing a track title must invalidate the search index signature"
        )
    }

    // MARK: - M3U / M3U8 Import, Export & Matching

    func testM3UWriterAndParserRoundTripAndNewlineSanitization() {
        let items = [
            M3UWriter.Item(durationSeconds: 215, artist: "Daft Punk", title: "Aerodynamic", location: "Albums/Discovery/02 Aerodynamic.flac"),
            M3UWriter.Item(durationSeconds: nil, artist: nil, title: "Line1\nLine2", location: "Singles/Untitled.mp3")
        ]
        let m3u8 = M3UWriter.m3u8(name: "Road\nTrip", items: items)
        XCTAssertTrue(m3u8.hasPrefix("#EXTM3U\n#PLAYLIST:Road Trip\n"))

        let parsed = M3UParser.parse(text: m3u8)
        XCTAssertEqual(parsed.name, "Road Trip")
        XCTAssertEqual(parsed.entries.count, 2)
        XCTAssertEqual(parsed.entries[0].durationSeconds, 215)
        XCTAssertEqual(parsed.entries[0].info, "Daft Punk - Aerodynamic")
        XCTAssertEqual(parsed.entries[1].info, "Line1 Line2")
        XCTAssertNil(parsed.entries[1].durationSeconds)
    }

    func testM3ULibraryIndexMatchingAndAmbiguityRefusal() {
        let library = [
            M3ULibraryTrack(stableId: "1", path: "/Music/Daft Punk/Discovery/01 One More Time.flac", title: "One More Time", artists: ["Daft Punk"], durationMs: 320_000),
            M3ULibraryTrack(stableId: "2", path: "/Music/Artist A/Track.mp3", title: "Duplicate Name", artists: ["Artist A"], durationMs: 180_000),
            M3ULibraryTrack(stableId: "3", path: "/Music/Artist B/Track.mp3", title: "Duplicate Name", artists: ["Artist B"], durationMs: 180_000)
        ]
        let index = M3ULibraryIndex(tracks: library)

        // Exact path match
        let exact = M3UParser.parse(text: "/Music/Daft Punk/Discovery/01 One More Time.flac").entries[0]
        let exactMatch = index.match(exact, playlistDirectory: nil)
        XCTAssertEqual(exactMatch?.trackIndex, 0)
        XCTAssertEqual(exactMatch?.method, .exactPath)

        // Artist + Title match when file path moved
        let moved = M3UParser.parse(text: """
        #EXTM3U
        #EXTINF:321,Daft Punk - One More Time
        /DifferentDrive/Moved/song.mp3
        """).entries[0]
        let movedMatch = index.match(moved, playlistDirectory: nil)
        XCTAssertEqual(movedMatch?.trackIndex, 0)
        XCTAssertEqual(movedMatch?.method, .artistTitle)

        // Ambiguous filename & title with no distinguishing artist must return nil (refuse to guess)
        let ambiguous = M3UParser.parse(text: "Track.mp3").entries[0]
        XCTAssertNil(index.match(ambiguous, playlistDirectory: nil))
    }

    // MARK: - ArtistPhotoStore & Disable Artist Lookup

    func testArtistPhotoStoreRoundTripAndFetchArtistInfoToggle() async throws {
        let artistName = "UnitTestArtist_\(UUID().uuidString)"
        let store = ArtistPhotoStore.shared
        defer {
            Task { await store.remove(for: artistName) }
        }

        // Render a tiny 8x8 PNG
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        let pngData = renderer.pngData { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }

        await store.store(pngData, for: artistName)
        let loaded = await store.cachedPhoto(for: artistName)
        XCTAssertNotNil(loaded)

        await store.remove(for: artistName)
        let afterRemove = await store.cachedPhoto(for: artistName)
        XCTAssertNil(afterRemove)

        // Disable artist lookup -> photo(for:artistId:) must immediately return nil without networking
        let defaults = UserDefaults.standard
        let originalPref = defaults.object(forKey: HybridMusicAPIService.fetchArtistInfoKey)
        defer {
            if let originalPref {
                defaults.set(originalPref, forKey: HybridMusicAPIService.fetchArtistInfoKey)
            } else {
                defaults.removeObject(forKey: HybridMusicAPIService.fetchArtistInfoKey)
            }
        }
        defaults.set(false, forKey: HybridMusicAPIService.fetchArtistInfoKey)
        XCTAssertFalse(HybridMusicAPIService.isFetchArtistInfoEnabled)

        let blockedPhoto = await store.photo(for: "NonExistentArtist_\(UUID().uuidString)", artistId: nil)
        XCTAssertNil(blockedPhoto)
    }

    // MARK: - SpotifyAPI Expired Disk Cache Purge

    func testSpotifyAPIPurgeExpiredDiskCacheKeepsFreshAndDeletesExpiredAndCorrupt() async throws {
        let fm = FileManager.default
        let docs = try XCTUnwrap(fm.urls(for: .documentDirectory, in: .userDomainMask).first)
        let spotifyDir = docs.appendingPathComponent("SpotifyCache", isDirectory: true)
        try fm.createDirectory(at: spotifyDir, withIntermediateDirectories: true)

        let freshURL = spotifyDir.appendingPathComponent("unittest_fresh_\(UUID().uuidString).json")
        let expiredURL = spotifyDir.appendingPathComponent("unittest_expired_\(UUID().uuidString).json")
        let corruptURL = spotifyDir.appendingPathComponent("unittest_corrupt_\(UUID().uuidString).json")
        defer {
            try? fm.removeItem(at: freshURL)
            try? fm.removeItem(at: expiredURL)
            try? fm.removeItem(at: corruptURL)
        }

        let dummyArtist = SpotifyArtist(
            id: "id1",
            name: "Test",
            genres: ["electronic"],
            images: [],
            popularity: 50,
            followers: SpotifyFollowers(href: nil, total: 100),
            externalUrls: SpotifyExternalUrls(spotify: "https://open.spotify.com/artist/id1"),
            href: "https://api.spotify.com/v1/artists/id1",
            uri: "spotify:artist:id1"
        )
        let freshEntry = CachedSpotifyArtistInfo(artistName: "Fresh", spotifyArtist: dummyArtist, cachedAt: Date())
        let expiredEntry = CachedSpotifyArtistInfo(
            artistName: "Old",
            spotifyArtist: dummyArtist,
            cachedAt: Date().addingTimeInterval(-(60 * 60 * 24 * 60)) // 60 days old
        )

        try JSONEncoder().encode(freshEntry).write(to: freshURL)
        try JSONEncoder().encode(expiredEntry).write(to: expiredURL)
        try Data("{not-valid-json".utf8).write(to: corruptURL)

        await SpotifyAPIService.shared.purgeExpiredDiskCache()

        XCTAssertTrue(fm.fileExists(atPath: freshURL.path), "Fresh Spotify cache entry must be kept")
        XCTAssertFalse(fm.fileExists(atPath: expiredURL.path), "Expired Spotify cache entry must be purged")
        XCTAssertFalse(fm.fileExists(atPath: corruptURL.path), "Corrupt Spotify cache entry must be purged")
    }
}
