//
//  DatabaseModels.swift
//  Cosmos Music Player
//
//  Database models for the music library
//

import Foundation
@preconcurrency import GRDB

struct Artist: Codable, FetchableRecord, PersistableRecord {
    var id: Int64?
    var name: String
    
    static let databaseTableName = "artist"
    
    nonisolated(unsafe) static let tracks = hasMany(Track.self)
    nonisolated(unsafe) static let albums = hasMany(Album.self)
}

struct Album: Codable, FetchableRecord, PersistableRecord {
    var id: Int64?
    var artistId: Int64?
    var title: String
    var year: Int?
    var albumArtist: String?
    
    static let databaseTableName = "album"
    
    nonisolated(unsafe) static let artist = belongsTo(Artist.self)
    nonisolated(unsafe) static let tracks = hasMany(Track.self)
    
    enum CodingKeys: String, CodingKey {
        case id, title, year
        case artistId = "artist_id"
        case albumArtist = "album_artist"
    }
}

struct Track: Codable, FetchableRecord, PersistableRecord, Equatable {
    var id: Int64?
    var stableId: String
    var albumId: Int64?
    var artistId: Int64?
    var title: String
    var trackNo: Int?
    var discNo: Int?
    var durationMs: Int?
    var sampleRate: Int?
    var bitDepth: Int?
    var channels: Int?
    var path: String
    var fileSize: Int64?
    /// Filesystem modification timestamp in microseconds since 1970.
    /// Optional so databases created by older app versions decode safely and
    /// receive a one-time metadata refresh on their next library scan.
    var modificationDate: Int64? = nil
    var replaygainTrackGain: Double?
    var replaygainAlbumGain: Double?
    var replaygainTrackPeak: Double?
    var replaygainAlbumPeak: Double?
    var hasEmbeddedArt: Bool = false
    /// First genre when the tag holds several, trimmed, with ID3v1 numeric
    /// codes such as "(17)" resolved to their names. Nil when untagged.
    /// Like `modificationDate`, these three default to nil so rows from older
    /// databases decode before their one-time tag refresh fills them in.
    var genre: String? = nil
    /// Rounded tempo. Nil when untagged, non-positive or implausible (> 300),
    /// which is what a mis-scaled or garbage BPM frame usually looks like.
    var bpm: Int? = nil
    /// Four-digit year from the track's own date/year tag. Nil when unknown.
    var year: Int? = nil
    /// What on-device listening to ten seconds from the middle of the file
    /// found (`AudioAnalyzer`), for songs whose tags say nothing about how
    /// they sound. Loudness, 0 quiet ... 1 loud.
    var analyzedEnergy: Double? = nil
    /// Where the sound's weight sits in the spectrum, 0 dark ... 1 bright.
    var analyzedBrightness: Double? = nil
    /// A tempo estimate in BPM from how regularly notes start. Nil when the
    /// analysis was not sure of it - rubato, ambient, speech.
    var analyzedTempo: Double? = nil
    /// When the file was analysed, in seconds since 1970; nil until it is.
    /// Set even when the file could not be read, so it is not tried again
    /// until it changes: a changed file is re-parsed into a row without it.
    var analyzedAt: Int64? = nil
    /// A cover image found next to the file (cover.jpg, folder.png...) for a
    /// song with no embedded art; nil when it has its own or none was found.
    /// Set by the scan (`FolderArtworkIndex`) and read by ArtworkManager.
    var artworkPath: String? = nil

    /// Whether the song has a cover of any kind - embedded or from its folder.
    /// What every "pick a track whose cover to show" check should ask.
    var hasArtwork: Bool { hasEmbeddedArt || artworkPath != nil }
    
    static let databaseTableName = "track"
    
    nonisolated(unsafe) static let artist = belongsTo(Artist.self)
    nonisolated(unsafe) static let album = belongsTo(Album.self)
    
