import Foundation
import SwiftUI
import UIKit

enum CosmosInterfaceStyle: String, CaseIterable, Identifiable {
    case expressive, clean

    static let storageKey = "cosmos.interfaceStyle"
    var id: String { rawValue }
    var title: String { self == .expressive ? Localized.expressive : Localized.cleanStyle }
}

extension Notification.Name {
    /// Posted only when Cosmos UI settings change. Playback persistence also
    /// writes to UserDefaults, so views must not observe the broad
    /// UserDefaults.didChangeNotification or every state save rebuilds the
    /// library hierarchy while audio is playing.
    static let cosmosSettingsDidChange = Notification.Name("CosmosSettingsDidChange")
}

enum BackgroundColor: String, CaseIterable, Codable {
    case violet = "b11491"
    case red = "e74c3c"
    case blue = "3498db" 
    case green = "27ae60"
    case orange = "f39c12"
    case pink = "e91e63"
    case teal = "1abc9c"
    case purple = "9b59b6"
    
    var name: String {
        switch self {
        case .violet: return "Violet (Default)"
        case .red: return "Red"
        case .blue: return "Blue"
        case .green: return "Green"
        case .orange: return "Orange"
        case .pink: return "Pink"
        case .teal: return "Teal"
        case .purple: return "Purple"
        }
    }
    
    var color: Color {
        return Color(hex: self.rawValue)
    }
}

enum DSDPlaybackMode: String, CaseIterable, Codable {
    case auto = "auto"
    case pcm = "pcm"
    case dop = "dop"

    var displayName: String {
        switch self {
        case .auto: return Localized.dsdModeAuto
        case .pcm: return Localized.dsdModePCM
        case .dop: return Localized.dsdModeDoP
        }
    }

    var description: String {
        switch self {
        case .auto: return Localized.dsdModeAutoDescription
        case .pcm: return Localized.dsdModePCMDescription
        case .dop: return Localized.dsdModeDoDescription
        }
    }
}

/// ReplayGain volume levelling: which of a track's gain tags playback applies.
///
/// Off by default, like Apple's Sound Check. Turning it on changes how loud
/// every song plays, which existing users must choose rather than discover.
/// Stored on its own key rather than in `DeleteSettings` so PlayerEngine can
/// read it without decoding that blob, and so `-cosmos.volumeLevelling album`
/// on a debug launch overrides it.
enum VolumeLevellingMode: String, CaseIterable, Codable {
    case off
    case track
    case album

    static let storageKey = "cosmos.volumeLevelling"

    static var current: VolumeLevellingMode {
        UserDefaults.standard.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .off
    }

    var displayName: String {
        switch self {
        case .off: return Localized.volumeLevellingOff
        case .track: return Localized.volumeLevellingPerSong
        case .album: return Localized.volumeLevellingPerAlbum
        }
    }

    /// The most a tag may lower a song. Real tags sit well inside it; the
    /// bound is for garbage values, which would otherwise mute a track.
    static let minimumGainDB = -20.0
    /// The most a tag may raise a song, before the peak cap below.
    static let maximumGainDB = 12.0

    /// What playback should apply to `track`, in dB and as the linear factor
    /// the mixer takes.
    ///
    /// Per Album uses the album's gain so an album keeps its own quiet and
    /// loud moments, falling back to the track's where the album was never
    /// analysed; Per Song is the reverse. The peak is taken from the same
    /// source as the gain, with the other as a fallback: an album peak is at
    /// least the track's, so it is the safe stand-in for Per Song, and the
    /// track's own peak still keeps that track from clipping under Per Album.
    ///
    /// A boost is capped so gain + peak stays at or under 0 dBFS. Without a
    /// peak there is nothing to say how close the master already runs to full
    /// scale - most modern ones touch it - so an untagged peak allows no
    /// boost at all, only cuts. Untagged songs play unchanged: the on-device
    /// analysis measures ten seconds of unweighted RMS clamped to 0...1 for
    /// mood matching, not a loudness a gain could be derived from.
    func gain(for track: Track) -> (db: Double, linear: Float, source: String) {
        let gain: Double?
        let peak: Double?
        let source: String
        switch self {
        case .off:
            return (0, 1, "off")
        case .track:
            gain = track.replaygainTrackGain ?? track.replaygainAlbumGain
            peak = track.replaygainTrackGain != nil
                ? Self.usablePeak(track.replaygainTrackPeak) ?? Self.usablePeak(track.replaygainAlbumPeak)
                : Self.usablePeak(track.replaygainAlbumPeak) ?? Self.usablePeak(track.replaygainTrackPeak)
            source = track.replaygainTrackGain != nil ? "track" : "album fallback"
        case .album:
            gain = track.replaygainAlbumGain ?? track.replaygainTrackGain
            peak = track.replaygainAlbumGain != nil
                ? Self.usablePeak(track.replaygainAlbumPeak) ?? Self.usablePeak(track.replaygainTrackPeak)
                : Self.usablePeak(track.replaygainTrackPeak) ?? Self.usablePeak(track.replaygainAlbumPeak)
            source = track.replaygainAlbumGain != nil ? "album" : "track fallback"
        }

        guard let gain, gain.isFinite else { return (0, 1, "untagged") }
        var db = min(max(gain, Self.minimumGainDB), Self.maximumGainDB)
        let ceiling = peak.map { -20 * log10($0) } ?? 0
        if db > ceiling {
            db = ceiling
        }
        return (db, Float(pow(10, db / 20)), peak == nil ? "\(source), no peak" : source)
    }

