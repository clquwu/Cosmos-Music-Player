//
//  LyricsParsingAndStorageTests.swift
//  CosmosMusicPlayerTests
//
//  Covers:
//  - LRC parsing (standard, 3-digit ms, multi-timestamp repeats, Enhanced LRC A2 word timings)
//  - [offset:N] tag handling (positive & negative offsets, zero clamping)
//  - LyricsManager userOffset persistence & reset
//

import XCTest
@testable import Cosmos_Music_Player

final class LyricsParsingAndStorageTests: XCTestCase {

    func testParseSyncedLyricsHandlesStandardAndThreeDigitTimestamps() {
        let lrc = """
        [ar:Daft Punk]
        [ti:Digital Love]
        [00:05.50]Last night I had a dream about you
        [00:10.250]In this dream I'm dancing right beside you
        """
        let lines = LyricsManager.parseSyncedLyrics(lrc)
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0].timestamp ?? -1, 5.50, accuracy: 0.001)
        XCTAssertEqual(lines[0].text, "Last night I had a dream about you")
        XCTAssertEqual(lines[1].timestamp ?? -1, 10.25, accuracy: 0.001)
        XCTAssertEqual(lines[1].text, "In this dream I'm dancing right beside you")
    }

    func testParseSyncedLyricsExpandsMultiTimestampAndSortsChronologically() {
        let lrc = """
        [00:10.00][01:05.50]Chorus line
        [00:25.00]Verse line
        """
        let lines = LyricsManager.parseSyncedLyrics(lrc)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines.map(\.text), ["Chorus line", "Verse line", "Chorus line"])
        XCTAssertEqual(lines[0].timestamp ?? -1, 10.0, accuracy: 0.001)
        XCTAssertEqual(lines[1].timestamp ?? -1, 25.0, accuracy: 0.001)
        XCTAssertEqual(lines[2].timestamp ?? -1, 65.5, accuracy: 0.001)
    }

    func testParseSyncedLyricsParsesEnhancedA2WordTimingsAndShiftsRepeats() {
        let lrc = """
        [00:10.00][00:30.00]<00:10.00>Harder <00:10.50>Better <00:11.00>Faster <00:11.50>Stronger<00:12.00>
        """
        let lines = LyricsManager.parseSyncedLyrics(lrc)
        XCTAssertEqual(lines.count, 2)

        XCTAssertEqual(lines[0].text, "Harder Better Faster Stronger")
        XCTAssertEqual(lines[0].words?.count, 5)
        XCTAssertEqual(lines[0].words?[0].timestamp ?? -1, 10.0, accuracy: 0.001)
        XCTAssertEqual(lines[0].words?[1].timestamp ?? -1, 10.5, accuracy: 0.001)
        XCTAssertEqual(lines[0].words?.last?.text, "")
        XCTAssertEqual(lines[0].words?.last?.timestamp ?? -1, 12.0, accuracy: 0.001)

        // Second occurrence shifted by +20s
        XCTAssertEqual(lines[1].timestamp ?? -1, 30.0, accuracy: 0.001)
        XCTAssertEqual(lines[1].words?[0].timestamp ?? -1, 30.0, accuracy: 0.001)
        XCTAssertEqual(lines[1].words?[1].timestamp ?? -1, 30.5, accuracy: 0.001)
        XCTAssertEqual(lines[1].words?.last?.timestamp ?? -1, 32.0, accuracy: 0.001)
    }

    func testParseSyncedLyricsAppliesFileOffsetAndClampsAtZero() {
        // Positive offset (+500 ms) shows lyrics 0.5s earlier per LRC spec
        let positiveOffsetLRC = """
        [offset:500]
        [00:00.20]Early line
        [00:10.00]Later line
        """
        let earlier = LyricsManager.parseSyncedLyrics(positiveOffsetLRC)
        XCTAssertEqual(earlier.count, 2)
        XCTAssertEqual(earlier[0].timestamp ?? -1, 0.0, accuracy: 0.001, "Offset must clamp at 0")
        XCTAssertEqual(earlier[1].timestamp ?? -1, 9.5, accuracy: 0.001)

        // Negative offset (-750 ms) shows lyrics 0.75s later
        let negativeOffsetLRC = """
        [offset:-750]
        [00:10.00]Delayed line
        """
        let later = LyricsManager.parseSyncedLyrics(negativeOffsetLRC)
        XCTAssertEqual(later.count, 1)
        XCTAssertEqual(later[0].timestamp ?? -1, 10.75, accuracy: 0.001)
    }

    func testLyricsUserOffsetPersistsToDiskAndResetsAtZero() async throws {
        let fm = FileManager.default
        let docs = try XCTUnwrap(fm.urls(for: .documentDirectory, in: .userDomainMask).first)
        let lyricsDir = docs.appendingPathComponent("lyrics-cache", isDirectory: true)
        try fm.createDirectory(at: lyricsDir, withIntermediateDirectories: true)

        let stableId = "unittest_lyrics_offset_\(UUID().uuidString)"
        let fileURL = lyricsDir.appendingPathComponent("\(stableId).json")
        defer { try? fm.removeItem(at: fileURL) }

        let initial = Lyrics(
            plainLyrics: "Hello",
            syncedLyrics: [LyricsLine(timestamp: 1.0, text: "Hello")],
            isInstrumental: false,
            source: .lrclib,
            userOffset: nil
        )
        try JSONEncoder().encode(initial).write(to: fileURL)

        let manager = LyricsManager.shared
        await manager.setUserOffset(0.75, for: stableId)
        let savedOffset = await manager.userOffset(for: stableId)
        XCTAssertEqual(savedOffset ?? -1, 0.75, accuracy: 0.001)

        // Verify persisted on disk
        let decoded = try JSONDecoder().decode(Lyrics.self, from: Data(contentsOf: fileURL))
        XCTAssertEqual(decoded.userOffset ?? -1, 0.75, accuracy: 0.001)

        // Setting near-zero clears userOffset back to nil
        await manager.setUserOffset(0.0, for: stableId)
        let clearedOffset = await manager.userOffset(for: stableId)
        XCTAssertNil(clearedOffset)
    }
}