    enum CodingKeys: String, CodingKey {
        case id, title, path
        case stableId = "stable_id"
        case albumId = "album_id"
        case artistId = "artist_id"
        case trackNo = "track_no"
        case discNo = "disc_no"
        case durationMs = "duration_ms"
        case sampleRate = "sample_rate"
        case bitDepth = "bit_depth"
        case channels, fileSize = "file_size"
        case modificationDate = "modification_date"
        case replaygainTrackGain = "replaygain_track_gain"
        case replaygainAlbumGain = "replaygain_album_gain"
        case replaygainTrackPeak = "replaygain_track_peak"
        case replaygainAlbumPeak = "replaygain_album_peak"
        case hasEmbeddedArt = "has_embedded_art"
        case genre, bpm, year
        case analyzedEnergy = "analyzed_energy"
        case analyzedBrightness = "analyzed_brightness"
        case analyzedTempo = "analyzed_tempo"
        case analyzedAt = "analyzed_at"
        case artworkPath = "artwork_path"
    }
}

struct Favorite: Codable, FetchableRecord, PersistableRecord {
    var trackStableId: String
    
    static let databaseTableName = "favorite"
    
    enum CodingKeys: String, CodingKey {
        case trackStableId = "track_stable_id"
    }
}

struct Playlist: Codable, FetchableRecord, PersistableRecord {
    var id: Int64?
    var slug: String
    var title: String
    var createdAt: Int64
    var updatedAt: Int64
    var lastPlayedAt: Int64
    var folderPath: String? // Path to the folder this playlist syncs with
    var isFolderSynced: Bool // Whether this playlist is synced with a folder
    var lastFolderSync: Int64? // Last time folder sync was performed
    var customCoverImagePath: String? // Custom user-selected cover image

    static let databaseTableName = "playlist"

    nonisolated(unsafe) static let items = hasMany(PlaylistItem.self)

    enum CodingKeys: String, CodingKey {
        case id, slug, title
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case lastPlayedAt = "last_played_at"
        case folderPath = "folder_path"
        case isFolderSynced = "is_folder_synced"
        case lastFolderSync = "last_folder_sync"
        case customCoverImagePath = "custom_cover_image_path"
    }
}

struct PlaylistItem: Codable, FetchableRecord, PersistableRecord {
    var playlistId: Int64
    var position: Int
    var trackStableId: String

    static let databaseTableName = "playlist_item"

    nonisolated(unsafe) static let playlist = belongsTo(Playlist.self)

    enum CodingKeys: String, CodingKey {
        case position
        case playlistId = "playlist_id"
        case trackStableId = "track_stable_id"
    }
}

// MARK: - Graphic EQ & Reverb Models

enum EQPresetType: String, Codable {
    case imported = "imported"    // Imported GraphicEQ with variable bands
    case manual = "manual"        // Manual 16-band EQ
}

