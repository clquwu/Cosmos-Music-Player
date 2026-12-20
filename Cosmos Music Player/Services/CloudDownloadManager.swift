//
//  CloudDownloadManager.swift
//  Cosmos Music Player
//
//  Manages downloading and monitoring iCloud Drive files
//

import Foundation
import Combine

@MainActor
class CloudDownloadManager: NSObject, ObservableObject {
    static let shared = CloudDownloadManager()

    @Published var downloadProgress: [URL: Double] = [:]
    @Published var downloadingFiles: Set<URL> = []

    /// Caps how many background/scan-triggered iCloud downloads are kicked off
    /// at once. Firing `startDownloadingUbiquitousItem` for hundreds of songs
    /// simultaneously overwhelms `bird`/`cloudd`, triggers continuous
    /// `NSMetadataQuery` storms, and drives memory pressure / watchdog kills.
    /// Priority waits (explicit playback or artwork retries with timeout > 0)
    /// bypass this queue so tapping a song starts immediately.
    private static let maxConcurrentBackgroundDownloads = 4

    /// Canonical path -> tracked URL so NSMetadataQuery results (which may
    /// carry or omit `/private`) always match tracked entries.
    private var activeCanonicalToURL: [String: URL] = [:]

    /// Background download requests waiting for an active slot.
    private var pendingDownloadQueue: [(url: URL, bypassAppICloudGate: Bool)] = []
    private var pendingDownloadCanonicalPaths: Set<String> = []

    /// Single shared periodic monitor checking all active downloads off the
    /// main actor, replacing the previous 1-detached-task-per-file design.
    private var fallbackMonitorTask: Task<Void, Never>?
    private var fallbackProgressState: [URL: (marker: DownloadProgressMarker, lastProgressAt: Date)] = [:]

    private nonisolated(unsafe) var progressQuery: NSMetadataQuery?
    private var isQueryRunning = false
    private var isProcessingQueryUpdate = false
    private var hasPendingQueryUpdate = false

    // Track if we've detected systematic iCloud failures
    private var hasDetectedSystematicFailure = false
    private var consecutiveFailures = 0
    private var lastFailureTime: Date?
    private let maxConsecutiveFailures = 3
    private let failureResetTime: TimeInterval = 300 // 5 minutes
    private var notificationObservers: [NSObjectProtocol] = []

    static let downloadDidCompleteNotification = NSNotification.Name("CloudDownloadDidComplete")