    /// A peak tag as a linear sample value. A non-positive one is meaningless,
    /// and anything past +20 dBFS is a tag written on another scale (16-bit
    /// integer peaks turn up) rather than a real overshoot.
    private static func usablePeak(_ peak: Double?) -> Double? {
        guard let peak, peak.isFinite, peak > 0, peak <= 10 else { return nil }
        return peak
    }
}

/// How long the app waits before it will automatically rescan the library on
/// launch.
///
/// iOS terminates backgrounded apps freely, so a "cold launch" happens far
/// more often than users think - reopening after a couple of hours is usually
/// a fresh start. A short window therefore meant a full scan of a large
/// library most times the app was opened, which is slow and costs battery for
/// nothing when no files have changed. The sync button rescans on demand
/// regardless of this setting.
enum LibraryScanInterval: String, CaseIterable, Codable {
    case everyLaunch
    case hourly
    case daily
    case weekly
    case manualOnly

    /// Hours that must pass before another automatic scan. `nil` never scans
    /// automatically at all.
    var cooldownHours: Double? {
        switch self {
        case .everyLaunch: return 0
        case .hourly: return 1
        case .daily: return 24
        case .weekly: return 24 * 7
        case .manualOnly: return nil
        }
    }

    var displayName: String {
        switch self {
        case .everyLaunch: return Localized.scanEveryLaunch
        case .hourly: return Localized.scanHourly
        case .daily: return Localized.scanDaily
        case .weekly: return Localized.scanWeekly
        case .manualOnly: return Localized.scanManualOnly
        }
    }
}

/// Which artists the Artists screen lists.
///
/// A 12-track album with guests on ten of them contributes ten single-track
/// artists to the library. Listing only album artists keeps the screen to the
/// people who actually own records, the way Apple Music, Plex and foobar2000
/// do; every artist is still reachable from a track's own credits, and from
/// this screen with the mode switched.
enum ArtistListMode: String, CaseIterable, Codable {
    case albumArtists
    case allArtists

    var displayName: String {
        switch self {
        case .albumArtists: return Localized.albumArtists
        case .allArtists: return Localized.allArtists
        }
    }
}

/// How the app picks between light and dark, independent of the system.
///
/// Replaces the old `forceDarkMode` switch, which could only ever override in
/// one direction: someone on a dark-themed phone had no way to ask Cosmos for
/// a light interface.
enum AppearanceMode: String, CaseIterable, Codable {
    case system
    case light
    case dark

    var displayName: String {
        switch self {
        case .system: return Localized.appearanceSystem
        case .light: return Localized.appearanceLight
        case .dark: return Localized.appearanceDark
        }
    }

    /// nil hands the choice back to the system, which is what `.system` means.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

enum HomeSectionId: String, Codable, CaseIterable {
    case allSongs
    case likedSongs
    case playlists
    case artists
    case albums
    case addSongs

    var displayName: String {
        switch self {
        case .allSongs: return Localized.allSongs
        case .likedSongs: return Localized.likedSongs
        case .playlists: return Localized.playlists
        case .artists: return Localized.artists
        case .albums: return Localized.albums
        case .addSongs: return Localized.addSongs
        }
    }