/// Acoustic space presets backed by `AVAudioUnitReverbPreset`.
/// Stored in SQLite by stable `rawValue` rather than Apple's integer enum tags.
enum ReverbPreset: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    enum Category: String, CaseIterable, Sendable {
        case room
        case chamber
        case plate
        case hall
        case cathedral
    }

    case smallRoom
    case mediumRoom
    case largeRoom
    case largeRoom2
    case mediumChamber
    case largeChamber
    case plate
    case mediumHall
    case mediumHall2
    case mediumHall3
    case largeHall
    case largeHall2
    case cathedral

    var id: String { rawValue }

    static let defaultPreset: ReverbPreset = .mediumRoom
    static let defaultWetDryMix: Double = 25.0
    static let wetDryMixRange: ClosedRange<Double> = 0.0...100.0

    /// Concise subset of distinct spaces suited for compact pickers or quick presets.
    static let curatedPresets: [ReverbPreset] = [
        .smallRoom,
        .mediumRoom,
        .largeRoom,
        .mediumChamber,
        .plate,
        .mediumHall,
        .largeHall,
        .cathedral
    ]

    var category: Category {
        switch self {
        case .smallRoom, .mediumRoom, .largeRoom, .largeRoom2:
            return .room
        case .mediumChamber, .largeChamber:
            return .chamber
        case .plate:
            return .plate
        case .mediumHall, .mediumHall2, .mediumHall3, .largeHall, .largeHall2:
            return .hall
        case .cathedral:
            return .cathedral
        }
    }

    /// Fallback English display name for UI layers before localization is wired.
    var displayName: String {
        switch self {
        case .smallRoom: return "Small Room"
        case .mediumRoom: return "Medium Room"
        case .largeRoom: return "Large Room"
        case .largeRoom2: return "Large Room II"
        case .mediumChamber: return "Medium Chamber"
        case .largeChamber: return "Large Chamber"
        case .plate: return "Plate"
        case .mediumHall: return "Medium Hall"
        case .mediumHall2: return "Medium Hall II"
        case .mediumHall3: return "Medium Hall III"
        case .largeHall: return "Large Hall"
        case .largeHall2: return "Large Hall II"
        case .cathedral: return "Cathedral"
        }
    }

    /// Suggested `Localizable.strings` key for UI localization.
    var localizationKey: String {
        switch self {
        case .smallRoom: return "reverb_preset_small_room"
        case .mediumRoom: return "reverb_preset_medium_room"
        case .largeRoom: return "reverb_preset_large_room"
        case .largeRoom2: return "reverb_preset_large_room_2"
        case .mediumChamber: return "reverb_preset_medium_chamber"
        case .largeChamber: return "reverb_preset_large_chamber"
        case .plate: return "reverb_preset_plate"
        case .mediumHall: return "reverb_preset_medium_hall"
        case .mediumHall2: return "reverb_preset_medium_hall_2"
        case .mediumHall3: return "reverb_preset_medium_hall_3"
        case .largeHall: return "reverb_preset_large_hall"
        case .largeHall2: return "reverb_preset_large_hall_2"
        case .cathedral: return "reverb_preset_cathedral"
        }
    }
}

struct EQPreset: Codable, FetchableRecord, PersistableRecord, Identifiable {
    var id: Int64?
    var name: String
    var isBuiltIn: Bool
    var isActive: Bool
    var presetType: EQPresetType
    var createdAt: Int64
    var updatedAt: Int64

    static let databaseTableName = "eq_preset"

    nonisolated(unsafe) static let bands = hasMany(EQBand.self)

    enum CodingKeys: String, CodingKey {
        case id, name
        case isBuiltIn = "is_built_in"
        case isActive = "is_active"
        case presetType = "preset_type"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

struct EQBand: Codable, FetchableRecord, PersistableRecord {
    var id: Int64?
    var presetId: Int64
    var frequency: Double
    var gain: Double
    var bandwidth: Double
    var bandIndex: Int

    static let databaseTableName = "eq_band"

    nonisolated(unsafe) static let preset = belongsTo(EQPreset.self)

    enum CodingKeys: String, CodingKey {
        case id, frequency, gain, bandwidth
        case presetId = "preset_id"
        case bandIndex = "band_index"
    }
}

struct EQProfileSnapshot: Codable, Equatable, Hashable, Sendable {
    var eqEnabled: Bool
    var presetId: Int64?
    var globalGain: Double
    var reverbEnabled: Bool
    var reverbPreset: ReverbPreset
    var reverbWetDryMix: Double
}

struct EQSettings: Codable, FetchableRecord, PersistableRecord {
    var id: Int64?
    var isEnabled: Bool
    var activePresetId: Int64?
    var globalGain: Double
    var reverbEnabled: Bool
    var reverbPreset: ReverbPreset
    var reverbWetDryMix: Double
    var autoSwitchByDevice: Bool
    var fallbackProfileJSON: String?
    var updatedAt: Int64

    static let databaseTableName = "eq_settings"

    nonisolated(unsafe) static let activePreset = belongsTo(EQPreset.self, key: "activePresetId")

