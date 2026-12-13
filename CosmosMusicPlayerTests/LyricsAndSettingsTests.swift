//
//  LyricsAndSettingsTests.swift
//  CosmosMusicPlayerTests
//
//  Covers:
//  - Default lyrics source priority order (Unison -> LyricsPlus -> Lrc.Red -> LRCLIB -> NetEase -> QQ -> KuGou)
//  - Custom saved lyrics source order preservation & forward compatibility
//  - LyricsMatchScorer, TTMLParser, LyricsPlus (KPOE) parser, LyricsTextUtilities
//  - DeleteSettings defaults (autoCreateFolderPlaylists = false, deleteFromLibraryOnly = true)
//  - ThemeStore.deleteFromLibraryOnly reactivity & localized strings
//

import XCTest
@testable import Cosmos_Music_Player

final class LyricsAndSettingsTests: XCTestCase {

    // MARK: - Lyrics Source Default Order

    func testDefaultLyricsSourceOrderMatchesRecommendedWordSyncedFirstOrder() {
        let expected: [OnlineLyricsSource] = [
            .unison,
            .lyricsPlus,
            .lrcRed,
            .lrclib,
            .netease,
            .qqMusic,
            .kugou
        ]
        XCTAssertEqual(OnlineLyricsSource.allCases, expected)
        XCTAssertEqual(LyricsSourcePreference.defaultPreferences.map(\.source), expected)
        XCTAssertTrue(LyricsSourcePreference.defaultPreferences.allSatisfy(\.isEnabled))
    }

    func testDeleteSettingsPreservesCustomLyricsOrderAndAppendsMissingSources() throws {
        // Simulate an older saved JSON with only two sources configured
        let json = """
        {
            "lyricsSources": [
                {"source": "lrclib", "isEnabled": true},
                {"source": "netease", "isEnabled": false}
            ]
        }
        """
        let decoded = try JSONDecoder().decode(DeleteSettings.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.lyricsSources.prefix(2).map(\.source), [.lrclib, .netease])
        XCTAssertEqual(decoded.lyricsSources[0].isEnabled, true)
        XCTAssertEqual(decoded.lyricsSources[1].isEnabled, false)
        // Missing sources from allCases are appended enabled
        XCTAssertEqual(decoded.lyricsSources.count, OnlineLyricsSource.allCases.count)
        XCTAssertEqual(Set(decoded.lyricsSources.map(\.source)), Set(OnlineLyricsSource.allCases))
    }

    func testDeleteSettingsFreshDefaults() {
        let fresh = DeleteSettings()
        XCTAssertFalse(fresh.autoCreateFolderPlaylists,
                       "Fresh installs should not auto-create folder playlists (#130)")
        XCTAssertTrue(fresh.deleteFromLibraryOnly,
                      "Remove from library only should be enabled by default")
    }

    // MARK: - ThemeStore deleteFromLibraryOnly Reactivity

    @MainActor
    func testThemeStoreReactsToRemoveFromLibraryOnlyToggle() async throws {
        let original = DeleteSettings.load()
        defer { original.save() }

        var modified = original
        modified.deleteFromLibraryOnly = false
        modified.save()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(ThemeStore.shared.deleteFromLibraryOnly)

        modified.deleteFromLibraryOnly = true
        modified.save()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(ThemeStore.shared.deleteFromLibraryOnly)
    }

    func testLocalizedRemoveFromLibraryAndStorageStringsResolve() {
        let values = [
            Localized.remove,
            Localized.removeFromLibrary,
            Localized.removeFromLibraryConfirmation("Bohemian Rhapsody"),
            Localized.removeFilesFromLibraryConfirmationMessage(1),
            Localized.removeFilesFromLibraryConfirmationMessage(3),
            Localized.storageAndCache,
            Localized.clearAllCaches,
            Localized.cacheSafetyFooter
        ]
        for value in values {
            XCTAssertFalse(value.isEmpty)
            XCTAssertFalse(value.contains("_from_library"), "Unresolved localization key: \(value)")
            XCTAssertFalse(value.contains("cache_safety"), "Unresolved localization key: \(value)")
        }
        XCTAssertTrue(Localized.removeFromLibraryConfirmation("Track X").contains("Track X"))
    }

    // MARK: - Lyrics Matching & Parsers