    override init() {
        super.init()
        setupProgressQuery()

        // Listen for authentication status changes (block-based so non-main
        // notifications never trip @MainActor ObjC selector assertions)
        let authObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("iCloudAuthStatusChanged"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.updateQueryForAuthStatus()
            }
        }
        notificationObservers.append(authObserver)
    }

    @MainActor
    private func updateQueryForAuthStatus() async {
        guard let query = progressQuery else { return }

        if AppCoordinator.shared.iCloudStatus == .authenticationRequired || !AppCoordinator.shared.isiCloudAvailable || hasDetectedSystematicFailure {
            // Stop query and clear all downloads when authentication fails
            if isQueryRunning {
                query.stop()
                isQueryRunning = false
                print("🛑 Stopped NSMetadataQuery due to authentication issues or systematic failures")
            }

            // Clear all ongoing and queued downloads
            downloadingFiles.removeAll()
            downloadProgress.removeAll()
            activeCanonicalToURL.removeAll()
            pendingDownloadQueue.removeAll()
            pendingDownloadCanonicalPaths.removeAll()
            fallbackProgressState.removeAll()
            fallbackMonitorTask?.cancel()
            fallbackMonitorTask = nil
        } else if AppCoordinator.shared.iCloudStatus == .available && !hasDetectedSystematicFailure {
            // Only resume monitoring if downloads are actually in flight -
            // restoring auth is not by itself a reason to start watching the
            // whole container again.
            startProgressQueryIfNeeded()
            ensureFallbackMonitorRunning()
        }
    }

    @MainActor
    func detectSystematicFailure() {
        // Reset failure count if enough time has passed since last failure
        if let lastFailure = lastFailureTime, Date().timeIntervalSince(lastFailure) > failureResetTime {
            consecutiveFailures = 0
            print("🔄 Resetting failure count after \(Int(failureResetTime/60)) minutes")
        }

        consecutiveFailures += 1
        lastFailureTime = Date()

        print("⚠️ iCloud failure detected (\(consecutiveFailures)/\(maxConsecutiveFailures))")

        if consecutiveFailures >= maxConsecutiveFailures && !hasDetectedSystematicFailure {
            hasDetectedSystematicFailure = true
            print("🚨 Systematic iCloud failure detected after \(maxConsecutiveFailures) consecutive failures - switching to offline mode")
            AppCoordinator.shared.handleiCloudAuthenticationError()
            Task {
                await updateQueryForAuthStatus()
            }
        }
    }

    @MainActor
    func resetFailureCount() {
        if consecutiveFailures > 0 {
            consecutiveFailures = 0
            lastFailureTime = nil
            print("✅ Reset iCloud failure count - successful operation detected")
        }
    }

    @MainActor
    func attemptRecovery() {
        print("🔄 Attempting recovery from offline mode...")
        hasDetectedSystematicFailure = false
        consecutiveFailures = 0
        lastFailureTime = nil

        // Restart the metadata query if needed
        Task {
            await updateQueryForAuthStatus()
        }
    }

    // Public method to allow other parts of the app to report iCloud failures
    static func reportiCloudFailure(error: Error) {
        if let nsError = error as NSError? {
            if nsError.domain == NSPOSIXErrorDomain && nsError.code == 60 {
                print("🚨 External timeout error reported - triggering systematic failure detection")
                Task { @MainActor in
                    CloudDownloadManager.shared.detectSystematicFailure()
                }
            } else if nsError.domain == NSPOSIXErrorDomain && nsError.code == 81 {
                print("🚨 External authentication error reported - triggering systematic failure detection")
                Task { @MainActor in
                    CloudDownloadManager.shared.detectSystematicFailure()
                }
            }
        }
    }

    private func setupProgressQuery() {
        progressQuery = NSMetadataQuery()
        progressQuery?.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        progressQuery?.notificationBatchingInterval = 1.0

        // Support all audio formats for progress monitoring
        let formats = ["*.flac", "*.mp3", "*.wav", "*.m4a", "*.aac", "*.opus", "*.ogg", "*.oga", "*.dsf", "*.dff"]
        // LIKE[c]: without the [c] modifier the match is case-sensitive, so a
        // file named TRACK.FLAC never matched "*.flac" and its download
        // progress was never reported.
        let formatPredicates = formats.map { format in
            NSPredicate(format: "%K LIKE[c] %@", NSMetadataItemFSNameKey, format)
        }
        progressQuery?.predicate = NSCompoundPredicate(orPredicateWithSubpredicates: formatPredicates)

        // Add block-based notification observers so off-main delivery never
        // crashes @MainActor selector thunks.
        let updateObserver = NotificationCenter.default.addObserver(
            forName: .NSMetadataQueryDidUpdate,
            object: progressQuery,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleQueryUpdateProcessing()
            }
        }
        let finishObserver = NotificationCenter.default.addObserver(
            forName: .NSMetadataQueryDidFinishGathering,
            object: progressQuery,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleQueryUpdateProcessing()
            }
        }
        notificationObservers.append(contentsOf: [updateObserver, finishObserver])

        // Deliberately NOT started here. Started on demand by
        // startProgressQueryIfNeeded() and torn down once idle.
    }

    /// Begin monitoring download progress. Safe to call repeatedly; does
    /// nothing unless a download is actually in flight.
    private func startProgressQueryIfNeeded() {
        guard !isQueryRunning, !downloadingFiles.isEmpty, let query = progressQuery else { return }
        guard AppCoordinator.shared.iCloudStatus != .authenticationRequired,
              AppCoordinator.shared.isiCloudAvailable,
              !hasDetectedSystematicFailure else { return }

        query.start()
        isQueryRunning = true
        print("▶️ Started NSMetadataQuery to track \(downloadingFiles.count) download(s)")
    }

    /// Stop monitoring once nothing is being downloaded or queued, so idle
    /// iCloud activity no longer wakes the app.
    private func stopProgressQueryIfIdle() {
        guard downloadingFiles.isEmpty && pendingDownloadQueue.isEmpty else { return }
        if isQueryRunning, let query = progressQuery {
            query.stop()
            isQueryRunning = false
            print("🛑 Stopped NSMetadataQuery - no downloads in flight")
        }
        fallbackMonitorTask?.cancel()
        fallbackMonitorTask = nil
    }

    private func scheduleQueryUpdateProcessing() {
        hasPendingQueryUpdate = true
        guard !isProcessingQueryUpdate else { return }
        isProcessingQueryUpdate = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isProcessingQueryUpdate = false }

            while self.hasPendingQueryUpdate {
                self.hasPendingQueryUpdate = false
                self.processQueryUpdate()
                // Yield briefly so rapid back-to-back iCloud notifications
                // coalesce into one snapshot pass.
                if self.hasPendingQueryUpdate {
                    await Task.yield()
                }
            }
        }
    }

    private func processQueryUpdate() {
        if AppCoordinator.shared.iCloudStatus == .authenticationRequired || !AppCoordinator.shared.isiCloudAvailable || hasDetectedSystematicFailure {
            return
        }

        guard let query = progressQuery else { return }

        guard !downloadingFiles.isEmpty else {
            stopProgressQueryIfIdle()
            return
        }

        var completedURLs: [URL] = []
        var progressUpdates: [URL: Double] = [:]

        query.disableUpdates()
        do {
            defer { query.enableUpdates() }

            let count = query.resultCount
            for i in 0..<count {
                guard let item = query.result(at: i) as? NSMetadataItem,
                      let itemURL = item.value(forAttribute: NSMetadataItemURLKey) as? URL else {
                    continue
                }

                let canonical = DatabaseManager.canonicalPath(itemURL.path)
                guard let trackedURL = activeCanonicalToURL[canonical] else {
                    continue
                }

                // NSMetadataItem returns String constants for downloading
                // status (not URLUbiquitousItemDownloadingStatus).
                if let status = item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String {
                    switch status {
                    case NSMetadataUbiquitousItemDownloadingStatusCurrent,
                         NSMetadataUbiquitousItemDownloadingStatusDownloaded:
                        completedURLs.append(trackedURL)

                    case NSMetadataUbiquitousItemDownloadingStatusNotDownloaded:
                        if let progress = item.value(forAttribute: NSMetadataUbiquitousItemPercentDownloadedKey) as? NSNumber {
                            let normalized = min(max(progress.doubleValue / 100.0, 0), 1)
                            progressUpdates[trackedURL] = normalized
                        }

                    default:
                        break
                    }
                }
            }
        }

        // Batch @Published updates once per pass to avoid per-item SwiftUI storms.
        if !progressUpdates.isEmpty {
            var updated = downloadProgress
            var changed = false
            for (url, value) in progressUpdates {
                let current = updated[url] ?? 0
                if value > current && (value - current >= 0.01 || value >= 1.0) {
                    updated[url] = value
                    changed = true
                }
            }
            if changed {
                downloadProgress = updated
            }
        }

        for url in completedURLs {
            finishTrackingDownload(url)
            print("✅ Download complete via NSMetadataQuery: \(url.lastPathComponent)")
        }

        stopProgressQueryIfIdle()
    }

    /// True when the bytes are actually present, not just a placeholder.
    private func isLocallyAvailable(_ url: URL) -> Bool {
        Self.isLocallyResident(url)
    }

    /// The residency test, off the main actor.
    ///
    /// `isLocallyAvailable` is the main-actor entry point; callers that only
    /// need the answer - the gapless preload paths, the stall monitors - must
    /// use this one instead, because every check here is synchronous file I/O.
    nonisolated static func isLocallyResident(_ url: URL) -> Bool {
        guard FileManager.default.isReadableFile(atPath: url.path) else { return false }
        let values = try? url.resourceValues(forKeys: [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey
        ])
        guard values?.isUbiquitousItem == true else { return true }
        guard let status = values?.ubiquitousItemDownloadingStatus else { return false }
        return status == .current || status == .downloaded
    }

    /// A monotonically-increasing witness that a download is genuinely moving.
    struct DownloadProgressMarker: Equatable, Sendable {
        var percent: Double = 0
        var residentBytes: Int64 = 0

        func advanced(over previous: DownloadProgressMarker) -> Bool {
            percent > previous.percent || residentBytes > previous.residentBytes
        }
    }

    nonisolated static func residentByteCount(of url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey
        ])
        if let total = values?.totalFileAllocatedSize { return Int64(total) }
        if let allocated = values?.fileAllocatedSize { return Int64(allocated) }
        return 0
    }

    /// Builds a marker off the main actor. `percent` is passed in because it
    /// lives in main-actor state; the byte count is the part that touches disk.
    nonisolated static func progressMarker(
        percent: Double,
        for url: URL
    ) -> DownloadProgressMarker {
        DownloadProgressMarker(percent: percent, residentBytes: residentByteCount(of: url))
    }

    private struct FileCloudInspection: Sendable {
        let exists: Bool
        let isReadable: Bool
        let isUbiquitous: Bool
        let status: URLUbiquitousItemDownloadingStatus?
        let statusError: NSError?
        /// The actual URL to pass to `startDownloadingUbiquitousItem(at:)`
        /// (either `url` itself or its `.filename.icloud` placeholder stub).
        let downloadTargetURL: URL

        var isLocallyResident: Bool {
            guard exists, isReadable else { return false }
            guard isUbiquitous else { return true }
            return status == .current || status == .downloaded
        }
    }

    private nonisolated static func placeholderURL(for url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    private nonisolated static func inspectFileState(_ url: URL) -> FileCloudInspection {
        let fm = FileManager.default
        let exists = fm.fileExists(atPath: url.path)
        if !exists {
            // An evicted iCloud file exists on disk as `.filename.icloud`
            // rather than `filename`. Recognize the stub so downloads start
            // cleanly instead of failing with `.fileNotFound` (issue #145).
            let stub = placeholderURL(for: url)
            if fm.fileExists(atPath: stub.path) {
                return FileCloudInspection(
                    exists: true,
                    isReadable: false,
                    isUbiquitous: true,
                    status: .notDownloaded,
                    statusError: nil,
                    downloadTargetURL: stub
                )
            }
            return FileCloudInspection(
                exists: false,
                isReadable: false,
                isUbiquitous: false,
                status: nil,
                statusError: nil,
                downloadTargetURL: url
            )
        }
        let isReadable = fm.isReadableFile(atPath: url.path)
        do {
            let values = try url.resourceValues(forKeys: [
                .isUbiquitousItemKey,
                .ubiquitousItemDownloadingStatusKey
            ])
            let isUbiquitous = values.isUbiquitousItem ?? false
            return FileCloudInspection(
                exists: true,
                isReadable: isReadable,
                isUbiquitous: isUbiquitous,
                status: values.ubiquitousItemDownloadingStatus,
                statusError: nil,
                downloadTargetURL: url
            )
        } catch {
            return FileCloudInspection(
                exists: true,
                isReadable: isReadable,
                isUbiquitous: url.path.contains("/Mobile Documents/"),
                status: nil,
                statusError: error as NSError,
                downloadTargetURL: url
            )
        }
    }

    private func finishTrackingDownload(_ url: URL) {
        let canonical = DatabaseManager.canonicalPath(url.path)
        let tracked = activeCanonicalToURL.removeValue(forKey: canonical) ?? url
        let wasTracked = downloadingFiles.contains(tracked) || downloadProgress[tracked] != nil
        if wasTracked {
            downloadProgress[tracked] = 1.0
        }
        downloadingFiles.remove(tracked)
        fallbackProgressState.removeValue(forKey: tracked)
        removeFromPendingQueue(canonicalPath: canonical)

        drainPendingDownloadQueue()
        stopProgressQueryIfIdle()

        if wasTracked {
            NotificationCenter.default.post(
                name: Self.downloadDidCompleteNotification,
                object: nil,
                userInfo: ["url": tracked]
            )
        }
    }

    /// Forgets a download that is not going to land.
    private func stopTrackingDownload(_ url: URL, reason: String) {
        let canonical = DatabaseManager.canonicalPath(url.path)
        let tracked = activeCanonicalToURL.removeValue(forKey: canonical) ?? url
        let removedPending = removeFromPendingQueue(canonicalPath: canonical)
        let wasTracked = downloadingFiles.contains(tracked)
            || downloadProgress[tracked] != nil
            || fallbackProgressState[tracked] != nil
            || removedPending
        guard wasTracked else { return }

        downloadingFiles.remove(tracked)
        downloadProgress.removeValue(forKey: tracked)
        fallbackProgressState.removeValue(forKey: tracked)

        drainPendingDownloadQueue()
        stopProgressQueryIfIdle()
        print("⏹️ Stopped tracking download (\(reason)): \(tracked.lastPathComponent)")
    }

    @discardableResult
    private func removeFromPendingQueue(canonicalPath: String) -> Bool {
        guard pendingDownloadCanonicalPaths.remove(canonicalPath) != nil else { return false }
        pendingDownloadQueue.removeAll { DatabaseManager.canonicalPath($0.url.path) == canonicalPath }
        return true
    }

    /// Reads a ubiquitous item's residency without touching the main actor.
    private nonisolated static func downloadingStatus(
        of url: URL
    ) throws -> URLUbiquitousItemDownloadingStatus? {
        try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
            .ubiquitousItemDownloadingStatus
    }

    /// Waits, bounded, for an in-flight download to land. Residency checks run
    /// off the main actor so polling never stalls the UI thread.
    private func waitForDownload(_ url: URL, timeout: TimeInterval) async throws -> Bool {
        guard timeout > 0 else {
            return await Task.detached(priority: .utility) {
                CloudDownloadManager.isLocallyResident(url)
            }.value
        }

        let canonical = DatabaseManager.canonicalPath(url.path)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            let resident = await Task.detached(priority: .utility) {
                CloudDownloadManager.isLocallyResident(url)
            }.value
            if resident { return true }
            if activeCanonicalToURL[canonical] == nil && !pendingDownloadCanonicalPaths.contains(canonical) {
                return await Task.detached(priority: .utility) {
                    CloudDownloadManager.isLocallyResident(url)
                }.value
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        return await Task.detached(priority: .utility) {
            CloudDownloadManager.isLocallyResident(url)
        }.value
    }

    private func requestDownloadAndWait(
        _ url: URL,
        timeout: TimeInterval,
        bypassAppICloudGate: Bool = false
    ) async throws {
        if timeout > 0 {
            await startDownloadNow(url, bypassAppICloudGate: bypassAppICloudGate)
        } else {
            await enqueueOrStartBackgroundDownload(url, bypassAppICloudGate: bypassAppICloudGate)
            throw CloudDownloadError.downloadPending
        }

        if try await waitForDownload(url, timeout: timeout) {
            print("✅ Download completed: \(url.lastPathComponent)")
            finishTrackingDownload(url)
            resetFailureCount()
            return
        }

        print("⏳ File is still downloading: \(url.lastPathComponent)")
        throw CloudDownloadError.downloadPending
    }

    /// Enqueues a background iCloud download (used by linked folders as well as
    /// the app container scanner) respecting the global concurrency limit.
    func requestBackgroundDownload(_ url: URL, bypassAppICloudGate: Bool = false) async {
        await enqueueOrStartBackgroundDownload(url, bypassAppICloudGate: bypassAppICloudGate)
    }

    /// - Parameter downloadTimeout: how long to wait for a cloud-only file.
    ///   Pass 0 to request the download without blocking - the library scanner
    ///   does that so a first run over an un-fetched library queues downloads
    ///   bounded by `maxConcurrentBackgroundDownloads` without serialising.
    func ensureLocal(_ url: URL, downloadTimeout: TimeInterval = 20) async throws {
        let inspection = await Task.detached(priority: .utility) {
            CloudDownloadManager.inspectFileState(url)
        }.value

        guard inspection.exists else {
            throw CloudDownloadError.fileNotFound
        }

        // Early check for iCloud authentication issues or systematic failures.
        // Linked iCloud Drive folders remain downloadable via their own
        // security scope even when Cosmos's own iCloud container is off.
        let isInLinkedFolder = LinkedFolderStore.shared.folder(containing: url.path) != nil
        if !isInLinkedFolder && (AppCoordinator.shared.iCloudStatus == .authenticationRequired || !AppCoordinator.shared.isiCloudAvailable || hasDetectedSystematicFailure) {
            if inspection.isUbiquitous, !inspection.isLocallyResident {
                throw CloudDownloadError.downloadPending
            }
            guard inspection.isUbiquitous || inspection.isReadable else {
                throw CloudDownloadError.fileNotFound
            }
            return
        }

        if inspection.isUbiquitous {
            if let nsError = inspection.statusError {
                if nsError.domain == NSPOSIXErrorDomain && nsError.code == 81 {
                    throw CloudDownloadError.authenticationRequired
                } else if nsError.domain == NSCocoaErrorDomain && (nsError.code == 256 || nsError.code == 257) {
                    throw CloudDownloadError.accessDenied
                }
                try await requestDownloadAndWait(url, timeout: downloadTimeout, bypassAppICloudGate: isInLinkedFolder)
                return
            }

            switch inspection.status {
            case .downloaded, .current:
                finishTrackingDownload(url)
                resetFailureCount()
                return
            case .notDownloaded, .none, _:
                try await requestDownloadAndWait(url, timeout: downloadTimeout, bypassAppICloudGate: isInLinkedFolder)
                return
            }
        }

        // For non-iCloud files, just check if readable
        guard inspection.isReadable else {
            throw CloudDownloadError.fileNotFound
        }
    }

    /// Keeps a playback request parked until an already-requested iCloud file
    /// becomes readable. The wait is cancellable and bounded by progress stalls.
    func waitUntilLocal(_ url: URL, stallTimeout: TimeInterval = 45) async throws {
        var lastMarker: DownloadProgressMarker?
        var lastProgressAt = Date()

        while true {
            try Task.checkCancellation()

            do {
                try await ensureLocal(url, downloadTimeout: 5)
                return
            } catch CloudDownloadError.downloadPending {
                let canonical = DatabaseManager.canonicalPath(url.path)
                let trackedURL = activeCanonicalToURL[canonical] ?? url
                let percent = downloadProgress[trackedURL] ?? 0
                let marker = await Task.detached(priority: .utility) {
                    CloudDownloadManager.progressMarker(percent: percent, for: url)
                }.value

                if let previous = lastMarker {
                    if marker.advanced(over: previous) {
                        lastMarker = marker
                        lastProgressAt = Date()
                    } else if Date().timeIntervalSince(lastProgressAt) >= stallTimeout {
                        print("⌛️ Giving up on stalled iCloud download: \(url.lastPathComponent)")
                        throw CloudDownloadError.downloadStalled
                    }
                } else {
                    lastMarker = marker
                    lastProgressAt = Date()
                }

                try await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func enqueueOrStartBackgroundDownload(_ url: URL, bypassAppICloudGate: Bool) async {
        let canonical = DatabaseManager.canonicalPath(url.path)
        guard activeCanonicalToURL[canonical] == nil,
              !pendingDownloadCanonicalPaths.contains(canonical) else {
            return
        }

        if hasDetectedSystematicFailure { return }
        if !bypassAppICloudGate {
            if AppCoordinator.shared.iCloudStatus == .authenticationRequired || !AppCoordinator.shared.isiCloudAvailable {
                return
            }
        }

        if downloadingFiles.count < Self.maxConcurrentBackgroundDownloads {
            await startDownloadNow(url, bypassAppICloudGate: bypassAppICloudGate)
        } else {
            pendingDownloadCanonicalPaths.insert(canonical)
            pendingDownloadQueue.append((url: url, bypassAppICloudGate: bypassAppICloudGate))
        }
    }

    private func drainPendingDownloadQueue() {
        guard !hasDetectedSystematicFailure else { return }
        while downloadingFiles.count < Self.maxConcurrentBackgroundDownloads,
              !pendingDownloadQueue.isEmpty {
            let next = pendingDownloadQueue.removeFirst()
            let canonical = DatabaseManager.canonicalPath(next.url.path)
            pendingDownloadCanonicalPaths.remove(canonical)

            if !next.bypassAppICloudGate,
               (AppCoordinator.shared.iCloudStatus == .authenticationRequired || !AppCoordinator.shared.isiCloudAvailable) {
                continue
            }

            // Claim the slot synchronously before launching the async start
            // so rapid drain calls cannot exceed maxConcurrentBackgroundDownloads.
            if activeCanonicalToURL[canonical] != nil { continue }
            activeCanonicalToURL[canonical] = next.url
            downloadingFiles.insert(next.url)
            downloadProgress[next.url] = 0.0

            Task { @MainActor [weak self] in
                await self?.performStartDownload(next.url, bypassAppICloudGate: next.bypassAppICloudGate, slotAlreadyClaimed: true)
            }
        }
    }

    @MainActor
    private func startDownloadNow(_ url: URL, bypassAppICloudGate: Bool) async {
        let canonical = DatabaseManager.canonicalPath(url.path)
        // If this URL was waiting in the background queue, promote it now.
        removeFromPendingQueue(canonicalPath: canonical)

        guard activeCanonicalToURL[canonical] == nil else {
            return
        }

        if hasDetectedSystematicFailure { return }
        if !bypassAppICloudGate {
            if AppCoordinator.shared.iCloudStatus == .authenticationRequired || !AppCoordinator.shared.isiCloudAvailable {
                return
            }
        }

        activeCanonicalToURL[canonical] = url
        downloadingFiles.insert(url)
        downloadProgress[url] = 0.0

        await performStartDownload(url, bypassAppICloudGate: bypassAppICloudGate, slotAlreadyClaimed: true)
    }

    @MainActor
    private func performStartDownload(_ url: URL, bypassAppICloudGate: Bool, slotAlreadyClaimed: Bool) async {
        let canonical = DatabaseManager.canonicalPath(url.path)
        if !slotAlreadyClaimed {
            activeCanonicalToURL[canonical] = url
            downloadingFiles.insert(url)
            downloadProgress[url] = 0.0
        }

        let inspection = await Task.detached(priority: .utility) {
            CloudDownloadManager.inspectFileState(url)
        }.value

        guard inspection.exists else {
            stopTrackingDownload(url, reason: "file not found")
            return
        }

        if !inspection.isReadable && !inspection.isUbiquitous {
            stopTrackingDownload(url, reason: "local file unreadable")
            return
        }

        if inspection.isLocallyResident {
            finishTrackingDownload(url)
            resetFailureCount()
            return
        }

        guard inspection.isUbiquitous else {
            finishTrackingDownload(url)
            return
        }

        // Progress monitoring only runs while something is actually downloading.
        startProgressQueryIfNeeded()
        ensureFallbackMonitorRunning()

        let downloadTarget = inspection.downloadTargetURL
        let startError: Error? = await Task.detached(priority: .utility) {
            do {
                try FileManager.default.startDownloadingUbiquitousItem(at: downloadTarget)
                return nil
            } catch {
                return error
            }
        }.value

        if let error = startError {
            print("💥 Failed to start download for \(url.lastPathComponent): \(error)")

            if let nsError = error as NSError? {
                if nsError.domain == NSPOSIXErrorDomain && nsError.code == 60 {
                    print("⏰ Timeout error at download start - detecting systematic failure")
                    detectSystematicFailure()
                } else if nsError.domain == NSPOSIXErrorDomain && nsError.code == 81 {
                    print("🔐 Authentication error at download start - detecting systematic failure")
                    detectSystematicFailure()
                }
            }

            stopTrackingDownload(url, reason: "could not be started")
        } else {
            print("📡 Initiated iCloud download for: \(url.lastPathComponent) (active: \(downloadingFiles.count), queued: \(pendingDownloadQueue.count))")
        }
    }

    /// How long a monitored download may make no measurable progress before
    /// the monitor gives up and untracks it.
    private static let fallbackStallTimeout: TimeInterval = 180

    private enum FallbackPollResult: Sendable {
        case completed
        case inProgress(DownloadProgressMarker)
        case timeoutError
        case authError
        case transientError
    }

    private nonisolated static func pollDownloadStatuses(
        _ items: [(url: URL, percent: Double)]
    ) -> [(url: URL, result: FallbackPollResult)] {
        items.map { item in
            do {
                switch try downloadingStatus(of: item.url) {
                case .current, .downloaded:
                    return (item.url, .completed)
                default:
                    let marker = progressMarker(percent: item.percent, for: item.url)
                    return (item.url, .inProgress(marker))
                }
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSPOSIXErrorDomain && nsError.code == 60 {
                    return (item.url, .timeoutError)
                } else if nsError.domain == NSPOSIXErrorDomain && nsError.code == 81 {
                    return (item.url, .authError)
                }
                return (item.url, .transientError)
            }
        }
    }

    private func ensureFallbackMonitorRunning() {
        guard fallbackMonitorTask == nil, !downloadingFiles.isEmpty else { return }
        let stallTimeout = Self.fallbackStallTimeout

        fallbackMonitorTask = Task { @MainActor [weak self] in
            defer { self?.fallbackMonitorTask = nil }

            while !Task.isCancelled {
                guard let self, !self.downloadingFiles.isEmpty else { break }

                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, !self.downloadingFiles.isEmpty else { break }

                let snapshot = self.downloadingFiles.map { url in
                    (url: url, percent: self.downloadProgress[url] ?? 0)
                }

                let results = await Task.detached(priority: .utility) {
                    CloudDownloadManager.pollDownloadStatuses(snapshot)
                }.value

                guard !Task.isCancelled else { break }

                let now = Date()
                var hitSystematicError = false

                for (url, result) in results {
                    guard self.downloadingFiles.contains(url) else { continue }

                    switch result {
                    case .completed:
                        self.finishTrackingDownload(url)
                        print("✅ Download complete via fallback: \(url.lastPathComponent)")

                    case .timeoutError:
                        self.stopTrackingDownload(url, reason: "iCloud timed out")
                        hitSystematicError = true

                    case .authError:
                        self.stopTrackingDownload(url, reason: "iCloud authentication failed")
                        hitSystematicError = true

                    case .transientError:
                        break

                    case .inProgress(let marker):
                        if let previous = self.fallbackProgressState[url] {
                            if marker.advanced(over: previous.marker) {
                                self.fallbackProgressState[url] = (marker, now)
                            } else if now.timeIntervalSince(previous.lastProgressAt) >= stallTimeout {
                                self.stopTrackingDownload(
                                    url,
                                    reason: "no progress for \(Int(stallTimeout))s"
                                )
                            }
                        } else {
                            self.fallbackProgressState[url] = (marker, now)
                        }
                    }
                }

                if hitSystematicError {
                    self.detectSystematicFailure()
                }
            }
        }
    }

    func cancelDownload(_ url: URL) {
        stopTrackingDownload(url, reason: "cancelled by request")
    }

    deinit {
        progressQuery?.stop()
        NotificationCenter.default.removeObserver(self)
    }

    func isDownloaded(_ url: URL) -> Bool {
        Self.isLocallyResident(url)
    }

    func isUbiquitous(_ url: URL) -> Bool {
        do {
            let resourceValues = try url.resourceValues(forKeys: [.isUbiquitousItemKey])
            return resourceValues.isUbiquitousItem ?? false
        } catch {
            return false
        }
    }
}

enum CloudDownloadError: Error {
    case fileNotFound
    /// The file is a cloud placeholder whose download has been requested but
    /// has not landed yet. Distinct from fileNotFound so callers can retry
    /// later instead of treating it as a missing or broken file.
    case downloadPending
    /// A wait for a pending download gave up because nothing arrived for the
    /// stall window. Distinct from downloadPending: the caller should stop
    /// waiting and tell the user, not retry silently.
    case downloadStalled
    case downloadFailed
    case hasConflicts
    case iCloudNotAvailable
    case authenticationRequired
    case accessDenied
}
