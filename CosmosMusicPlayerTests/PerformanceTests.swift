//
//  PerformanceTests.swift
//  CosmosMusicPlayerTests
//
//  Measures hot-path latency at realistic large-library scale (1,000–5,000 tracks)
//  to identify slow paths and prevent performance regressions.
//

import AVFoundation
import QuartzCore
import XCTest
@testable import Cosmos_Music_Player

final class PerformanceTests: XCTestCase {

    private func elapsedMs(_ block: () throws -> Void) rethrows -> Double {
        let start = CACurrentMediaTime()
        try block()
        return (CACurrentMediaTime() - start) * 1000.0
    }

    private func elapsedMsAsync(_ block: () async throws -> Void) async rethrows -> Double {
        let start = CACurrentMediaTime()
        try await block()
        return (CACurrentMediaTime() - start) * 1000.0
    }

    private func makeSyntheticTracks(count: Int) -> [Track] {
        (0..<count).map { i in
            Track(
                id: Int64(i + 1),
                stableId: "perf-track-\(i)",
                albumId: Int64((i / 12) + 1),
                artistId: Int64((i / 36) + 1),
                title: "Song Title \(i) Café Night Mix",
                trackNo: (i % 12) + 1,
                discNo: 1,
                durationMs: 180_000 + (i % 90) * 1000,
                sampleRate: 44_100,
                bitDepth: 16,
                channels: 2,
                path: "/Music/Artist \(i / 36)/Album \(i / 12)/\(i) Song.flac",
                fileSize: 30_000_000
            )
        }
    }

    // MARK: - 1. Library Search Signature & Filtering (5,000 tracks)

    func testPerfTrackSearchSignatureAndFilter5000Tracks() {
        let tracks = makeSyntheticTracks(count: 5_000)
        let index = TrackSearchIndex()

        let sigMs = elapsedMs {
            _ = TrackSearchIndex.signature(for: tracks)
        }
        let filterMs = elapsedMs {
            let results = index.filter(tracks, query: "cafe night 42")
            XCTAssertFalse(results.isEmpty)
        }
        let termsMs = elapsedMs {
            for i in 0..<2_000 {
                _ = LibrarySearch.matches(terms: ["cafe", "night"], in: "Song Title \(i) Café Night Mix", "Daft Punk")
            }
        }
        print(String(format: "⏱️ PERF Search5000: signature=%.2fms filterFallback=%.2fms matches2k=%.2fms", sigMs, filterMs, termsMs))
        XCTAssertLessThan(sigMs, 250, "TrackSearchIndex.signature(for: 5000) should stay under 250ms")
        XCTAssertLessThan(filterMs, 500, "Fallback filter over 5000 tracks should stay under 500ms")
    }

    // MARK: - 2. Excluded Track Lookups (5,000 lookups with 100 excluded entries)

    func testPerfExcludedTrackLookup5000TimesWith100Excluded() {
        let prefix = "perf_excl_\(UUID().uuidString)_"
        let excludedIds = (0..<100).map { "\(prefix)\($0)" }
        defer {
            for id in excludedIds {
                DeleteSettings.removeExcludedTrack(id)
            }
        }

        for id in excludedIds {
            DeleteSettings.addExcludedTrack(id, path: "/Documents/\(id).flac", modificationDate: 1_700_000_000)
        }

        var hits = 0
        let lookupMs = elapsedMs {
            for i in 0..<5_000 {
                let candidate = i < 100 ? excludedIds[i] : "not-excluded-\(i)"
                if DeleteSettings.isTrackExcluded(candidate) {
                    hits += 1
                }
            }
        }
        XCTAssertEqual(hits, 100)
        print(String(format: "⏱️ PERF ExcludedTrackLookup(5000x, 100 excluded): %.2fms", lookupMs))
        XCTAssertLessThan(lookupMs, 200, "5,000 excluded-track lookups during a library scan should stay under 200ms")
    }

    // MARK: - 3. Folder Playlist Filter (1,000 folder paths)

    @MainActor
    func testPerfShouldSkipFolderPlaylist1000Paths() throws {
        let indexer = LibraryIndexer.shared
        let docs = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        let paths = (0..<1_000).map { i in
            docs.appendingPathComponent("Albums/Artist \(i / 5)/Album \(i)").path
        }

        let skipMs = elapsedMs {
            for path in paths {
                XCTAssertFalse(indexer.shouldSkipFolderPlaylist(for: path))
            }
        }
        print(String(format: "⏱️ PERF shouldSkipFolderPlaylist(1000x): %.2fms", skipMs))
        XCTAssertLessThan(skipMs, 150, "1,000 folder skip checks should stay under 150ms")
    }

    // MARK: - 4. Enhanced LRC & TTML Parsing (500 word-synced lines each)