    var icon: String {
        switch self {
        case .allSongs: return "music.note"
        case .likedSongs: return "heart.fill"
        case .playlists: return "music.note.list"
        case .artists: return "person.2.fill"
        case .albums: return "opticaldisc.fill"
        case .addSongs: return "plus.circle.fill"
        }
    }
}

struct HomeSectionItem: Codable, Identifiable, Equatable {
    var id: HomeSectionId
    var isVisible: Bool

    static let defaultSections: [HomeSectionItem] = [
        HomeSectionItem(id: .allSongs, isVisible: true),
        HomeSectionItem(id: .likedSongs, isVisible: true),
        HomeSectionItem(id: .playlists, isVisible: true),
        HomeSectionItem(id: .artists, isVisible: true),
        HomeSectionItem(id: .albums, isVisible: true),
        HomeSectionItem(id: .addSongs, isVisible: true),
    ]
}

enum OnlineLyricsSource: String, Codable, CaseIterable, Identifiable, Sendable {
    case unison
    case lyricsPlus
    case lrcRed
    case lrclib
    case netease
    case qqMusic
    case kugou

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .lrclib: return "LRCLIB"
        case .lyricsPlus: return "LyricsPlus"
        case .lrcRed: return "Lrc.Red"
        case .unison: return "Unison"
        case .netease: return "NetEase"
        case .qqMusic: return "QQ Music"
        case .kugou: return "KuGou"
        }
    }

    var description: String {
        switch self {
        case .lrclib: return Localized.lyricsSourceDescLrclib
        case .lyricsPlus: return Localized.lyricsSourceDescLyricsPlus
        case .lrcRed: return Localized.lyricsSourceDescLrcRed
        case .unison: return Localized.lyricsSourceDescUnison
        case .netease: return Localized.lyricsSourceDescNetease
        case .qqMusic: return Localized.lyricsSourceDescQQMusic
        case .kugou: return Localized.lyricsSourceDescKugou
        }
    }

    var lyricsSource: Lyrics.LyricsSource {
        switch self {
        case .lrclib: return .lrclib
        case .lyricsPlus: return .lyricsPlus
        case .lrcRed: return .lrcRed
        case .unison: return .unison
        case .netease: return .netease
        case .qqMusic: return .qqMusic
        case .kugou: return .kugou
        }
    }
}

struct LyricsSourcePreference: Codable, Identifiable, Equatable, Sendable {
    let source: OnlineLyricsSource
    var isEnabled: Bool

    var id: OnlineLyricsSource { source }

    static let defaultPreferences: [LyricsSourcePreference] =
        OnlineLyricsSource.allCases.map { LyricsSourcePreference(source: $0, isEnabled: true) }
}

private struct RawLyricsSourcePreference: Decodable {
    let source: String
    let isEnabled: Bool
}

struct DeleteSettings: Codable {
    var hasShownDeletePopup: Bool = false
    var minimalistIcons: Bool = false
    var backgroundColorChoice: BackgroundColor = .violet
    var appearance: AppearanceMode = .system
    /// Legacy mirror of `appearance`, kept only so a build without this setting
    /// - an older version the user rolls back to - still finds the dark
    /// override where it expects it. `save()` keeps it in step; nothing reads it.
    var forceDarkMode: Bool = false
    var dsdPlaybackMode: DSDPlaybackMode = .pcm
    var deleteFromLibraryOnly: Bool = true
    var lastLibraryScanDate: Date? = nil
    var autoCreateFolderPlaylists: Bool = false
    var showLyricsButton: Bool = true
    var showSleepTimerButton: Bool = true
    /// The playback-speed button in the player's bottom row. Off by default
    /// like the sleep timer's; the speed is always in the player's "…" menu.
    var showPlaybackSpeedButton: Bool = false
    var libraryScanInterval: LibraryScanInterval = .daily
    var artistListMode: ArtistListMode = .albumArtists
    /// Whether tapping a row while a search is narrowing a list queues the
    /// whole list rather than just the matches.
    var queueFullListFromSearch: Bool = false
    /// Whether a comma in an artist tag separates two artists.
    ///
    /// Off by default, and deliberately so: a comma is the one separator that
    /// is also part of real names - "Earth, Wind & Fire", "Tyler, The Creator",
    /// "Crosby, Stills & Nash" - and no text-only rule tells the two uses
    /// apart. Taggers that mean "several artists" overwhelmingly write ";" or
    /// "\\", which are split unconditionally. This is for libraries that use
    /// commas anyway.
    var splitArtistsOnComma: Bool = false