    enum CodingKeys: String, CodingKey {
        case id
        case isEnabled = "is_enabled"
        case activePresetId = "active_preset_id"
        case globalGain = "global_gain"
        case reverbEnabled = "reverb_enabled"
        case reverbPreset = "reverb_preset"
        case reverbWetDryMix = "reverb_wet_dry_mix"
        case autoSwitchByDevice = "auto_switch_by_device"
        case fallbackProfileJSON = "fallback_profile_json"
        case updatedAt = "updated_at"
    }

    init(
        id: Int64? = nil,
        isEnabled: Bool,
        activePresetId: Int64?,
        globalGain: Double,
        reverbEnabled: Bool = false,
        reverbPreset: ReverbPreset = .defaultPreset,
        reverbWetDryMix: Double = ReverbPreset.defaultWetDryMix,
        autoSwitchByDevice: Bool = false,
        fallbackProfileJSON: String? = nil,
        updatedAt: Int64
    ) {
        self.id = id
        self.isEnabled = isEnabled
        self.activePresetId = activePresetId
        self.globalGain = globalGain
        self.reverbEnabled = reverbEnabled
        self.reverbPreset = reverbPreset
        self.reverbWetDryMix = min(max(reverbWetDryMix, ReverbPreset.wetDryMixRange.lowerBound), ReverbPreset.wetDryMixRange.upperBound)
        self.autoSwitchByDevice = autoSwitchByDevice
        self.fallbackProfileJSON = fallbackProfileJSON
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(Int64.self, forKey: .id)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        activePresetId = try container.decodeIfPresent(Int64.self, forKey: .activePresetId)
        globalGain = try container.decodeIfPresent(Double.self, forKey: .globalGain) ?? 0.0
        reverbEnabled = try container.decodeIfPresent(Bool.self, forKey: .reverbEnabled) ?? false
        if let rawPreset = try container.decodeIfPresent(String.self, forKey: .reverbPreset),
           let parsedPreset = ReverbPreset(rawValue: rawPreset) {
            reverbPreset = parsedPreset
        } else {
            reverbPreset = .defaultPreset
        }
        let rawMix = try container.decodeIfPresent(Double.self, forKey: .reverbWetDryMix) ?? ReverbPreset.defaultWetDryMix
        reverbWetDryMix = min(max(rawMix, ReverbPreset.wetDryMixRange.lowerBound), ReverbPreset.wetDryMixRange.upperBound)
        autoSwitchByDevice = try container.decodeIfPresent(Bool.self, forKey: .autoSwitchByDevice) ?? false
        fallbackProfileJSON = try container.decodeIfPresent(String.self, forKey: .fallbackProfileJSON)
        updatedAt = try container.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? Int64(Date().timeIntervalSince1970)
    }

    var fallbackProfile: EQProfileSnapshot? {
        get {
            guard let fallbackProfileJSON, let data = fallbackProfileJSON.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(EQProfileSnapshot.self, from: data)
        }
        set {
            guard let newValue,
                  let data = try? JSONEncoder().encode(newValue),
                  let json = String(data: data, encoding: .utf8) else {
                fallbackProfileJSON = nil
                return
            }
            fallbackProfileJSON = json
        }
    }
}

// MARK: - Per-Device Auto-Switching EQ Models

/// Platform-independent classification of audio output routes used for per-device EQ matching.
enum AudioOutputPortKind: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case builtInSpeaker = "built_in_speaker"
    case builtInReceiver = "built_in_receiver"
    case headphones = "headphones"
    case bluetoothA2DP = "bluetooth_a2dp"
    case bluetoothLE = "bluetooth_le"
    case bluetoothHFP = "bluetooth_hfp"
    case usbAudio = "usb_audio"
    case carAudio = "car_audio"
    case airPlay = "airplay"
    case lineOut = "line_out"
    case hdmi = "hdmi"
    case other = "other"

    var id: String { rawValue }

    /// Standard output categories seeded into the device list so users can configure
    /// rules before any external hardware is connected.
    static let standardSelectableKinds: [AudioOutputPortKind] = [
        .builtInSpeaker,
        .headphones,
        .bluetoothA2DP,
        .usbAudio,
        .carAudio,
        .airPlay,
        .lineOut,
        .hdmi
    ]