    func testPerfLyricsParsing500LinesLRCAndTTML() {
        let lrcLines = (0..<500).map { i -> String in
            let ts = String(format: "%02d:%02d", i / 60, i % 60)
            return "[\(ts).00]<\(ts).00>Word1 <\(ts).20>Word2 <\(ts).40>Word3 <\(ts).60>Word4<\(ts).80>"
        }.joined(separator: "\n")

        let ttmlBody = (0..<500).map { i -> String in
            let ts = String(format: "%02d:%02d", i / 60, i % 60)
            return #"<p begin="\#(ts).000" end="\#(ts).800"><span begin="\#(ts).000" end="\#(ts).200">Word1</span> <span begin="\#(ts).200" end="\#(ts).500">Word2</span> <span begin="\#(ts).500" end="\#(ts).800">Word3</span></p>"#
        }.joined(separator: "\n")
        let ttml = "<tt xmlns=\"http://www.w3.org/ns/ttml\"><body><div>\n\(ttmlBody)\n</div></body></tt>"

        var parsedLRCCount = 0
        let lrcMs = elapsedMs {
            parsedLRCCount = LyricsManager.parseSyncedLyrics(lrcLines).count
        }
        var parsedTTMLCount = 0
        let ttmlMs = elapsedMs {
            parsedTTMLCount = TTMLParser.parse(ttml).count
        }

        XCTAssertEqual(parsedLRCCount, 500)
        XCTAssertEqual(parsedTTMLCount, 500)
        print(String(format: "⏱️ PERF LyricsParse(500 lines): EnhancedLRC=%.2fms TTML=%.2fms", lrcMs, ttmlMs))
        XCTAssertLessThan(lrcMs, 200, "500-line Enhanced LRC parse should stay under 200ms")
        XCTAssertLessThan(ttmlMs, 250, "500-line TTML parse should stay under 250ms")
    }

    // MARK: - 5. LyricsMatchScorer (500 candidates)

    func testPerfLyricsMatchScorer500Candidates() {
        let candidates: [(title: String, artist: String, album: String, duration: Double)] = (0..<500).map { i in
            let title = i == 499 ? "Get Lucky (Radio Edit)" : "Completely Other Song \(i) (feat. Guest)"
            let artist = i == 499 ? "Daft Punk / Pharrell Williams" : "Artist Name \(i)"
            let album = "Random Access Memories \(i % 10)"
            let duration = i == 499 ? 248.0 : Double(200 + (i % 180))
            return (title: title, artist: artist, album: album, duration: duration)
        }

        var best = 0.0
        let scoreMs = elapsedMs {
            for c in candidates {
                let s = LyricsMatchScorer.matchScore(
                    candidateTitle: c.title,
                    candidateArtist: c.artist,
                    candidateAlbum: c.album,
                    candidateDuration: c.duration,
                    targetTitle: "Get Lucky",
                    targetArtist: "Daft Punk",
                    targetAlbum: "Random Access Memories",
                    targetDuration: 248
                )
                if s > best { best = s }
            }
        }
        XCTAssertGreaterThan(best, 0.7)
        print(String(format: "⏱️ PERF LyricsMatchScorer(500 candidates): %.2fms", scoreMs))
        XCTAssertLessThan(scoreMs, 200, "Scoring 500 lyrics candidates should stay under 200ms")
    }

    // MARK: - 6. M3U Parse + Index 5,000 Tracks + Match 1,000 Entries

    func testPerfM3UIndex5000TracksAndMatch1000Entries() {
        let library = (0..<5_000).map { i in
            M3ULibraryTrack(
                stableId: "m3u-\(i)",
                path: "/Music/Artist \(i / 25)/Album \(i / 10)/\(String(format: "%02d", (i % 10) + 1)) Song \(i).flac",
                title: "Song \(i)",
                artists: ["Artist \(i / 25)"],
                durationMs: 200_000 + (i % 60) * 1000
            )
        }

        let m3uLines = (0..<1_000).map { i -> String in
            let idx = i * 5
            let dur = 200 + (idx % 60)
            return "#EXTINF:\(dur),Artist \(idx / 25) - Song \(idx)\n/OtherDrive/Moved/\(idx) Song \(idx).flac"
        }
        let m3uText = "#EXTM3U\n#PLAYLIST:Huge Mix\n" + m3uLines.joined(separator: "\n")

        var parsed = M3UPlaylist(name: nil, entries: [])
        let parseMs = elapsedMs {
            parsed = M3UParser.parse(text: m3uText)
        }

        var index: M3ULibraryIndex!
        let buildIndexMs = elapsedMs {
            index = M3ULibraryIndex(tracks: library)
        }

        var matched = 0
        let matchMs = elapsedMs {
            for entry in parsed.entries {
                if index.match(entry, playlistDirectory: nil) != nil {
                    matched += 1
                }
            }
        }

        XCTAssertEqual(parsed.entries.count, 1_000)
        XCTAssertEqual(matched, 1_000)
        print(String(format: "⏱️ PERF M3U(5k lib, 1k entries): parse=%.2fms buildIndex=%.2fms match=%.2fms", parseMs, buildIndexMs, matchMs))
        XCTAssertLessThan(parseMs, 200)
        XCTAssertLessThan(buildIndexMs, 400)
        XCTAssertLessThan(matchMs, 300)
    }

