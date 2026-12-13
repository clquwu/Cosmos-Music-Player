//
//  LibraryAndInboxTests.swift
//  CosmosMusicPlayerTests
//
//  Covers:
//  - "Open in Cosmos" Documents/Inbox -> Documents relocation & deduplication
//  - Unwanted folder playlist exclusion (#130)
//

import XCTest
@testable import Cosmos_Music_Player

final class LibraryAndInboxTests: XCTestCase {

    private var createdURLs: [URL] = []

    override func tearDown() {
        let fm = FileManager.default
        for url in createdURLs.reversed() {
            try? fm.removeItem(at: url)
        }
        createdURLs.removeAll()
        super.tearDown()
    }

    // MARK: - Documents/Inbox Relocation

    func testIsInsideAppDocuments() throws {
        let docs = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        XCTAssertTrue(LibraryIndexer.isInsideAppDocuments(docs.appendingPathComponent("song.flac")))
        XCTAssertTrue(LibraryIndexer.isInsideAppDocuments(docs.appendingPathComponent("Inbox/song.flac")))
        XCTAssertFalse(LibraryIndexer.isInsideAppDocuments(FileManager.default.temporaryDirectory.appendingPathComponent("song.flac")))
    }

    func testRelocateInboxAudioFileMovesToVisibleDocuments() throws {
        let fm = FileManager.default
        let docs = try XCTUnwrap(fm.urls(for: .documentDirectory, in: .userDomainMask).first)
        let inbox = docs.appendingPathComponent("Inbox", isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)

        let uniqueName = "CosmosUnitTest_\(UUID().uuidString).flac"
        let inboxFile = inbox.appendingPathComponent(uniqueName)
        let expectedDest = docs.appendingPathComponent(uniqueName)
        createdURLs.append(inboxFile)
        createdURLs.append(expectedDest)

        let payload = Data("fake-flac-bytes".utf8)
        try payload.write(to: inboxFile)

        let resultURL = LibraryIndexer.relocateInboxAudioFileIfNeeded(inboxFile)
        XCTAssertEqual(
            DatabaseManager.canonicalPath(resultURL.path),
            DatabaseManager.canonicalPath(expectedDest.path)
        )
        XCTAssertTrue(fm.fileExists(atPath: expectedDest.path), "Relocated file should exist in Documents/")
        XCTAssertFalse(fm.fileExists(atPath: inboxFile.path), "Original Inbox copy should be moved out of Inbox/")
    }

    func testRelocateInboxAudioFileDeduplicatesSameSizeAndSuffixesDifferentSize() throws {
        let fm = FileManager.default
        let docs = try XCTUnwrap(fm.urls(for: .documentDirectory, in: .userDomainMask).first)
        let inbox = docs.appendingPathComponent("Inbox", isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)

        let stem = "CosmosUnitDup_\(UUID().uuidString)"
        let filename = "\(stem).mp3"
        let existingDest = docs.appendingPathComponent(filename)
        let suffixedDest = docs.appendingPathComponent("\(stem) 2.mp3")
        let inboxFile = inbox.appendingPathComponent(filename)
        createdURLs.append(contentsOf: [inboxFile, existingDest, suffixedDest])

        // 1. Same-size duplicate should deduplicate to the existing Documents/ file
        try Data("1234567890".utf8).write(to: existingDest)
        try Data("abcdefghij".utf8).write(to: inboxFile)

        let dedupResult = LibraryIndexer.relocateInboxAudioFileIfNeeded(inboxFile)
        XCTAssertEqual(
            DatabaseManager.canonicalPath(dedupResult.path),
            DatabaseManager.canonicalPath(existingDest.path)
        )
        XCTAssertFalse(fm.fileExists(atPath: inboxFile.path), "Duplicate Inbox copy should be removed")
        XCTAssertFalse(fm.fileExists(atPath: suffixedDest.path), "Same-size duplicate should not create a ' 2' file")

        // 2. Different-size collision should move to "Name 2.mp3" without clobbering existing file
        try Data("much-longer-different-audio-file".utf8).write(to: inboxFile)
        let suffixResult = LibraryIndexer.relocateInboxAudioFileIfNeeded(inboxFile)
        XCTAssertEqual(
            DatabaseManager.canonicalPath(suffixResult.path),
            DatabaseManager.canonicalPath(suffixedDest.path)
        )
        XCTAssertTrue(fm.fileExists(atPath: suffixedDest.path))
        XCTAssertEqual(try Data(contentsOf: existingDest), Data("1234567890".utf8))
    }

    func testRelocateLeavesFilesOutsideInboxUntouched() throws {
        let fm = FileManager.default
        let docs = try XCTUnwrap(fm.urls(for: .documentDirectory, in: .userDomainMask).first)
        let file = docs.appendingPathComponent("CosmosUnitDirect_\(UUID().uuidString).wav")
        createdURLs.append(file)
        try Data("wav".utf8).write(to: file)

        let result = LibraryIndexer.relocateInboxAudioFileIfNeeded(file)
        XCTAssertEqual(result.path, file.path)
        XCTAssertTrue(fm.fileExists(atPath: file.path))
    }

    // MARK: - Folder Playlist Skipping (#130)

    @MainActor
    func testShouldSkipFolderPlaylistExcludesRootAndSystemFolders() throws {
        let indexer = LibraryIndexer.shared
        let docs = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)

        XCTAssertTrue(indexer.shouldSkipFolderPlaylist(for: docs.path),
                      "Documents root must not become a folder playlist")
        XCTAssertTrue(indexer.shouldSkipFolderPlaylist(for: docs.appendingPathComponent("Inbox").path),
                      "Documents/Inbox must not become a folder playlist")
        XCTAssertTrue(indexer.shouldSkipFolderPlaylist(for: "/private/var/mobile/Containers/Shared/File Provider Storage/1234"),
                      "File Provider Storage paths must be skipped")
        XCTAssertTrue(indexer.shouldSkipFolderPlaylist(for: FileManager.default.temporaryDirectory.path),
                      "tmp directory must be skipped")

        let validAlbumFolder = docs.appendingPathComponent("Albums/Daft Punk").path
        XCTAssertFalse(indexer.shouldSkipFolderPlaylist(for: validAlbumFolder),
                       "Legitimate user subfolders should remain eligible for folder playlists")
    }
}