    var isBuiltIn: Bool {
        self == .builtInSpeaker || self == .builtInReceiver
    }

    var displayName: String {
        switch self {
        case .builtInSpeaker: return "Built-in Speaker"
        case .builtInReceiver: return "Earpiece"
        case .headphones: return "Wired Headphones"
        case .bluetoothA2DP: return "Bluetooth Audio"
        case .bluetoothLE: return "Bluetooth LE Audio"
        case .bluetoothHFP: return "Bluetooth Hands-Free"
        case .usbAudio: return "USB Audio / DAC"
        case .carAudio: return "CarPlay / Car Audio"
        case .airPlay: return "AirPlay"
        case .lineOut: return "Line Out"
        case .hdmi: return "HDMI"
        case .other: return "Other Audio Device"
        }
    }

    var sfSymbolName: String {
        switch self {
        case .builtInSpeaker: return "iphone"
        case .builtInReceiver: return "ear"
        case .headphones: return "headphones"
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: return "airpodspro"
        case .usbAudio: return "cable.connector"
        case .carAudio: return "car.fill"
        case .airPlay: return "airplayaudio"
        case .lineOut: return "hifispeaker.fill"
        case .hdmi: return "tv.fill"
        case .other: return "speaker.wave.2.fill"
        }
    }
}

/// Whether a device entry matches one named/UID device or any device of a given output port kind.
enum DeviceMatchScope: String, Codable, Hashable, Sendable {
    case specificDevice = "specific_device"
    case portType = "port_type"
}

/// Live audio output currently reported by `AVAudioSession`.
struct ConnectedAudioOutput: Equatable, Hashable, Sendable {
    let uid: String
    let name: String
    let portKind: AudioOutputPortKind
    let rawPortType: String
}

/// A remembered, pre-seeded, or manually added audio output device that can be selected
/// for per-device EQ rules even while disconnected.
struct EQAudioDevice: Codable, FetchableRecord, PersistableRecord, Identifiable, Hashable, Sendable {
    var id: Int64?
    var deviceKey: String
    var name: String
    var portKind: AudioOutputPortKind
    var matchScope: DeviceMatchScope
    var portUID: String?
    var isCustom: Bool
    var lastConnectedAt: Int64?
    var createdAt: Int64
    var updatedAt: Int64

    static let databaseTableName = "eq_audio_device"

    nonisolated(unsafe) static let profile = hasOne(EQDeviceProfile.self, key: "deviceId")

    enum CodingKeys: String, CodingKey {
        case id
        case deviceKey = "device_key"
        case name
        case portKind = "port_kind"
        case matchScope = "match_scope"
        case portUID = "port_uid"
        case isCustom = "is_custom"
        case lastConnectedAt = "last_connected_at"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    static func normalizedName(_ raw: String) -> String {
        raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    static func makeDeviceKey(
        matchScope: DeviceMatchScope,
        portKind: AudioOutputPortKind,
        name: String
    ) -> String {
        switch matchScope {
        case .portType:
            return "port:\(portKind.rawValue)"
        case .specificDevice:
            return "device:\(portKind.rawValue):\(normalizedName(name))"
        }
    }
}

/// Saved EQ & Reverb profile automatically applied when its associated `EQAudioDevice` connects.
struct EQDeviceProfile: Codable, FetchableRecord, PersistableRecord, Identifiable, Hashable, Sendable {
    var id: Int64?
    var deviceId: Int64
    var isEnabled: Bool
    var eqEnabled: Bool
    var presetId: Int64?
    var globalGain: Double
    var reverbEnabled: Bool
    var reverbPreset: ReverbPreset
    var reverbWetDryMix: Double
    var createdAt: Int64
    var updatedAt: Int64

    static let databaseTableName = "eq_device_profile"

    nonisolated(unsafe) static let device = belongsTo(EQAudioDevice.self, key: "deviceId")
    nonisolated(unsafe) static let preset = belongsTo(EQPreset.self, key: "presetId")