    // Home screen section visibility & order
    var homeSections: [HomeSectionItem] = HomeSectionItem.defaultSections
    /// Online lyrics providers in priority order, with per-source enable flags.
    var lyricsSources: [LyricsSourcePreference] = LyricsSourcePreference.defaultPreferences

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hasShownDeletePopup = try container.decodeIfPresent(Bool.self, forKey: .hasShownDeletePopup) ?? false
        minimalistIcons = try container.decodeIfPresent(Bool.self, forKey: .minimalistIcons) ?? false
        backgroundColorChoice = try container.decodeIfPresent(BackgroundColor.self, forKey: .backgroundColorChoice) ?? .violet
        forceDarkMode = try container.decodeIfPresent(Bool.self, forKey: .forceDarkMode) ?? false
        // Existing installs have only the old boolean. "Force dark on" becomes
        // .dark; "off" becomes .system rather than .light, because off never
        // meant "always light" - it meant "follow the system".
        appearance = try container.decodeIfPresent(AppearanceMode.self, forKey: .appearance)
            ?? (forceDarkMode ? .dark : .system)
        dsdPlaybackMode = try container.decodeIfPresent(DSDPlaybackMode.self, forKey: .dsdPlaybackMode) ?? .pcm
        // Default to app-only deletion - deleting the user's actual files
        // should always be an explicit opt-in
        deleteFromLibraryOnly = try container.decodeIfPresent(Bool.self, forKey: .deleteFromLibraryOnly) ?? true
        lastLibraryScanDate = try container.decodeIfPresent(Date.self, forKey: .lastLibraryScanDate)
        autoCreateFolderPlaylists = try container.decodeIfPresent(Bool.self, forKey: .autoCreateFolderPlaylists) ?? false
        showLyricsButton = try container.decodeIfPresent(Bool.self, forKey: .showLyricsButton) ?? true
        showSleepTimerButton = try container.decodeIfPresent(Bool.self, forKey: .showSleepTimerButton) ?? true
        showPlaybackSpeedButton = try container.decodeIfPresent(Bool.self, forKey: .showPlaybackSpeedButton) ?? false
        // Both default to the tidier behaviour rather than the historical one:
        // rescanning a large library on nearly every launch, and listing every
        // featured guest alongside the album artists, were the reported bugs.
        libraryScanInterval = try container.decodeIfPresent(LibraryScanInterval.self, forKey: .libraryScanInterval) ?? .daily
        artistListMode = try container.decodeIfPresent(ArtistListMode.self, forKey: .artistListMode) ?? .albumArtists
        // Off by default: queueing only the matches is what the list is
        // showing, so it stays the behaviour nobody has to opt out of.
        queueFullListFromSearch = try container.decodeIfPresent(Bool.self, forKey: .queueFullListFromSearch) ?? false
        splitArtistsOnComma = try container.decodeIfPresent(Bool.self, forKey: .splitArtistsOnComma) ?? false

        var decoded = try container.decodeIfPresent([HomeSectionItem].self, forKey: .homeSections) ?? HomeSectionItem.defaultSections
        // Ensure any new sections added in future updates are included
        let existingIds = Set(decoded.map(\.id))
        for defaultSection in HomeSectionItem.defaultSections where !existingIds.contains(defaultSection.id) {
            decoded.append(defaultSection)
        }
        homeSections = decoded

