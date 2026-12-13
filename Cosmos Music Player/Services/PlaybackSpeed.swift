//
//  PlaybackSpeed.swift
//  Cosmos Music Player
//
//  Playback speed: the range the player offers, where the choice is stored,
//  how it is written out, and the small observable the speed controls watch.
//

import Foundation
import AVFoundation
import Combine

/// The playback speeds the player offers, and how the choice is stored and
/// shown.
///
/// Stored on its own key rather than in `CosmosPlayerState`:
/// `PlayerEngine.savePlayerState()` rewrites that whole dictionary from a fixed
/// list of keys, so anything not on the list would be wiped by the next
/// periodic save. PlayerEngine reads it synchronously when it is created, so a
/// cold launch from CarPlay, Siri or the Resume Playback shortcut plays at the
/// chosen speed too. `-cosmos.playbackRate 1.5` on a debug launch overrides it.
enum PlaybackSpeed {
    static let storageKey = "cosmos.playbackRate"
    static let range: ClosedRange<Double> = 0.5...2.0
    static let step: Double = 0.05
    static let normal: Double = 1
    /// One tap away in the speed sheet.
    static let presets: [Double] = [0.75, 1, 1.25, 1.5, 2]

    /// Clamped to the range and snapped to the step. A slider hands back
    /// values like 1.2500000000000002; stored as is, that would never compare
    /// equal to a preset, nor read as normal speed at 1.
    static func normalized(_ value: Double) -> Double {
        guard value.isFinite else { return normal }
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        let snapped = (clamped / step).rounded() * step
        return (snapped * 100).rounded() / 100
    }

    static func isNormal(_ value: Double) -> Bool {
        abs(value - normal) < 0.001
    }

    /// The saved speed; normal when none was ever chosen.
    static var saved: Double {
        // 0 when the key is missing, which no valid speed can be.
        let stored = UserDefaults.standard.double(forKey: storageKey)
        return stored > 0 ? normalized(stored) : normal
    }

    static func save(_ value: Double) {
        if isNormal(value) {
            UserDefaults.standard.removeObject(forKey: storageKey)
        } else {
            UserDefaults.standard.set(value, forKey: storageKey)
        }
    }

    /// "1.25×", in the listener's own number format ("1,25×" in French).
    static func label(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    /// What VoiceOver reads: "Normal" at 1x, "1.25 times" otherwise, rather
    /// than the multiplication sign.
    static func spokenLabel(_ value: Double) -> String {
        guard !isNormal(value) else { return Localized.playbackSpeedNormal }
        let number = value.formatted(.number.precision(.fractionLength(0...2)))
        return String(format: Localized.playbackSpeedSpokenFormat, number)
    }

    /// Whether `AVAudioUnitTimePitch` can be put in a graph carrying `format`.
    ///
    /// Mono and stereo float PCM only - the same limit the reverb unit has.
    /// Surround tracks are left out of the speed chain rather than risk a
    /// connection the unit refuses at render time, and simply play at normal
    /// speed. `nil` means "not known yet", which never rules the unit out.
    nonisolated static func timePitchSupports(_ format: AVAudioFormat?) -> Bool {
        guard let format else { return true }
        return format.commonFormat == .pcmFormatFloat32
            && (format.channelCount == 1 || format.channelCount == 2)
    }
}

/// The speed controls' view of the playback speed.
///
/// Its own object for the same reason `PlaybackProgress` is: PlayerEngine is
/// observed by every list row that marks the song playing, and a slider drag
/// publishes a few dozen speeds in a second. Only the player's speed button,
/// the label under the progress bar and the speed sheet watch this.
///
/// Written only by PlayerEngine (`setPlaybackSpeed(_:)` and the per-track
/// availability check); views read it and call PlayerEngine to change it.
@MainActor
final class PlaybackSpeedState: ObservableObject {
    /// The speed the listener chose. Kept while a track cannot use it, so the
    /// next track that can plays at it again.
    @Published var speed: Double

    /// Whether the loaded track can change speed at all. False for DSD sent to
    /// a DAC over DoP - any processing breaks the DSD markers and the DAC plays
    /// noise - and for formats the time-pitch unit cannot take (surround).
    @Published var isAvailable = true

    init(speed: Double) {
        self.speed = speed
    }

    /// The speed the audio is actually playing at.
    var effective: Double {
        isAvailable ? speed : PlaybackSpeed.normal
    }
}
