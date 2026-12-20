//
//  PlaylistAndICloudSyncTests.swift
//  CosmosMusicPlayerTests
//
//  Covers:
//  - Playlist updatedAt bumping on add/remove/reorder/rename (#121 & Playlist Management)
//  - DatabaseManager.replacePlaylistFromCloud adopting renames, removals, and reorders (#121)
//  - StateManager .icloud placeholder round-trip helpers & staleCloudCopy error (#121)
//

import XCTest
@testable import Cosmos_Music_Player

final class PlaylistAndICloudSyncTests: XCTestCase {

    private var createdPlaylistIds: [Int64] = []

    override func tearDown() {
        for id in createdPlaylistIds {
            try? DatabaseManager.shared.deletePlaylist(playlistId: id)
        }
        createdPlaylistIds.removeAll()
        super.tearDown()
    }

    // MARK: - Playlist Database Mutations & Cloud Replacement (#121)

    func testPlaylistMutationsAndCloudReplacement() throws {
        let db = DatabaseManager.shared
        let created = try db.createPlaylist(title: "UnitTest Playlist \(UUID().uuidString.prefix(6))")
        let playlistId = try XCTUnwrap(created.id)
        createdPlaylistIds.append(playlistId)

        // Add 3 tracks
        try db.addToPlaylist(playlistId: playlistId, trackStableId: "unit-track-a")
        try db.addToPlaylist(playlistId: playlistId, trackStableId: "unit-track-b")
        try db.addToPlaylist(playlistId: playlistId, trackStableId: "unit-track-c")

        let initialItems = try db.getPlaylistItems(playlistId: playlistId)
        XCTAssertEqual(initialItems.map(\.trackStableId), ["unit-track-a", "unit-track-b", "unit-track-c"])

        // Reorder: move track C (index 2) to index 0
        try db.reorderPlaylistItems(playlistId: playlistId, from: 2, to: 0)
        let reorderedItems = try db.getPlaylistItems(playlistId: playlistId)
        XCTAssertEqual(reorderedItems.map(\.trackStableId), ["unit-track-c", "unit-track-a", "unit-track-b"])

        // Remove track A
        try db.removeFromPlaylist(playlistId: playlistId, trackStableId: "unit-track-a")
        let afterRemove = try db.getPlaylistItems(playlistId: playlistId)
        XCTAssertEqual(afterRemove.map(\.trackStableId), ["unit-track-c", "unit-track-b"])

        // Rename playlist
        let renamedTitle = "Renamed UnitTest Playlist"
        try db.renamePlaylist(playlistId: playlistId, newTitle: renamedTitle)
        let fetchedAfterRename = try db.getAllPlaylists().first(where: { $0.id == playlistId })
        XCTAssertEqual(fetchedAfterRename?.title, renamedTitle)
        XCTAssertGreaterThanOrEqual(fetchedAfterRename?.updatedAt ?? 0, created.updatedAt)

        // Replace from cloud with newer timestamp, new title, removed track C, reordered tracks
        let newerCloudTimestamp = (fetchedAfterRename?.updatedAt ?? created.updatedAt) + 120
        try db.replacePlaylistFromCloud(
            playlistId: playlistId,
            title: "Cloud Edited Title",
            updatedAt: newerCloudTimestamp,
            trackStableIds: ["unit-track-b", "unit-track-d"]
        )

        let afterCloud = try db.getAllPlaylists().first(where: { $0.id == playlistId })
        XCTAssertEqual(afterCloud?.title, "Cloud Edited Title")
        XCTAssertEqual(afterCloud?.updatedAt, newerCloudTimestamp)

        let cloudItems = try db.getPlaylistItems(playlistId: playlistId)
        XCTAssertEqual(cloudItems.map(\.trackStableId), ["unit-track-b", "unit-track-d"])
        XCTAssertEqual(cloudItems.map(\.position), [0, 1])

        // Cloud replacement with duplicate IDs deduplicates while preserving order (#149 / PR #151)
        try db.replacePlaylistFromCloud(
            playlistId: playlistId,
            title: "Cloud Edited Title",
            updatedAt: newerCloudTimestamp + 10,
            trackStableIds: ["unit-track-d", "unit-track-b", "unit-track-d"]
        )
        let dedupedCloudItems = try db.getPlaylistItems(playlistId: playlistId)
        XCTAssertEqual(dedupedCloudItems.map(\.trackStableId), ["unit-track-d", "unit-track-b"])
        XCTAssertEqual(dedupedCloudItems.map(\.position), [0, 1])

        // Delete playlist removes it cleanly
        try db.deletePlaylist(playlistId: playlistId)
        createdPlaylistIds.removeAll { $0 == playlistId }
        XCTAssertNil(try db.getAllPlaylists().first(where: { $0.id == playlistId }))
    }

    // MARK: - StateManager .icloud Placeholder Helpers (#121)

    func testStateManagerICloudPlaceholderHelpers() {
        let state = StateManager.shared
        let folder = URL(fileURLWithPath: "/tmp/iCloudContainer/Documents")
        let normal = folder.appendingPathComponent("playlist-rock.json")
        let placeholder = state.placeholderURL(for: normal)

        XCTAssertEqual(placeholder.lastPathComponent, ".playlist-rock.json.icloud")
        XCTAssertEqual(state.unplaceholderURL(for: placeholder)?.path, normal.path)

        // Regular .json file is not a placeholder
        XCTAssertNil(state.unplaceholderURL(for: normal))
        // Dotfile without .icloud suffix is not a placeholder
        XCTAssertNil(state.unplaceholderURL(for: folder.appendingPathComponent(".DS_Store")))
    }

    func testStaleCloudCopyErrorIsDistinctFromDecodingError() {
        let err: Error = StateManagerError.staleCloudCopy
        XCTAssertFalse(err is DecodingError)
    }
}