    enum CodingKeys: String, CodingKey {
        case id
        case deviceId = "device_id"
        case isEnabled = "is_enabled"
        case eqEnabled = "eq_enabled"
        case presetId = "preset_id"
        case globalGain = "global_gain"
        case reverbEnabled = "reverb_enabled"
        case reverbPreset = "reverb_preset"
        case reverbWetDryMix = "reverb_wet_dry_mix"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    init(
        id: Int64? = nil,
        deviceId: Int64,
        isEnabled: Bool = true,
        eqEnabled: Bool = true,
        presetId: Int64? = nil,
        globalGain: Double = 0.0,
        reverbEnabled: Bool = false,
        reverbPreset: ReverbPreset = .defaultPreset,
        reverbWetDryMix: Double = ReverbPreset.defaultWetDryMix,
        createdAt: Int64,
        updatedAt: Int64
    ) {
        self.id = id
        self.deviceId = deviceId
        self.isEnabled = isEnabled
        self.eqEnabled = eqEnabled
        self.presetId = presetId
        self.globalGain = globalGain
        self.reverbEnabled = reverbEnabled
        self.reverbPreset = reverbPreset
        self.reverbWetDryMix = min(max(reverbWetDryMix, ReverbPreset.wetDryMixRange.lowerBound), ReverbPreset.wetDryMixRange.upperBound)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(Int64.self, forKey: .id)
        deviceId = try container.decode(Int64.self, forKey: .deviceId)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        eqEnabled = try container.decodeIfPresent(Bool.self, forKey: .eqEnabled) ?? true
        presetId = try container.decodeIfPresent(Int64.self, forKey: .presetId)
        globalGain = try container.decodeIfPresent(Double.self, forKey: .globalGain) ?? 0.0
        reverbEnabled = try container.decodeIfPresent(Bool.self, forKey: .reverbEnabled) ?? false
        if let rawPreset = try container.decodeIfPresent(String.self, forKey: .reverbPreset),
           let parsedPreset = ReverbPreset(rawValue: rawPreset) {
            reverbPreset = parsedPreset
        } else {
            reverbPreset = .defaultPreset
        }
        let rawMix = try container.decodeIfPresent(Double.self, forKey: .reverbWetDryMix) ?? ReverbPreset.defaultWetDryMix
        reverbWetDryMix = min(max(rawMix, ReverbPreset.wetDryMixRange.lowerBound), ReverbPreset.wetDryMixRange.upperBound)
        createdAt = try container.decodeIfPresent(Int64.self, forKey: .createdAt) ?? Int64(Date().timeIntervalSince1970)
        updatedAt = try container.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? Int64(Date().timeIntervalSince1970)
    }

    var snapshot: EQProfileSnapshot {
        EQProfileSnapshot(
            eqEnabled: eqEnabled,
            presetId: presetId,
            globalGain: globalGain,
            reverbEnabled: reverbEnabled,
            reverbPreset: reverbPreset,
            reverbWetDryMix: reverbWetDryMix
        )
    }
}

/// A track paired with its position and a ForEach-safe unique row ID.
///
/// Queues and playlists may contain the same track more than once. Using the
/// bare stableId as a ForEach identifier then produces duplicate IDs, which
/// UICollectionView rejects at runtime ("invalid number of items in section")
/// when the List animates an update.
struct IdentifiedTrackRow {
    let index: Int
    let track: Track
    let rowId: String
}

extension Array where Element == Track {
    /// Rows for a SwiftUI ForEach that stay unique even when the same track
    /// appears multiple times: repeat occurrences get "#n" appended to their ID.
    func uniquelyIdentifiedRows() -> [IdentifiedTrackRow] {
        var occurrences: [String: Int] = [:]
        return enumerated().map { index, track in
            let n = occurrences[track.stableId, default: 0]
            occurrences[track.stableId] = n + 1
            let rowId = n == 0 ? track.stableId : "\(track.stableId)#\(n)"
            return IdentifiedTrackRow(index: index, track: track, rowId: rowId)
        }
    }
}