    func testLyricsMatchScorerFiltersMismatches() {
        let exact = LyricsMatchScorer.matchScore(
            candidateTitle: "Get Lucky (feat. Pharrell Williams)",
            candidateArtist: "Daft Punk",
            candidateAlbum: "Random Access Memories",
            candidateDuration: 369,
            targetTitle: "Get Lucky",
            targetArtist: "Daft Punk",
            targetAlbum: "Random Access Memories",
            targetDuration: 369
        )
        XCTAssertGreaterThanOrEqual(exact, LyricsMatchScorer.confidentMatchScore)

        let wrongArtist = LyricsMatchScorer.matchScore(
            candidateTitle: "Get Lucky",
            candidateArtist: "Completely Different Artist",
            candidateAlbum: nil,
            candidateDuration: 369,
            targetTitle: "Get Lucky",
            targetArtist: "Daft Punk",
            targetAlbum: nil,
            targetDuration: 369
        )
        XCTAssertEqual(wrongArtist, 0)

        let durationMismatch = LyricsMatchScorer.matchScore(
            candidateTitle: "Get Lucky",
            candidateArtist: "Daft Punk",
            candidateAlbum: nil,
            candidateDuration: 240,
            targetTitle: "Get Lucky",
            targetArtist: "Daft Punk",
            targetAlbum: nil,
            targetDuration: 369
        )
        XCTAssertEqual(durationMismatch, 0)

        XCTAssertTrue(LyricsMatchScorer.isSyncCompatible(201, 200))
        XCTAssertFalse(LyricsMatchScorer.isSyncCompatible(215, 200))
    }

    func testTTMLParserExtractsWordSyncedLinesAndIgnoresTranslations() {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
          <body>
            <div>
              <p begin="00:01.000" end="00:03.500">
                <span begin="00:01.000" end="00:01.800">Hello</span>
                <span begin="00:02.000" end="00:03.500">world</span>
                <span ttm:role="x-translation">Bonjour le monde</span>
              </p>
            </div>
          </body>
        </tt>
        """
        let lines = TTMLParser.parse(ttml)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].text, "Hello world")
        XCTAssertEqual(lines[0].timestamp ?? -1, 1.0, accuracy: 0.001)
        XCTAssertEqual(lines[0].words?.count, 3) // "Hello", "world", trailing end marker ""
        XCTAssertEqual(lines[0].words?.last?.text, "")
        XCTAssertEqual(lines[0].words?.last?.timestamp ?? -1, 3.5, accuracy: 0.001)
    }

    func testLyricsPlusKpoeParserHandlesSyllableAndStaticResponses() {
        let syncedJSON = """
        {
            "type": "Syllable",
            "lyrics": [
                {
                    "time": 1200,
                    "duration": 1800,
                    "text": "One more time",
                    "syllabus": [
                        {"time": 1200, "duration": 500, "text": "One "},
                        {"time": 1700, "duration": 600, "text": "more "},
                        {"time": 2300, "duration": 700, "text": "time"}
                    ]
                }
            ]
        }
        """
        let synced = OnlineLyricsProviders.parseKpoeResponse(Data(syncedJSON.utf8))
        XCTAssertEqual(synced?.source, .lyricsPlus)
        XCTAssertEqual(synced?.syncedLyrics.count, 1)
        XCTAssertEqual(synced?.syncedLyrics[0].words?.count, 4) // 3 syllables + end marker
        XCTAssertEqual(synced?.syncedLyrics[0].timestamp ?? -1, 1.2, accuracy: 0.001)

        let staticJSON = """
        {
            "type": "Static",
            "lyrics": [
                {"time": 0, "duration": 0, "text": "Plain line one"},
                {"time": 0, "duration": 0, "text": "Plain line two"}
            ]
        }
        """
        let plain = OnlineLyricsProviders.parseKpoeResponse(Data(staticJSON.utf8))
        XCTAssertNotNil(plain)
        XCTAssertTrue(plain?.syncedLyrics.isEmpty ?? false)
        XCTAssertEqual(plain?.plainLyrics, "Plain line one\nPlain line two")
    }

    func testLyricsTextUtilitiesHelpers() {
        XCTAssertEqual(LyricsTextUtilities.unescapeHTML("Rock &amp; Roll &apos;99"), "Rock & Roll '99")
        XCTAssertTrue(LyricsTextUtilities.isInstrumentalPlaceholder("[00:00.00]纯音乐，请欣赏"))
        XCTAssertFalse(LyricsTextUtilities.isInstrumentalPlaceholder("Regular song lyrics"))
        XCTAssertTrue(LyricsTextUtilities.hasFlatTimestamps([
            LyricsLine(timestamp: 0, text: "A"),
            LyricsLine(timestamp: 0, text: "B")
        ]))
        XCTAssertFalse(LyricsTextUtilities.hasFlatTimestamps([
            LyricsLine(timestamp: 0, text: "A"),
            LyricsLine(timestamp: 5, text: "B")
        ]))
    }
}