        if let rawSources = try container.decodeIfPresent([RawLyricsSourcePreference].self, forKey: .lyricsSources) {
            var seen: Set<OnlineLyricsSource> = []
            var parsed: [LyricsSourcePreference] = []
            for item in rawSources {
                guard let source = OnlineLyricsSource(rawValue: item.source), !seen.contains(source) else {
                    continue
                }
                seen.insert(source)
                parsed.append(LyricsSourcePreference(source: source, isEnabled: item.isEnabled))
            }
            // If the user explicitly turned off every source they knew about,
            // keep newly introduced sources off too instead of re-enabling
            // network lookups behind their back.
            let enableNew = parsed.isEmpty || parsed.contains(where: \.isEnabled)
            for source in OnlineLyricsSource.allCases where !seen.contains(source) {
                parsed.append(LyricsSourcePreference(source: source, isEnabled: enableNew))
            }
            lyricsSources = parsed
        } else {
            lyricsSources = LyricsSourcePreference.defaultPreferences
        }
    }

    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cachedSettings: DeleteSettings?
    private nonisolated(unsafe) static var cachedExcludedTracks: [String: ExcludedTrack]?

    static func load() -> DeleteSettings {
        if let cached = cacheLock.withLock({ cachedSettings }) {
            return cached
        }
        let decoded: DeleteSettings
        if let data = UserDefaults.standard.data(forKey: "DeleteSettings"),
           let settings = try? JSONDecoder().decode(DeleteSettings.self, from: data) {
            decoded = settings
        } else {
            decoded = DeleteSettings()
        }
        cacheLock.withLock { cachedSettings = decoded }
        return decoded
    }

    func save() {
        var settings = self
        settings.forceDarkMode = (settings.appearance == .dark)

        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: "DeleteSettings")
            Self.cacheLock.withLock { Self.cachedSettings = settings }
            let notify = {
                NotificationCenter.default.post(name: .cosmosSettingsDidChange, object: nil)
            }
            if Thread.isMainThread {
                notify()
            } else {
                DispatchQueue.main.async(execute: notify)
            }
        }
    }

    // MARK: - Excluded Tracks (library-only deletions)

    /// What was on disk when the user removed a track from the library.
    ///
    /// A stable id is a hash of the file's path, so a file deleted from the
    /// Music folder and copied back gets the *same* id. A filesystem resource
    /// identity distinguishes that replacement from the original file without
    /// mistaking a tag edit or an unavailable cloud path for a new song.
    struct ExcludedTrack: Codable {
        var path: String?
        var modificationDate: Int64?
        var fileIdentity: String?
        /// Container-independent subpath under the app's Documents directory
        /// (e.g. `"Album/Song.flac"`), so exclusions survive iOS sandbox
        /// container UUID rotations on every app update or device restore.
        var relativeDocumentsPath: String?
    }

    private static let excludedTracksKey = "ExcludedTrackStableIds"
    private static let excludedTrackDetailsKey = "ExcludedTrackDetails"
    private static let previousContainerRootsKey = "CosmosPreviousAppContainerRoots"

    static func addExcludedTrack(_ stableId: String, path: String? = nil, modificationDate: Int64? = nil) {
        let canonicalPath = path.map { DatabaseManager.canonicalPath($0) }
        let identity = canonicalPath.flatMap { exclusionFileIdentity(atPath: $0) }
        let relativeDocs = canonicalPath.flatMap { DatabaseManager.applicationContainerDocumentsRelativePath(forPath: $0) }
        cacheLock.withLock {
            var excluded = loadExcludedTracksUnlocked()
            excluded[stableId] = ExcludedTrack(
                path: canonicalPath,
                modificationDate: modificationDate,
                fileIdentity: identity,
                relativeDocumentsPath: relativeDocs
            )
            saveExcludedTracksUnlocked(excluded)
        }
    }

    static func addExcludedTracks(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        let entries: [(String, ExcludedTrack)] = tracks.map { track in
            let resolvedPath = DatabaseManager.canonicalPath(
                DatabaseManager.localFileURL(forStoredPath: track.path).path
            )
            let identity = exclusionFileIdentity(atPath: resolvedPath)
            let relativeDocs = DatabaseManager.applicationContainerDocumentsRelativePath(forPath: resolvedPath)
                ?? DatabaseManager.applicationContainerDocumentsRelativePath(forPath: track.path)
            return (
                track.stableId,
                ExcludedTrack(
                    path: resolvedPath,
                    modificationDate: track.modificationDate,
                    fileIdentity: identity,
                    relativeDocumentsPath: relativeDocs
                )
            )
        }
        cacheLock.withLock {
            var excluded = loadExcludedTracksUnlocked()
            for (stableId, details) in entries {
                excluded[stableId] = details
            }
            saveExcludedTracksUnlocked(excluded)
        }
    }

    static func isTrackExcluded(_ stableId: String, path: String? = nil) -> Bool {
        excludedTrackDetails(stableId, path: path) != nil
    }

    static func removeExcludedTrack(_ stableId: String, path: String? = nil) {
        cacheLock.withLock {
            var excluded = loadExcludedTracksUnlocked()
            var removed = excluded.removeValue(forKey: stableId) != nil

            if let path {
                let canonical = DatabaseManager.canonicalPath(path)
                if let legacyPrivateId = legacyPrivatePrefixedStableId(forCanonicalPath: canonical),
                   excluded.removeValue(forKey: legacyPrivateId) != nil {
                    removed = true
                }
                if let relPath = DatabaseManager.applicationContainerDocumentsRelativePath(forPath: canonical) {
                    let matchingKeys = excluded.compactMap { key, details -> String? in
                        let storedRel = details.relativeDocumentsPath
                            ?? details.path.flatMap { DatabaseManager.applicationContainerDocumentsRelativePath(forPath: $0) }
                        return storedRel == relPath ? key : nil
                    }
                    for key in matchingKeys where excluded.removeValue(forKey: key) != nil {
                        removed = true
                    }

                    let previousRoots = UserDefaults.standard.stringArray(forKey: previousContainerRootsKey) ?? []
                    for oldRoot in previousRoots {
                        let oldCandidate = oldRoot.hasSuffix("/") ? "\(oldRoot)\(relPath)" : "\(oldRoot)/\(relPath)"
                        for candidateId in [
                            DatabaseManager.sha256Hex(oldCandidate),
                            DatabaseManager.sha256Hex("/private" + oldCandidate)
                        ] where excluded.removeValue(forKey: candidateId) != nil {
                            removed = true
                        }
                    }
                }
            }

            guard removed else { return }
            saveExcludedTracksUnlocked(excluded)
        }
    }

    static func excludedTrackDetails(_ stableId: String, path: String? = nil) -> ExcludedTrack? {
        cacheLock.withLock {
            var excluded = loadExcludedTracksUnlocked()
            if let direct = excluded[stableId] {
                return direct
            }

            guard let path else { return nil }
            let canonical = DatabaseManager.canonicalPath(path)

            // 1. Legacy 1.2.3-1.2.5 `/private/var` (or `/private/tmp`, `/private/etc`) hash match.
            if let legacyPrivateId = legacyPrivatePrefixedStableId(forCanonicalPath: canonical),
               var matched = excluded.removeValue(forKey: legacyPrivateId) {
                matched.path = canonical
                if matched.relativeDocumentsPath == nil {
                    matched.relativeDocumentsPath = DatabaseManager.applicationContainerDocumentsRelativePath(forPath: canonical)
                }
                excluded[stableId] = matched
                saveExcludedTracksUnlocked(excluded)
                return matched
            }

            // 2. Container-independent Documents relative-path match (survives app updates).
            if let relPath = DatabaseManager.applicationContainerDocumentsRelativePath(forPath: canonical) {
                if let (oldKey, oldValue) = excluded.first(where: { _, details in
                    let storedRel = details.relativeDocumentsPath
                        ?? details.path.flatMap { DatabaseManager.applicationContainerDocumentsRelativePath(forPath: $0) }
                    return storedRel == relPath
                }) {
                    var migrated = oldValue
                    migrated.path = canonical
                    migrated.relativeDocumentsPath = relPath
                    excluded.removeValue(forKey: oldKey)
                    excluded[stableId] = migrated
                    saveExcludedTracksUnlocked(excluded)
                    return migrated
                }

                // 3. Legacy 1.2.3-1.2.5 flat hash match using harvested previous container roots.
                let previousRoots = UserDefaults.standard.stringArray(forKey: previousContainerRootsKey) ?? []
                for oldRoot in previousRoots {
                    let oldCandidate = oldRoot.hasSuffix("/") ? "\(oldRoot)\(relPath)" : "\(oldRoot)/\(relPath)"
                    let candidateIds = [
                        DatabaseManager.sha256Hex(oldCandidate),
                        DatabaseManager.sha256Hex("/private" + oldCandidate)
                    ]
                    for candidateId in candidateIds {
                        if var matched = excluded.removeValue(forKey: candidateId) {
                            matched.path = canonical
                            matched.relativeDocumentsPath = relPath
                            excluded[stableId] = matched
                            saveExcludedTracksUnlocked(excluded)
                            return matched
                        }
                    }
                }
            }

            return nil
        }
    }

    /// Records previously observed iOS sandbox `.../Containers/Data/Application/<UUID>/Documents`
    /// roots so legacy flat exclusion hashes (`ExcludedTrackStableIds` without paths from
    /// 1.2.3-1.2.5) can still match after an app update rotates the container UUID.
    static func recordPreviousContainerRoots(_ roots: [String]) {
        guard !roots.isEmpty else { return }
        cacheLock.withLock {
            var existing = UserDefaults.standard.stringArray(forKey: previousContainerRootsKey) ?? []
            var changed = false
            for root in roots {
                let canonical = DatabaseManager.canonicalPath(root)
                if !existing.contains(canonical) {
                    existing.append(canonical)
                    changed = true
                }
            }
            if existing.count > 12 {
                existing = Array(existing.suffix(12))
            }
            if changed {
                UserDefaults.standard.set(existing, forKey: previousContainerRootsKey)
            }
        }
    }

    /// Migrates exclusion entries across stable-ID remappings and app-container
    /// UUID relocations synchronously at startup before scanning begins.
    static func relocateExcludedApplicationTracks(
        currentDocumentsURL: URL,
        previousContainerRoots: [String] = [],
        stableIdRemapping: [String: String] = [:]
    ) {
        recordPreviousContainerRoots(previousContainerRoots)

        cacheLock.withLock {
            var excluded = loadExcludedTracksUnlocked()
            guard !excluded.isEmpty else { return }

            var updated = false

            // 1. Apply explicit stable-ID remappings (e.g., canonicalization, Inbox move, relocation).
            for (oldId, newId) in stableIdRemapping where oldId != newId {
                if let details = excluded.removeValue(forKey: oldId) {
                    if excluded[newId] == nil {
                        excluded[newId] = details
                    }
                    updated = true
                }
            }

            // 2. Relocate any stored app-container paths into the current Documents container.
            let currentDocsCanonical = DatabaseManager.canonicalPath(currentDocumentsURL.path)
            let snapshot = Array(excluded)
            for (oldId, var details) in snapshot {
                let relPath = details.relativeDocumentsPath
                    ?? details.path.flatMap { DatabaseManager.applicationContainerDocumentsRelativePath(forPath: $0) }
                guard let relPath, !relPath.isEmpty else { continue }

                if details.relativeDocumentsPath != relPath {
                    details.relativeDocumentsPath = relPath
                    updated = true
                }

                let relocatedPath = DatabaseManager.canonicalPath(
                    relPath.split(separator: "/").reduce(URL(fileURLWithPath: currentDocsCanonical)) {
                        $0.appendingPathComponent(String($1))
                    }.path
                )
                let relocatedId = DatabaseManager.generatePathStableId(forPath: relocatedPath)

                if oldId != relocatedId || details.path != relocatedPath {
                    details.path = relocatedPath
                    excluded.removeValue(forKey: oldId)
                    if excluded[relocatedId] == nil {
                        excluded[relocatedId] = details
                    } else {
                        excluded[relocatedId]?.path = relocatedPath
                        excluded[relocatedId]?.relativeDocumentsPath = relPath
                    }
                    updated = true
                }
            }

            if updated {
                saveExcludedTracksUnlocked(excluded)
            }
        }
    }

    /// Migrates a single exclusion when a file moves (e.g. `Documents/Inbox/` -> `Documents/`).
    static func migrateExcludedTrackStableId(from oldStableId: String, to newStableId: String, newPath: String) {
        guard oldStableId != newStableId else { return }
        let canonical = DatabaseManager.canonicalPath(newPath)
        let relativeDocs = DatabaseManager.applicationContainerDocumentsRelativePath(forPath: canonical)
        cacheLock.withLock {
            var excluded = loadExcludedTracksUnlocked()
            guard var details = excluded.removeValue(forKey: oldStableId) else { return }
            details.path = canonical
            details.relativeDocumentsPath = relativeDocs
            excluded[newStableId] = details
            saveExcludedTracksUnlocked(excluded)
        }
    }

    /// Records what an exclusion refers to, for entries written before those
    /// details were stored. Without this a legacy exclusion could never be
    /// resolved either way.
    static func adoptExclusionDetails(_ stableId: String, path: String, modificationDate: Int64?) {
        let canonical = DatabaseManager.canonicalPath(path)
        let identity = exclusionFileIdentity(atPath: canonical)
        let relativeDocs = DatabaseManager.applicationContainerDocumentsRelativePath(forPath: canonical)
        cacheLock.withLock {
            var excluded = loadExcludedTracksUnlocked()
            guard excluded[stableId] != nil else { return }
            excluded[stableId] = ExcludedTrack(
                path: canonical,
                modificationDate: modificationDate,
                fileIdentity: identity,
                relativeDocumentsPath: relativeDocs
            )
            saveExcludedTracksUnlocked(excluded)
        }
    }

    private static func legacyPrivatePrefixedStableId(forCanonicalPath canonicalPath: String) -> String? {
        for prefix in ["/var", "/tmp", "/etc"] where canonicalPath == prefix || canonicalPath.hasPrefix(prefix + "/") {
            return DatabaseManager.sha256Hex("/private" + canonicalPath)
        }
        return nil
    }

    static func invalidateExcludedTracksCache() {
        cacheLock.withLock {
            cachedExcludedTracks = nil
        }
    }

    /// An opaque identity for the file currently occupying a path.
    ///
    /// The volume + inode pair is preferred, because it is the only one of the
    /// two that is meaningful once written down. Apple documents
    /// `fileResourceIdentifierKey` as **not persistent across system
    /// restarts**, and this value is persisted to UserDefaults and compared on
    /// a later launch: preferring it meant a reboot could make an unchanged
    /// file look replaced, which drops the exclusion and resurrects a track the
    /// user removed from the library.
    ///
    /// It is still recorded, as a suffix, for ubiquitous items and for document
    /// providers where no inode is available - materialising a placeholder can
    /// replace its inode without replacing the document, so inode alone is not
    /// safe there either. Consumers must therefore treat a mismatch as *weak*
    /// evidence; see `LibraryIndexer.isStillExcluded`, which also requires the
    /// modification date to have moved.
    static func exclusionFileIdentity(atPath path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        let values = try? url.resourceValues(forKeys: [
            .fileResourceIdentifierKey,
            .isUbiquitousItemKey
        ])

        if values?.isUbiquitousItem != true,
           let attributes = try? FileManager.default.attributesOfItem(atPath: path),
           let volume = attributes[.systemNumber] as? NSNumber,
           let inode = attributes[.systemFileNumber] as? NSNumber {
            return "inode:\(volume.stringValue):\(inode.stringValue)"
        }

        if let identifier = values?.fileResourceIdentifier {
            if let data = identifier as? Data {
                return "resource:\(data.base64EncodedString())"
            }
            if let number = identifier as? NSNumber {
                return "resource:\(number.stringValue)"
            }
            if let string = identifier as? String {
                return "resource:\(string)"
            }
        }

        return nil
    }

    /// Whether an identity mismatch is trustworthy enough to act on.
    ///
    /// Only inode identities are. A `resource:` identity comes from
    /// `fileResourceIdentifierKey`, which iOS may reissue across a restart for
    /// a file nobody touched.
    static func exclusionIdentityIsDurable(_ identity: String?) -> Bool {
        identity?.hasPrefix("inode:") ?? false
    }

    private static func loadExcludedTracksUnlocked() -> [String: ExcludedTrack] {
        if let cached = cachedExcludedTracks {
            return cached
        }

        if let data = UserDefaults.standard.data(forKey: excludedTrackDetailsKey),
           let decoded = try? JSONDecoder().decode([String: ExcludedTrack].self, from: data) {
            cachedExcludedTracks = decoded
            return decoded
        }

        // Migrate the original flat list of ids. Their files cannot be located
        // any more, so they carry no details until a scan adopts them.
        let legacy = UserDefaults.standard.stringArray(forKey: excludedTracksKey) ?? []
        guard !legacy.isEmpty else {
            cachedExcludedTracks = [:]
            return [:]
        }
        var migrated: [String: ExcludedTrack] = [:]
        for stableId in legacy {
            migrated[stableId] = ExcludedTrack(path: nil, modificationDate: nil, fileIdentity: nil)
        }
        saveExcludedTracksUnlocked(migrated)
        return migrated
    }

    private static func saveExcludedTracksUnlocked(_ excluded: [String: ExcludedTrack]) {
        cachedExcludedTracks = excluded
        guard let data = try? JSONEncoder().encode(excluded) else { return }
        UserDefaults.standard.set(data, forKey: excludedTrackDetailsKey)
        // Keep the legacy key in step for anything still reading it directly.
        UserDefaults.standard.set(Array(excluded.keys), forKey: excludedTracksKey)
    }
}

// MARK: - Color Extension for Widget
extension Color {
    func toHex() -> String {
        #if canImport(UIKit)
        let components = UIColor(self).cgColor.components
        let r = Float(components?[0] ?? 0)
        let g = Float(components?[1] ?? 0)
        let b = Float(components?[2] ?? 0)

        return String(format: "%02lX%02lX%02lX",
                      lroundf(r * 255),
                      lroundf(g * 255),
                      lroundf(b * 255))
        #else
        return "b11491" // Default violet
        #endif
    }
}