    // MARK: - 7. Database Playlist Batch Replace & Read (1,000 tracks)

    func testPerfDatabaseReplaceAndReadPlaylist1000Tracks() throws {
        let db = DatabaseManager.shared
        let created = try db.createPlaylist(title: "Perf Playlist \(UUID().uuidString.prefix(6))")
        let playlistId = try XCTUnwrap(created.id)
        defer { try? db.deletePlaylist(playlistId: playlistId) }

        let ids = (0..<1_000).map { "perf-pl-track-\($0)" }
        let replaceMs = try elapsedMs {
            try db.replacePlaylistFromCloud(
                playlistId: playlistId,
                title: "Perf Playlist Updated",
                updatedAt: Int64(Date().timeIntervalSince1970) + 10,
                trackStableIds: ids
            )
        }
        var count = 0
        let readMs = try elapsedMs {
            count = try db.getPlaylistItems(playlistId: playlistId).count
        }

        XCTAssertEqual(count, 1_000)
        print(String(format: "⏱️ PERF DBPlaylist(1000 items): replace=%.2fms read=%.2fms", replaceMs, readMs))
        XCTAssertLessThan(replaceMs, 300)
        XCTAssertLessThan(readMs, 100)
    }

    // MARK: - 8. CacheManager Storage Measurement (500 files)

    func testPerfCacheManagerMeasure500Files() async throws {
        let fm = FileManager.default
        let docs = try XCTUnwrap(fm.urls(for: .documentDirectory, in: .userDomainMask).first)
        let testSubdir = docs.appendingPathComponent("ArtworkCache/PerfBench_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: testSubdir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: testSubdir) }

        let payload = Data(repeating: 0x11, count: 1024)
        for i in 0..<500 {
            try payload.write(to: testSubdir.appendingPathComponent("f_\(i).jpg"))
        }

        var total: Int64 = 0
        let measureMs = await elapsedMsAsync {
            let breakdown = await CacheManager.measureStorage()
            total = breakdown.artworkBytes
        }

        XCTAssertGreaterThanOrEqual(total, 500 * 1024)
        print(String(format: "⏱️ PERF CacheManager.measureStorage(500 files): %.2fms", measureMs))
        XCTAssertLessThan(measureMs, 500)
    }

    // MARK: - 9. DeleteSettings.load() (1,000 reads)

    func testPerfDeleteSettingsLoad1000Times() {
        let loadMs = elapsedMs {
            for _ in 0..<1_000 {
                _ = DeleteSettings.load()
            }
        }
        print(String(format: "⏱️ PERF DeleteSettings.load(1000x): %.2fms", loadMs))
        XCTAssertLessThan(loadMs, 200, "1,000 DeleteSettings.load() calls should stay under 200ms")
    }

    // MARK: - 10. Per-Device EQ Matching (1,000 route lookups across 50 devices)

    func testPerfPerDeviceEQMatching1000Lookups() {
        let now = Int64(Date().timeIntervalSince1970)
        let devices = (0..<50).map { i in
            EQAudioDevice(
                id: Int64(i + 1),
                deviceKey: EQAudioDevice.makeDeviceKey(matchScope: .specificDevice, portKind: .bluetoothA2DP, name: "Device \(i)"),
                name: "Device \(i)",
                portKind: .bluetoothA2DP,
                matchScope: .specificDevice,
                portUID: "uid-\(i)",
                isCustom: false,
                lastConnectedAt: now,
                createdAt: now,
                updatedAt: now
            )
        }
        let profiles = devices.map { d in
            EQDeviceProfile(id: d.id, deviceId: d.id!, isEnabled: true, eqEnabled: true, presetId: d.id, globalGain: -2, createdAt: now, updatedAt: now)
        }
        let output = ConnectedAudioOutput(uid: "uid-49", name: "Device 49", portKind: .bluetoothA2DP, rawPortType: AVAudioSession.Port.bluetoothA2DP.rawValue)

        var matchedId: Int64?
        let matchMs = elapsedMs {
            for _ in 0..<1_000 {
                matchedId = EQManager.matchDeviceAndProfile(for: output, devices: devices, profiles: profiles)?.0.id
            }
        }
        XCTAssertEqual(matchedId, 50)
        print(String(format: "⏱️ PERF PerDeviceEQMatch(1000x, 50 devices): %.2fms", matchMs))
        XCTAssertLessThan(matchMs, 200)
    }
}
