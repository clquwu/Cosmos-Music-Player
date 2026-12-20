//
//  EQManager.swift
//  Cosmos Music Player
//
//  Graphic equalizer management service
//

import Foundation
import AVFoundation
import GRDB

// Helper extension for rounding doubles
extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let divisor = pow(10.0, Double(places))
        return (self * divisor).rounded() / divisor
    }
}

extension ReverbPreset {
    var avPreset: AVAudioUnitReverbPreset {
        switch self {
        case .smallRoom: return .smallRoom
        case .mediumRoom: return .mediumRoom
        case .largeRoom: return .largeRoom
        case .largeRoom2: return .largeRoom2
        case .mediumChamber: return .mediumChamber
        case .largeChamber: return .largeChamber
        case .plate: return .plate
        case .mediumHall: return .mediumHall
        case .mediumHall2: return .mediumHall2
        case .mediumHall3: return .mediumHall3
        case .largeHall: return .largeHall
        case .largeHall2: return .largeHall2
        case .cathedral: return .cathedral
        }
    }
}

extension AudioOutputPortKind {
    init(avPort: AVAudioSession.Port) {
        switch avPort {
        case .builtInSpeaker:
            self = .builtInSpeaker
        case .builtInReceiver:
            self = .builtInReceiver
        case .headphones:
            self = .headphones
        case .bluetoothA2DP:
            self = .bluetoothA2DP
        case .bluetoothLE:
            self = .bluetoothLE
        case .bluetoothHFP:
            self = .bluetoothHFP
        case .usbAudio:
            self = .usbAudio
        case .carAudio:
            self = .carAudio
        case .airPlay:
            self = .airPlay
        case .lineOut:
            self = .lineOut
        case .HDMI:
            self = .hdmi
        default:
            self = .other
        }
    }
}

@MainActor
class EQManager: ObservableObject {
    static let shared = EQManager()

    @Published var isEnabled: Bool = false {
        didSet {
            guard !isLoadingSettings else { return }
            if isEnabled != oldValue {
                applyEQSettings()
                saveSettings()
            }
        }
    }

    @Published var currentPreset: EQPreset? {
        didSet {
            guard !isLoadingSettings else { return }
            if currentPreset?.id != oldValue?.id {
                applyEQSettings()
                saveSettings()
            }
        }
    }

    @Published var globalGain: Double = 0.0 {
        didSet {
            guard !isLoadingSettings else { return }
            if abs(globalGain - oldValue) > 0.01 {
                applyGlobalGain()
                saveSettings()
            }
        }
    }

    /// Independent toggle for the reverb effect so it can be used with or without Graphic EQ.
    @Published var reverbEnabled: Bool = false {
        didSet {
            guard !isLoadingSettings else { return }
            if reverbEnabled != oldValue {
                applyReverbSettings()
                saveSettings()
            }
        }
    }

    /// Acoustic room/hall preset applied to `AVAudioUnitReverb`.
    @Published var reverbPreset: ReverbPreset = .defaultPreset {
        didSet {
            guard !isLoadingSettings else { return }
            if reverbPreset != oldValue {
                applyReverbSettings(forceReloadPreset: true)
                saveSettings()
            }
        }
    }

    /// Reverb wet/dry balance in percentage (`0...100`, where `0` is fully dry and `100` is fully wet).
    @Published var reverbWetDryMix: Double = ReverbPreset.defaultWetDryMix {
        didSet {
            let clamped = Self.clampedWetDryMix(reverbWetDryMix)
            if clamped != reverbWetDryMix {
                reverbWetDryMix = clamped
                return
            }
            guard !isLoadingSettings else { return }
            if abs(reverbWetDryMix - oldValue) > 0.01 {
                applyReverbSettings()
                saveSettings()
            }
        }
    }

    @Published var availablePresets: [EQPreset] = []

    // MARK: - Per-Device Auto-Switching Published State

    /// Master toggle: when enabled, EQ & Reverb automatically switch whenever
    /// a matching audio output device connects (and restore fallback settings on unmapped outputs).
    @Published var autoSwitchByDevice: Bool = false {
        didSet {
            guard !isLoadingSettings else { return }
            if autoSwitchByDevice != oldValue {
                if autoSwitchByDevice {
                    evaluateAutoSwitchForCurrentOutput(forceApply: true)
                } else {
                    activeMatchedDevice = nil
                    activeDeviceProfile = nil
                    fallbackProfile = nil
                }
                saveSettings()
            }
        }
    }

    /// Live active audio output reported by `AVAudioSession`.
    @Published private(set) var connectedOutput: ConnectedAudioOutput?

    /// All known audio output devices (previously connected hardware, manually pre-added devices,
    /// and standard output categories) selectable even when not currently connected.
    @Published private(set) var knownDevices: [EQAudioDevice] = []

    /// Saved per-device EQ & Reverb rules.
    @Published private(set) var deviceProfiles: [EQDeviceProfile] = []

    /// The device entry whose rule is currently applied via auto-switch, if any.
    @Published private(set) var activeMatchedDevice: EQAudioDevice?

    /// The active per-device profile currently applied via auto-switch, if any.
    @Published private(set) var activeDeviceProfile: EQDeviceProfile?

    /// Specific named devices (remembered from past connections or manually pre-added).
    var specificDevices: [EQAudioDevice] {
        knownDevices.filter { $0.matchScope == .specificDevice }
    }

    /// Standard built-in / generic output categories selectable before any device is connected.
    var standardOutputCategories: [EQAudioDevice] {
        knownDevices.filter { $0.matchScope == .portType }
    }

    /// True when a per-device profile is active and the user has tweaked EQ/Reverb
    /// away from that device's saved settings.
    var hasUnsavedActiveDeviceChanges: Bool {
        guard let activeDeviceProfile else { return false }
        let live = currentProfileSnapshot()
        let saved = activeDeviceProfile.snapshot
        return live.eqEnabled != saved.eqEnabled
            || live.presetId != saved.presetId
            || abs(live.globalGain - saved.globalGain) > 0.05
            || live.reverbEnabled != saved.reverbEnabled
            || live.reverbPreset != saved.reverbPreset
            || abs(live.reverbWetDryMix - saved.reverbWetDryMix) > 0.5
    }

    /// True when either the graphic EQ or reverb effect needs processing in the audio graph.
    var hasActiveEffects: Bool {
        isEnabled || reverbEnabled
    }

    // Runtime EQ data used by both AVAudioEngine and SFBAudioEngine backends
    private var eqFrequencies: [Double] = []
    private var eqGains: [Double] = []
    private var eqBandwidths: [Double] = []

    // Public getters for SFBAudioEngine integration
    var currentEQFrequencies: [Double] { eqFrequencies }
    var currentEQGains: [Double] { eqGains }
    var currentEQBandwidths: [Double] { eqBandwidths }

    let databaseManager = DatabaseManager.shared
    private var audioEngine: AVAudioEngine?
    private var eqNode: AVAudioUnitEQ?
    private var reverbNode: AVAudioUnitReverb?
    private var appliedReverbPreset: ReverbPreset?

    private var isLoadingSettings = false
    private var fallbackProfile: EQProfileSnapshot?
    private nonisolated(unsafe) var routeChangeObserver: NSObjectProtocol?
    private var hasCompletedInitialLoad = false
    private var latestSettingsToSave: EQSettings?
    private var saveSettingsTask: Task<Void, Never>?

    /// Where the live node sits in the native graph, remembered so a rebuilt
    /// node can be put back exactly where the old one was.
    private var eqGraphInputNode: AVAudioNode?
    private var eqGraphOutputNode: AVAudioNode?
    private var eqGraphFormat: AVAudioFormat?

    /// AVAudioUnitEQ's band count is fixed at construction, so PlayerEngine
    /// has to stop the engine, let us swap the node, and re-schedule the
    /// playing track around it. Set by PlayerEngine; see
    /// `nativeEQNodeNeedsRebuild`.
    var onNativeEQGraphRebuildNeeded: (() -> Void)?

    /// iOS supports more, but AVAudioUnitEQ becomes unreliable well before
    /// its documented ceiling - keep the same safe cap everywhere.
    private static let maxSafeBands = 16

    private init() {
        startObservingAudioRoutes()
        loadInitialState()
    }

    deinit {
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
    }

    // MARK: - Audio Engine Integration

    nonisolated static func clampedWetDryMix(_ value: Double) -> Double {
        guard value.isFinite else { return ReverbPreset.defaultWetDryMix }
        return min(max(value, ReverbPreset.wetDryMixRange.lowerBound), ReverbPreset.wetDryMixRange.upperBound)
    }

    /// `AVAudioUnitReverb` (AUReverb2) supports mono and stereo standard Float32 inputs only.
    /// Multi-channel (>2ch) or non-standard tracks bypass the reverb node to avoid graph connection exceptions.
    nonisolated static func formatSupportsReverb(_ format: AVAudioFormat?) -> Bool {
        guard let format else { return true }
        return format.commonFormat == .pcmFormatFloat32
            && !format.isInterleaved
            && format.sampleRate.isFinite
            && format.sampleRate > 0
            && (format.channelCount == 1 || format.channelCount == 2)
    }

    private var reverbIsWiredInGraph = false

    /// Output format to use when connecting `AVAudioUnitReverb` downstream.
    /// Mono inputs expand to stereo through AUReverb2 so downstream connections stay stereo.
    nonisolated static func reverbOutputFormat(for inputFormat: AVAudioFormat?) -> AVAudioFormat? {
        guard let inputFormat else { return nil }
        if inputFormat.channelCount == 1 {
            return AVAudioFormat(standardFormatWithSampleRate: inputFormat.sampleRate, channels: 2)
        }
        return inputFormat
    }

    func setAudioEngine(_ engine: AVAudioEngine?) {
        audioEngine = engine
        // The old nodes belonged to the old engine; their recorded insertion
        // points are meaningless against a replacement graph.
        eqGraphInputNode = nil
        eqGraphOutputNode = nil
        eqGraphFormat = nil
        reverbIsWiredInGraph = false
        if engine == nil {
            eqNode = nil
            reverbNode = nil
            appliedReverbPreset = nil
            return
        }
        setupEQNode()
        setupReverbNode()
    }

    /// How many bands the node should have for the preset currently loaded.
    private var desiredBandCount: Int {
        eqFrequencies.isEmpty
            ? Self.maxSafeBands
            : min(eqFrequencies.count, Self.maxSafeBands)
    }

    /// True when the live node is too small for the current preset.
    ///
    /// The node is built once, sized for whatever preset happened to be loaded
    /// at the time - which is the preset active on the session's first native
    /// playback, or 16 bands when EQ was off. `configureEQBands()` then had to
    /// squeeze every later preset into that fixed count, and its
    /// more-bands-than-slots branch *averages* neighbouring bands together: a
    /// 10-band preset selected after a 5-band one was silently played as five
    /// smeared bands for the rest of the session while the UI drew the real
    /// curve.
    ///
    /// Deliberately one-directional. Fewer input bands than slots is already
    /// handled correctly - `configureEQBands()` maps them one-to-one and
    /// bypasses the remainder - so shrinking the node would be pure churn on
    /// a live audio graph. And because the target is capped at
    /// `maxSafeBands`, a 31-band preset asks for 16 and is satisfied by a
    /// 16-band node; it is still averaged down to 16, which is the iOS limit
    /// rather than a bug.
    var nativeEQNodeNeedsRebuild: Bool {
        guard let eqNode else { return false }
        if !eqFrequencies.isEmpty && desiredBandCount > eqNode.bands.count {
            return true
        }
        if reverbEnabled && !reverbIsWiredInGraph && eqGraphInputNode != nil && Self.formatSupportsReverb(eqGraphFormat) {
            return true
        }
        return false
    }

    /// Swaps in a node sized for the current preset and restores its place in
    /// the graph. The caller must have stopped the engine first - PlayerEngine
    /// does that in `rebuildNativeEQGraph()`, which also re-schedules the
    /// playing track afterwards.
    func rebuildNativeEQNode() {
        guard audioEngine != nil, eqNode != nil else { return }

        let input = eqGraphInputNode
        let output = eqGraphOutputNode
        let format = eqGraphFormat

        setupEQNode()
        if reverbNode == nil || !(audioEngine?.attachedNodes.contains(where: { $0 === reverbNode }) ?? false) {
            setupReverbNode()
        }

        // setupEQNode() only attaches. Without this the graph is left with the
        // player node wired to nothing and playback goes silent.
        if let input, let output {
            insertEQIntoAudioGraph(between: input, and: output, format: format)
        }
    }

    private func setupEQNode() {
        guard let audioEngine = audioEngine else { return }

        // Detach whatever was there before. Every call used to build and
        // attach another node without removing the previous one, so repeated
        // setup left orphans attached to the engine.
        if let previousNode = eqNode {
            if audioEngine.attachedNodes.contains(previousNode) {
                audioEngine.disconnectNodeOutput(previousNode)
                audioEngine.disconnectNodeInput(previousNode)
                audioEngine.detach(previousNode)
            }
            eqNode = nil
        }

        let maxSafeBands = Self.maxSafeBands
        let requestedBands = desiredBandCount

        print("🎛️ Original bands: \(eqFrequencies.count), requesting: \(requestedBands) (limited to \(maxSafeBands))")

        eqNode = AVAudioUnitEQ(numberOfBands: requestedBands)
        guard let eqNode = eqNode else { return }

        let actualBands = eqNode.bands.count
        print("🎛️ Requested \(requestedBands) bands for GraphicEQ preset, iOS created \(actualBands) bands")

        // Configure bands if we have frequency data
        if !eqFrequencies.isEmpty {
            configureEQBands()
            if eqFrequencies.count > maxSafeBands {
                print("⚠️ GraphicEQ preset has \(eqFrequencies.count) bands, reduced to \(actualBands) bands (iOS limit)")
            } else {
                print("✅ Using \(actualBands) bands from GraphicEQ preset")
            }
        } else {
            // Default configuration for empty presets
            for i in 0..<actualBands {
                let band = eqNode.bands[i]
                band.frequency = Float(1000 * pow(2.0, Double(i - actualBands/2)))
                band.gain = 0.0
                band.bandwidth = 1.0
                band.filterType = .parametric
                band.bypass = true
            }
        }

        // Attach the EQ node
        audioEngine.attach(eqNode)

        print("✅ EQ node created with \(actualBands) bands")

        // Reconcile the brand-new node with `isEnabled`. Neither half of this
        // is implied by the band configuration above:
        //
        // - A fresh AVAudioUnitEQ starts at globalGain 0, and only
        //   applyGlobalGain() ever writes the preamp. Skipping applyEQSettings()
        //   below therefore lost the saved preamp on every rebuild that already
        //   had band data - most visibly on the Opus/DSD -> FLAC transition,
        //   which rebuilds the whole graph through resetAudioEngineForNative().
        // - configureEQBands() un-bypasses whatever it maps regardless of the
        //   toggle, so a node built while EQ is switched off used to come up
        //   audibly applying the last preset.
        //
        // Set the node directly rather than calling applyGlobalGain(): that
        // also pokes SFBAudioEngineManager, which has nothing to do with
        // building the native graph.
        if isEnabled {
            eqNode.globalGain = Float(globalGain)
        } else {
            // Disabling EQ disables the preamp with it - same as applyEQSettings().
            eqNode.globalGain = 0.0
            eqNode.bands.forEach { $0.bypass = true }
        }

        // Only reach for the database when we have no band data yet. Calling
        // this unconditionally made every rebuild re-load the preset it was
        // just rebuilt for - the branch above has already configured the node
        // from the bands we hold.
        if isEnabled && eqFrequencies.isEmpty {
            applyEQSettings()
        }
    }

    private func setupReverbNode() {
        guard let audioEngine = audioEngine else { return }

        if let previousReverb = reverbNode {
            if audioEngine.attachedNodes.contains(previousReverb) {
                audioEngine.disconnectNodeOutput(previousReverb)
                audioEngine.disconnectNodeInput(previousReverb)
                audioEngine.detach(previousReverb)
            }
            reverbNode = nil
            appliedReverbPreset = nil
        }

        let node = AVAudioUnitReverb()
        node.loadFactoryPreset(reverbPreset.avPreset)
        node.wetDryMix = Float(reverbWetDryMix)
        node.bypass = !reverbEnabled

        audioEngine.attach(node)
        reverbNode = node
        appliedReverbPreset = reverbPreset

        print("✅ Reverb node created (enabled=\(reverbEnabled), preset=\(reverbPreset.rawValue), wetDryMix=\(reverbWetDryMix)%)")
    }

    func insertEQIntoAudioGraph(
        between inputNode: AVAudioNode,
        and outputNode: AVAudioNode,
        format: AVAudioFormat?,
        includeReverb: Bool = true
    ) {
        guard let audioEngine = audioEngine, let eqNode = eqNode else { return }

        // Remembered so a band-count or reverb rebuild can put the replacement
        // node back in the same place without PlayerEngine having to describe
        // the graph again.
        eqGraphInputNode = inputNode
        eqGraphOutputNode = outputNode
        eqGraphFormat = format
        reverbIsWiredInGraph = false

        // Disconnect existing connections cleanly before rebuilding the chain.
        audioEngine.disconnectNodeInput(outputNode)
        audioEngine.disconnectNodeInput(eqNode)
        audioEngine.disconnectNodeOutput(eqNode)
        if let reverbNode, audioEngine.attachedNodes.contains(reverbNode) {
            audioEngine.disconnectNodeInput(reverbNode)
            audioEngine.disconnectNodeOutput(reverbNode)
        }

        // Normalize 1ch/2ch standard Float32 format so non-standard channel
        // layouts on Hi-Res FLAC/ALAC files don't trip AudioUnit format checks.
        let connectionFormat: AVAudioFormat?
        if let format,
           format.commonFormat == .pcmFormatFloat32,
           !format.isInterleaved,
           (format.channelCount == 1 || format.channelCount == 2),
           format.channelLayout != nil {
            connectionFormat = AVAudioFormat(
                standardFormatWithSampleRate: format.sampleRate,
                channels: format.channelCount
            ) ?? format
        } else {
            connectionFormat = format
        }

        // Connect: input -> EQ (wrapped in ObjCExceptionCatcher so a format
        // rejection never aborts the process)
        do {
            try ObjCExceptionCatcher.tryCatch {
                audioEngine.connect(inputNode, to: eqNode, format: connectionFormat)
            }
        } catch {
            print("⚠️ EQ input connection failed (\(error.localizedDescription)) - bypassing EQ directly to output")
            try? ObjCExceptionCatcher.tryCatch {
                audioEngine.disconnectNodeInput(eqNode)
                audioEngine.disconnectNodeOutput(inputNode)
                audioEngine.connect(inputNode, to: outputNode, format: format)
            }
            return
        }

        // Only wire AUReverb2 into the graph when Reverb is actually enabled.
        // Leaving AUReverb2 permanently wired into 96 kHz / 192 kHz Hi-Res
        // FLAC/ALAC graphs caused AudioUnitInitialize failures on iOS (#145).
        if reverbEnabled,
           includeReverb,
           let reverbNode,
           audioEngine.attachedNodes.contains(reverbNode),
           Self.formatSupportsReverb(connectionFormat) {
            let reverbOutFormat = Self.reverbOutputFormat(for: connectionFormat)
            do {
                try ObjCExceptionCatcher.tryCatch {
                    audioEngine.connect(eqNode, to: reverbNode, format: connectionFormat)
                    audioEngine.connect(reverbNode, to: outputNode, format: reverbOutFormat)
                }
                reverbIsWiredInGraph = true
                print("✅ EQ + Reverb nodes inserted between \(inputNode) and \(outputNode)")
                return
            } catch {
                print("⚠️ Reverb graph connection failed (\(error.localizedDescription)) - falling back to EQ only")
                try? ObjCExceptionCatcher.tryCatch {
                    audioEngine.disconnectNodeInput(reverbNode)
                    audioEngine.disconnectNodeOutput(reverbNode)
                    audioEngine.disconnectNodeOutput(eqNode)
                    audioEngine.disconnectNodeInput(outputNode)
                }
            }
        }

        // Standard / fallback path: input -> EQ -> output
        do {
            try ObjCExceptionCatcher.tryCatch {
                audioEngine.connect(eqNode, to: outputNode, format: connectionFormat)
            }
            print("✅ EQ node inserted between \(inputNode) and \(outputNode)")
        } catch {
            print("⚠️ EQ output connection failed (\(error.localizedDescription)) - bypassing EQ directly to output")
            try? ObjCExceptionCatcher.tryCatch {
                audioEngine.disconnectNodeInput(eqNode)
                audioEngine.disconnectNodeOutput(eqNode)
                audioEngine.disconnectNodeOutput(inputNode)
                audioEngine.disconnectNodeInput(outputNode)
                audioEngine.connect(inputNode, to: outputNode, format: format)
            }
        }
    }

    // Expose this for PlayerEngine to use when reconfiguring
    var currentEQNode: AVAudioUnitEQ? {
        return eqNode
    }

    var currentReverbNode: AVAudioUnitReverb? {
        return reverbNode
    }

    private func configureEQBands() {
        guard let eqNode = eqNode, !eqFrequencies.isEmpty else { return }

        let availableBands = eqNode.bands.count
        let inputBandCount = eqFrequencies.count

        if inputBandCount <= availableBands {
            // Direct mapping - use exactly what we have
            for i in 0..<inputBandCount {
                let band = eqNode.bands[i]
                band.frequency = Float(eqFrequencies[i])
                band.gain = i < eqGains.count ? Float(eqGains[i]) : 0.0
                let bandwidth = i < eqBandwidths.count ? eqBandwidths[i] : 1.0
                band.bandwidth = Float(max(0.05, min(5.0, bandwidth)))
                band.filterType = .parametric
                band.bypass = false
            }

            // Bypass remaining bands
            for i in inputBandCount..<availableBands {
                eqNode.bands[i].bypass = true
            }

            print("✅ Direct mapping: Using all \(inputBandCount) bands")
        } else {
            // More input bands than available - group and average multiple bands
            print("🔄 Reducing \(inputBandCount) bands to \(availableBands) bands using frequency grouping and averaging")

            let bandsPerGroup = Double(inputBandCount) / Double(availableBands)

            for i in 0..<availableBands {
                // Calculate the range of input bands for this output band
                let startIndex = Int(Double(i) * bandsPerGroup)
                let endIndex = min(Int(Double(i + 1) * bandsPerGroup), inputBandCount)

                // Average the frequencies and gains for this group
                var avgFrequency = 0.0
                var avgGain = 0.0
                var avgBandwidth = 0.0
                var groupSize = 0

                for j in startIndex..<endIndex {
                    if j < eqFrequencies.count && j < eqGains.count {
                        avgFrequency += eqFrequencies[j]
                        avgGain += eqGains[j]
                        avgBandwidth += j < eqBandwidths.count ? eqBandwidths[j] : 1.0
                        groupSize += 1
                    }
                }

                if groupSize > 0 {
                    avgFrequency /= Double(groupSize)
                    avgGain /= Double(groupSize)
                    avgBandwidth /= Double(groupSize)
                }

                let band = eqNode.bands[i]
                band.frequency = Float(avgFrequency)
                band.gain = Float(avgGain)
                band.bandwidth = Float(max(0.05, min(5.0, avgBandwidth)))
                band.filterType = .parametric
                band.bypass = false

                print("  Band \(i): \(avgFrequency.rounded(toPlaces: 1))Hz, \(avgGain.rounded(toPlaces: 1))dB (avg of \(groupSize) bands: \(startIndex)-\(endIndex-1))")
            }

            print("✅ Applied frequency grouping and averaging (\(bandsPerGroup.rounded(toPlaces: 1)) bands per group)")
        }
    }

    private func applyEQSettings() {
        let eqNode = self.eqNode

        if !isEnabled {
            eqNode?.bands.forEach { $0.bypass = true }
            eqNode?.globalGain = 0.0

            SFBAudioEngineManager.shared.updateEQSettings()
            print("🚫 EQ disabled - all bands bypassed")
            return
        }

        guard let preset = currentPreset else {
            // EQ is enabled without a preset: keep bands bypassed and clear any
            // previously loaded preset curve, but preserve Global Gain (issues #131, #137).
            eqFrequencies = []
            eqGains = []
            eqBandwidths = []
            eqNode?.bands.forEach { $0.bypass = true }
            eqNode?.globalGain = Float(globalGain)

            SFBAudioEngineManager.shared.updateEQSettings()
            print("🎛️ EQ enabled without preset - bands bypassed, globalGain=\(globalGain)dB")
            return
        }

        // Apply Global Gain immediately so a slow or failing band fetch at
        // launch never leaves the preamp stuck at 0 dB.
        eqNode?.globalGain = Float(globalGain)

        Task {
            do {
                let bands = try await loadBands(for: preset)
                let sortedBands = bands.sorted { $0.bandIndex < $1.bandIndex }

                await MainActor.run {
                    guard self.isEnabled, self.currentPreset?.id == preset.id else { return }

                    let newFrequencies = sortedBands.map { $0.frequency }
                    let newGains = sortedBands.map { $0.gain }
                    let newBandwidths = sortedBands.map { max(0.05, min(5.0, $0.bandwidth)) }

                    self.eqFrequencies = newFrequencies
                    self.eqGains = newGains
                    self.eqBandwidths = newBandwidths

                    if self.eqNode == nil {
                        print("ℹ️ Stored \(newFrequencies.count) EQ bands for SFBAudioEngine")
                    } else if self.nativeEQNodeNeedsRebuild {
                        // Too few slots for this preset. Reconfiguring in place
                        // would average neighbouring bands together and quietly
                        // play a coarser curve than the one on screen, so ask
                        // PlayerEngine to swap the node instead.
                        print("🎛️ EQ node has \(self.eqNode?.bands.count ?? 0) bands but the preset needs \(self.desiredBandCount) - rebuilding")
                        if let rebuild = self.onNativeEQGraphRebuildNeeded {
                            rebuild()
                        } else {
                            // No engine owner registered; the node is not in a
                            // live graph, so swapping it here is safe.
                            self.rebuildNativeEQNode()
                        }
                    } else {
                        self.configureEQBands()
                        print("✅ Reconfigured existing EQ node with \(newFrequencies.count) input bands")
                    }

                    self.applyGlobalGain()
                }

                print("✅ Applied EQ preset: \(preset.name)")
            } catch {
                print("❌ Failed to apply EQ settings: \(error)")
            }
        }
    }

    private func applyGlobalGain() {
        eqNode?.globalGain = isEnabled ? Float(globalGain) : 0.0

        SFBAudioEngineManager.shared.updateEQSettings()
    }

    private func applyReverbSettings(forceReloadPreset: Bool = false) {
        if let reverbNode {
            if forceReloadPreset || appliedReverbPreset != reverbPreset {
                reverbNode.loadFactoryPreset(reverbPreset.avPreset)
                appliedReverbPreset = reverbPreset
            }
            // Always set wetDryMix after loadFactoryPreset, since factory presets can reset mix level.
            reverbNode.wetDryMix = Float(reverbWetDryMix)
            let shouldBypass = !reverbEnabled
            let wasActive = !reverbNode.bypass
            reverbNode.bypass = shouldBypass
            if shouldBypass && wasActive {
                reverbNode.reset()
            }
        }

        SFBAudioEngineManager.shared.updateReverbSettings()
        if reverbEnabled && !reverbIsWiredInGraph && audioEngine != nil && eqNode != nil && eqGraphInputNode != nil {
            onNativeEQGraphRebuildNeeded?()
        }
        print("🎛️ Reverb updated: enabled=\(reverbEnabled), preset=\(reverbPreset.rawValue), wetDryMix=\(reverbWetDryMix.rounded(toPlaces: 1))%")
    }

    /// Clears any lingering reverb delay tail (call on stop, seek, or track switch).
    func resetReverbTail() {
        reverbNode?.reset()
        SFBAudioEngineManager.shared.resetReverbTail()
    }

    /// Resets EQ IIR filter state and reverb delay lines before resuming from
    /// pause so stale pre-pause samples don't cause an audible click/pop (#153).
    func resetNativeEffects() {
        eqNode?.reset()
        reverbNode?.reset()
    }

    /// Resets reverb preset and wet/dry mix back to defaults.
    func resetReverb(disable: Bool = false) {
        isLoadingSettings = true
        reverbPreset = .defaultPreset
        reverbWetDryMix = ReverbPreset.defaultWetDryMix
        if disable {
            reverbEnabled = false
        }
        isLoadingSettings = false
        applyReverbSettings(forceReloadPreset: true)
        saveSettings()
    }



    // MARK: - Preset Management

    func loadPresets() {
        Task {
            do {
                let presets = try await databaseManager.getAllEQPresets()
                await MainActor.run {
                    self.availablePresets = presets
                }
            } catch {
                print("❌ Failed to load EQ presets: \(error)")
            }
        }
    }

    static func defaultParametricFrequencies(for bandCount: Int) -> [Double] {
        let clampedBandCount = max(0, min(16, bandCount))
        guard clampedBandCount > 0 else { return [] }
        guard clampedBandCount > 1 else { return [1000.0] }

        let minFrequency = 20.0
        let maxFrequency = 20_000.0
        return (0..<clampedBandCount).map { index in
            minFrequency * pow(maxFrequency / minFrequency, Double(index) / Double(clampedBandCount - 1))
        }
    }

    func createPreset(
        name: String,
        frequencies: [Double],
        gains: [Double],
        bandwidths: [Double]? = nil,
        type: EQPresetType = .imported
    ) async throws -> EQPreset {
        let currentTime = Int64(Date().timeIntervalSince1970)

        let preset = EQPreset(
            name: name,
            isBuiltIn: false,
            isActive: false,
            presetType: type,
            createdAt: currentTime,
            updatedAt: currentTime
        )

        let savedPreset = try await databaseManager.saveEQPreset(preset)
        guard let savedPresetId = savedPreset.id else {
            throw EQError.presetNotFound
        }

        // Create bands for the preset
        let bandCount = min(frequencies.count, gains.count)
        let bandwidthValues = bandwidths ?? Array(repeating: 1.0, count: bandCount)
        for index in 0..<bandCount {
            let band = EQBand(
                presetId: savedPresetId,
                frequency: frequencies[index],
                gain: gains[index],
                bandwidth: index < bandwidthValues.count ? max(0.05, min(5.0, bandwidthValues[index])) : 1.0,
                bandIndex: index
            )
            try await databaseManager.saveEQBand(band)
        }

        await MainActor.run {
            self.loadPresets()
        }

        return savedPreset
    }

    func deletePreset(_ preset: EQPreset) async throws {
        guard !preset.isBuiltIn else {
            throw EQError.cannotDeleteBuiltInPreset
        }

        try await databaseManager.deleteEQPreset(preset)

        await MainActor.run {
            if self.currentPreset?.id == preset.id {
                self.currentPreset = nil
            }
            self.loadPresets()
            self.reloadDevicesAndProfiles()
        }
    }

    func updatePresetBands(_ preset: EQPreset, frequencies: [Double], gains: [Double], bandwidths: [Double]) async throws {
        guard let presetId = preset.id else {
            throw EQError.presetNotFound
        }
        let currentTime = Int64(Date().timeIntervalSince1970)

        try await databaseManager.write { db in
            // Update preset timestamp
            var updatedPreset = preset
            updatedPreset.updatedAt = currentTime
            try updatedPreset.update(db)

            // Delete existing bands for this preset
            try db.execute(sql: "DELETE FROM eq_band WHERE preset_id = ?", arguments: [presetId])

            // Insert new bands
            let bandCount = min(min(frequencies.count, gains.count), bandwidths.count)
            for index in 0..<bandCount {
                var band = EQBand(
                    presetId: presetId,
                    frequency: frequencies[index],
                    gain: gains[index],
                    bandwidth: max(0.05, min(5.0, bandwidths[index])),
                    bandIndex: index
                )
                try band.insert(db)
            }
        }

        // If this is the current preset, apply changes immediately
        await MainActor.run {
            if self.currentPreset?.id == preset.id {
                self.applyEQSettings()
            }
        }
    }

    func updatePresetGains(_ preset: EQPreset, frequencies: [Double], gains: [Double]) async throws {
        let bandwidths = Array(repeating: 1.0, count: min(frequencies.count, gains.count))
        try await updatePresetBands(preset, frequencies: frequencies, gains: gains, bandwidths: bandwidths)
    }

    private func loadBands(for preset: EQPreset) async throws -> [EQBand] {
        return try await databaseManager.getBands(for: preset)
    }

    // MARK: - Settings Persistence

    private func currentProfileSnapshot() -> EQProfileSnapshot {
        EQProfileSnapshot(
            eqEnabled: isEnabled,
            presetId: currentPreset?.id,
            globalGain: globalGain,
            reverbEnabled: reverbEnabled,
            reverbPreset: reverbPreset,
            reverbWetDryMix: reverbWetDryMix
        )
    }

    private func loadInitialState() {
        Task {
            do {
                try await seedStandardOutputCategoriesIfNeeded()

                let presets = try await databaseManager.getAllEQPresets()
                let devices = try await databaseManager.getAllEQAudioDevices()
                let profiles = try await databaseManager.getAllEQDeviceProfiles()

                if let settings = try await databaseManager.getEQSettings() {
                    let loadedPreset: EQPreset?
                    if let activePresetId = settings.activePresetId {
                        if let cached = presets.first(where: { $0.id == activePresetId }) {
                            loadedPreset = cached
                        } else {
                            loadedPreset = try? await databaseManager.getEQPreset(id: activePresetId)
                        }
                    } else {
                        loadedPreset = nil
                    }

                    await MainActor.run {
                        self.availablePresets = presets
                        self.knownDevices = devices
                        self.deviceProfiles = profiles
                        self.fallbackProfile = settings.fallbackProfile

                        self.isLoadingSettings = true
                        self.isEnabled = settings.isEnabled
                        self.globalGain = settings.globalGain
                        self.currentPreset = loadedPreset
                        self.reverbEnabled = settings.reverbEnabled
                        self.reverbPreset = settings.reverbPreset
                        self.reverbWetDryMix = Self.clampedWetDryMix(settings.reverbWetDryMix)
                        self.autoSwitchByDevice = settings.autoSwitchByDevice
                        self.isLoadingSettings = false
                        self.hasCompletedInitialLoad = true

                        self.applyEQSettings()
                        self.applyReverbSettings(forceReloadPreset: true)
                    }
                } else {
                    // Create default settings
                    let defaultSettings = EQSettings(
                        isEnabled: false,
                        activePresetId: nil,
                        globalGain: 0.0,
                        reverbEnabled: false,
                        reverbPreset: .defaultPreset,
                        reverbWetDryMix: ReverbPreset.defaultWetDryMix,
                        autoSwitchByDevice: false,
                        fallbackProfileJSON: nil,
                        updatedAt: Int64(Date().timeIntervalSince1970)
                    )
                    try await databaseManager.saveEQSettings(defaultSettings)

                    await MainActor.run {
                        self.availablePresets = presets
                        self.knownDevices = devices
                        self.deviceProfiles = profiles
                        self.hasCompletedInitialLoad = true
                    }
                }

                await MainActor.run {
                    self.refreshConnectedAudioDevice(forceApplyAutoSwitch: true)
                }
            } catch {
                print("❌ Failed to load EQ initial state: \(error)")
            }
        }
    }

    private func saveSettings() {
        var settings = EQSettings(
            isEnabled: self.isEnabled,
            activePresetId: self.currentPreset?.id,
            globalGain: self.globalGain,
            reverbEnabled: self.reverbEnabled,
            reverbPreset: self.reverbPreset,
            reverbWetDryMix: self.reverbWetDryMix,
            autoSwitchByDevice: self.autoSwitchByDevice,
            updatedAt: Int64(Date().timeIntervalSince1970)
        )
        settings.fallbackProfile = self.fallbackProfile
        latestSettingsToSave = settings

        guard saveSettingsTask == nil else { return }

        saveSettingsTask = Task { [weak self] in
            while let self, let settings = self.latestSettingsToSave {
                self.latestSettingsToSave = nil
                do {
                    try await self.databaseManager.saveEQSettings(settings)
                } catch {
                    print("❌ Failed to save EQ settings: \(error)")
                }
            }
            self?.saveSettingsTask = nil
        }
    }

    // MARK: - Per-Device Auto-Switching

    private func seedStandardOutputCategoriesIfNeeded() async throws {
        let existing = try await databaseManager.getAllEQAudioDevices()
        let existingKeys = Set(existing.map(\.deviceKey))
        let now = Int64(Date().timeIntervalSince1970)

        for kind in AudioOutputPortKind.standardSelectableKinds {
            let key = EQAudioDevice.makeDeviceKey(matchScope: .portType, portKind: kind, name: kind.displayName)
            guard !existingKeys.contains(key) else { continue }
            let device = EQAudioDevice(
                deviceKey: key,
                name: kind.displayName,
                portKind: kind,
                matchScope: .portType,
                portUID: nil,
                isCustom: false,
                lastConnectedAt: nil,
                createdAt: now,
                updatedAt: now
            )
            _ = try await databaseManager.upsertEQAudioDevice(device)
        }
    }

    private func reloadDevicesAndProfiles() {
        Task {
            do {
                let devices = try await databaseManager.getAllEQAudioDevices()
                let profiles = try await databaseManager.getAllEQDeviceProfiles()
                await MainActor.run {
                    self.knownDevices = devices
                    self.deviceProfiles = profiles
                    if let activeId = self.activeMatchedDevice?.id {
                        self.activeMatchedDevice = devices.first(where: { $0.id == activeId })
                        self.activeDeviceProfile = profiles.first(where: { $0.deviceId == activeId })
                    }
                }
            } catch {
                print("❌ Failed to reload EQ devices/profiles: \(error)")
            }
        }
    }

    private func startObservingAudioRoutes() {
        // Use a block observer (not @objc selector) because routeChangeNotification
        // posts on a background thread and EQManager is @MainActor-isolated.
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: nil
        ) { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshConnectedAudioDevice(forceApplyAutoSwitch: false)
            }
        }
    }

    /// Reads the current `AVAudioSession` output route, records newly observed devices
    /// for offline selection, and triggers automatic EQ/Reverb switching when enabled.
    func refreshConnectedAudioDevice(forceApplyAutoSwitch: Bool = false) {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        // Ignore transient empty output lists (e.g., mid-interruption / nav prompts).
        guard !outputs.isEmpty else { return }

        let primary = Self.selectPrimaryOutput(from: outputs)
        let newOutput = ConnectedAudioOutput(
            uid: primary.uid,
            name: primary.portName,
            portKind: AudioOutputPortKind(avPort: primary.portType),
            rawPortType: primary.portType.rawValue
        )

        let outputChanged = newOutput != connectedOutput
        connectedOutput = newOutput

        if outputChanged || forceApplyAutoSwitch {
            recordObservedOutput(newOutput)
        }

        if hasCompletedInitialLoad && autoSwitchByDevice && (outputChanged || forceApplyAutoSwitch) {
            evaluateAutoSwitchForCurrentOutput(forceApply: forceApplyAutoSwitch)
        }
    }

    private nonisolated static func selectPrimaryOutput(from outputs: [AVAudioSessionPortDescription]) -> AVAudioSessionPortDescription {
        // Prefer external audio outputs over built-in speaker/receiver when multiple outputs exist.
        if let external = outputs.first(where: { !AudioOutputPortKind(avPort: $0.portType).isBuiltIn }) {
            return external
        }
        return outputs[0]
    }

    /// Returns whether an observed output represents a distinct named hardware device
    /// versus a generic built-in/unnamed port already covered by a `.portType` category.
    private nonisolated static func shouldRecordAsSpecificDevice(_ output: ConnectedAudioOutput) -> Bool {
        if output.portKind.isBuiltIn {
            return false
        }
        let normalized = EQAudioDevice.normalizedName(output.name)
        guard !normalized.isEmpty else { return false }
        if output.portKind == .headphones && (normalized == "headphones" || normalized == "wired headphones") {
            return false
        }
        return true
    }

    private func recordObservedOutput(_ output: ConnectedAudioOutput) {
        let now = Int64(Date().timeIntervalSince1970)
        let isSpecific = Self.shouldRecordAsSpecificDevice(output)
        let normalizedOutputName = EQAudioDevice.normalizedName(output.name)

        // If a manually pre-added specific device matches this newly connected device by name,
        // update that existing record (backfilling portUID and portKind) so its profile stays linked.
        let preAddedMatch = isSpecific
            ? knownDevices.first(where: {
                $0.matchScope == .specificDevice
                && ($0.portUID == nil || $0.portUID?.isEmpty == true)
                && EQAudioDevice.normalizedName($0.name) == normalizedOutputName
            })
            : nil

        Task {
            do {
                if var matched = preAddedMatch {
                    matched.portKind = output.portKind
                    matched.portUID = output.uid.isEmpty ? matched.portUID : output.uid
                    matched.isCustom = false
                    matched.lastConnectedAt = now
                    matched.updatedAt = now
                    _ = try await databaseManager.upsertEQAudioDevice(matched)
                } else if isSpecific {
                    let key = EQAudioDevice.makeDeviceKey(
                        matchScope: .specificDevice,
                        portKind: output.portKind,
                        name: output.name
                    )
                    let device = EQAudioDevice(
                        deviceKey: key,
                        name: output.name.trimmingCharacters(in: .whitespacesAndNewlines),
                        portKind: output.portKind,
                        matchScope: .specificDevice,
                        portUID: output.uid.isEmpty ? nil : output.uid,
                        isCustom: false,
                        lastConnectedAt: now,
                        createdAt: now,
                        updatedAt: now
                    )
                    _ = try await databaseManager.upsertEQAudioDevice(device)
                }

                // Also stamp lastConnectedAt on the matching standard port-type category if present.
                let categoryKey = EQAudioDevice.makeDeviceKey(
                    matchScope: .portType,
                    portKind: output.portKind,
                    name: output.portKind.displayName
                )
                if let existingCategory = knownDevices.first(where: { $0.deviceKey == categoryKey }) {
                    var updatedCategory = existingCategory
                    updatedCategory.lastConnectedAt = now
                    updatedCategory.updatedAt = now
                    _ = try await databaseManager.upsertEQAudioDevice(updatedCategory)
                }

                let refreshedDevices = try await databaseManager.getAllEQAudioDevices()
                let refreshedProfiles = try await databaseManager.getAllEQDeviceProfiles()
                await MainActor.run {
                    self.knownDevices = refreshedDevices
                    self.deviceProfiles = refreshedProfiles
                    if self.autoSwitchByDevice && self.hasCompletedInitialLoad {
                        self.evaluateAutoSwitchForCurrentOutput(forceApply: false)
                    }
                }
            } catch {
                print("⚠️ Failed to record connected audio output \(output.name): \(error)")
            }
        }
    }

    /// Deterministic device-to-profile matcher, pure and testable without audio hardware.
    ///
    /// Precedence (among profiles with `isEnabled == true`):
    /// 1. Specific device matching `portUID`
    /// 2. Specific device matching normalized `name` + exact `portKind`
    /// 3. Specific device matching normalized `name` with `portKind == .other`
    /// 4. Specific device matching normalized `name` (any `portKind`)
    /// 5. Generic `.portType` rule matching exact `portKind`
    /// 6. Generic `.portType` `.bluetoothA2DP` rule for `.bluetoothLE` headphones
    nonisolated static func matchDeviceAndProfile(
        for output: ConnectedAudioOutput,
        devices: [EQAudioDevice],
        profiles: [EQDeviceProfile]
    ) -> (EQAudioDevice, EQDeviceProfile)? {
        let enabledProfilesByDeviceId: [Int64: EQDeviceProfile] = Dictionary(
            uniqueKeysWithValues: profiles.compactMap { profile in
                profile.isEnabled ? (profile.deviceId, profile) : nil
            }
        )
        guard !enabledProfilesByDeviceId.isEmpty else { return nil }

        let candidates: [(EQAudioDevice, EQDeviceProfile)] = devices.compactMap { device in
            guard let id = device.id, let profile = enabledProfilesByDeviceId[id] else { return nil }
            return (device, profile)
        }
        guard !candidates.isEmpty else { return nil }

        let specificCandidates = candidates.filter { $0.0.matchScope == .specificDevice }
        let normalizedOutputName = EQAudioDevice.normalizedName(output.name)

        // 1. Exact UID match
        if !output.uid.isEmpty,
           let match = specificCandidates.first(where: { $0.0.portUID == output.uid }) {
            return match
        }

        // 2. Normalized name + exact portKind
        if !normalizedOutputName.isEmpty,
           let match = specificCandidates.first(where: {
               $0.0.portKind == output.portKind && EQAudioDevice.normalizedName($0.0.name) == normalizedOutputName
           }) {
            return match
        }

        // 3. Normalized name + .other (custom pre-added device without a specific port kind)
        if !normalizedOutputName.isEmpty,
           let match = specificCandidates.first(where: {
               $0.0.portKind == .other && EQAudioDevice.normalizedName($0.0.name) == normalizedOutputName
           }) {
            return match
        }

        // 4. Normalized name across any portKind (e.g., pre-added as Bluetooth A2DP, connected as Bluetooth LE)
        if !normalizedOutputName.isEmpty,
           let match = specificCandidates.first(where: {
               EQAudioDevice.normalizedName($0.0.name) == normalizedOutputName
           }) {
            return match
        }

        let portCandidates = candidates.filter { $0.0.matchScope == .portType }

        // 5. Generic port-type match
        if let match = portCandidates.first(where: { $0.0.portKind == output.portKind }) {
            return match
        }

        // 6. Bluetooth LE audio falls back to generic Bluetooth Audio rule (HFP excluded to avoid call/nav churn)
        if output.portKind == .bluetoothLE,
           let match = portCandidates.first(where: { $0.0.portKind == .bluetoothA2DP }) {
            return match
        }

        return nil
    }

    /// Evaluates the currently connected output against saved per-device profiles and
    /// applies the matching profile (or restores fallback settings if unmapped).
    func evaluateAutoSwitchForCurrentOutput(forceApply: Bool = false) {
        guard autoSwitchByDevice, let output = connectedOutput else { return }

        if let (matchedDevice, matchedProfile) = Self.matchDeviceAndProfile(
            for: output,
            devices: knownDevices,
            profiles: deviceProfiles
        ) {
            let alreadyApplied = activeMatchedDevice?.id == matchedDevice.id
                && activeDeviceProfile?.id == matchedProfile.id
                && activeDeviceProfile?.updatedAt == matchedProfile.updatedAt
            guard forceApply || !alreadyApplied else { return }

            // Preserve the user's pre-switch settings once before entering device-managed mode.
            if activeMatchedDevice == nil && fallbackProfile == nil {
                fallbackProfile = currentProfileSnapshot()
            }

            activeMatchedDevice = matchedDevice
            activeDeviceProfile = matchedProfile
            applyProfileSnapshot(matchedProfile.snapshot)
            print("🎧 Auto-switched EQ/Reverb for '\(matchedDevice.name)' (EQ=\(matchedProfile.eqEnabled), presetId=\(matchedProfile.presetId.map(String.init) ?? "none"), reverb=\(matchedProfile.reverbEnabled))")
        } else {
            // No rule for the connected device: restore fallback settings if we were on a mapped device.
            guard activeMatchedDevice != nil || activeDeviceProfile != nil else { return }
            activeMatchedDevice = nil
            activeDeviceProfile = nil
            if let snapshot = fallbackProfile {
                fallbackProfile = nil
                applyProfileSnapshot(snapshot)
                print("🎧 Restored default EQ/Reverb settings for unmapped output '\(output.name)'")
            } else {
                saveSettings()
            }
        }
    }

    private func applyProfileSnapshot(_ snapshot: EQProfileSnapshot) {
        let resolvedPreset: EQPreset? = snapshot.presetId.flatMap { targetId in
            availablePresets.first(where: { $0.id == targetId })
        }

        isLoadingSettings = true
        isEnabled = snapshot.eqEnabled
        currentPreset = resolvedPreset
        globalGain = snapshot.globalGain
        reverbEnabled = snapshot.reverbEnabled
        reverbPreset = snapshot.reverbPreset
        reverbWetDryMix = Self.clampedWetDryMix(snapshot.reverbWetDryMix)
        isLoadingSettings = false

        applyEQSettings()
        applyReverbSettings(forceReloadPreset: true)
        saveSettings()

        // If the preset wasn't yet in memory (e.g. cold cache), resolve it asynchronously from DB.
        if let targetId = snapshot.presetId, resolvedPreset == nil {
            Task {
                if let fetched = try? await databaseManager.getEQPreset(id: targetId) {
                    await MainActor.run {
                        guard self.currentPreset == nil else { return }
                        self.isLoadingSettings = true
                        self.currentPreset = fetched
                        self.isLoadingSettings = false
                        self.applyEQSettings()
                        self.saveSettings()
                    }
                }
            }
        }
    }

    // MARK: - Per-Device Management API (Works Online & Offline)

    /// Returns whether `device` corresponds to the currently connected audio output.
    func isDeviceCurrentlyConnected(_ device: EQAudioDevice) -> Bool {
        guard let output = connectedOutput else { return false }
        switch device.matchScope {
        case .portType:
            return device.portKind == output.portKind
                || (device.portKind == .bluetoothA2DP && output.portKind == .bluetoothLE)
        case .specificDevice:
            if let uid = device.portUID, !uid.isEmpty, uid == output.uid {
                return true
            }
            let deviceName = EQAudioDevice.normalizedName(device.name)
            let outputName = EQAudioDevice.normalizedName(output.name)
            return !deviceName.isEmpty && deviceName == outputName
        }
    }

    func deviceProfile(forDeviceId deviceId: Int64) -> EQDeviceProfile? {
        deviceProfiles.first(where: { $0.deviceId == deviceId })
    }

    func device(for profile: EQDeviceProfile) -> EQAudioDevice? {
        knownDevices.first(where: { $0.id == profile.deviceId })
    }

    func preset(for profile: EQDeviceProfile) -> EQPreset? {
        guard let presetId = profile.presetId else { return nil }
        return availablePresets.first(where: { $0.id == presetId })
    }

    /// Manually registers an audio device by name & output type so the user can configure
    /// an auto-switching EQ profile for it BEFORE it is ever connected.
    @discardableResult
    func addCustomDevice(name: String, portKind: AudioOutputPortKind = .bluetoothA2DP) async throws -> EQAudioDevice {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EQError.invalidDeviceName
        }

        let now = Int64(Date().timeIntervalSince1970)
        let key = EQAudioDevice.makeDeviceKey(matchScope: .specificDevice, portKind: portKind, name: trimmed)
        let device = EQAudioDevice(
            deviceKey: key,
            name: trimmed,
            portKind: portKind,
            matchScope: .specificDevice,
            portUID: nil,
            isCustom: true,
            lastConnectedAt: nil,
            createdAt: now,
            updatedAt: now
        )

        let saved = try await databaseManager.upsertEQAudioDevice(device)
        let refreshedDevices = try await databaseManager.getAllEQAudioDevices()
        await MainActor.run {
            self.knownDevices = refreshedDevices
        }
        return saved
    }

    /// Renames a user-specific device entry.
    @discardableResult
    func renameDevice(_ device: EQAudioDevice, to newName: String) async throws -> EQAudioDevice {
        guard device.matchScope == .specificDevice, let deviceId = device.id else {
            throw EQError.cannotModifyBuiltInDeviceCategory
        }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EQError.invalidDeviceName
        }

        var updated = device
        updated.name = trimmed
        updated.deviceKey = EQAudioDevice.makeDeviceKey(
            matchScope: .specificDevice,
            portKind: device.portKind,
            name: trimmed
        )
        updated.updatedAt = Int64(Date().timeIntervalSince1970)

        try databaseManager.write { db in
            try updated.update(db)
        }

        let refreshedDevices = try await databaseManager.getAllEQAudioDevices()
        await MainActor.run {
            self.knownDevices = refreshedDevices
            if self.activeMatchedDevice?.id == deviceId {
                self.activeMatchedDevice = refreshedDevices.first(where: { $0.id == deviceId })
            }
        }
        return refreshedDevices.first(where: { $0.id == deviceId }) ?? updated
    }

    /// Deletes a specific device and its associated EQ profile.
    /// Built-in output categories (`.portType`) cannot be deleted; remove their profile instead.
    func deleteDevice(_ device: EQAudioDevice) async throws {
        guard device.matchScope == .specificDevice, let deviceId = device.id else {
            throw EQError.cannotModifyBuiltInDeviceCategory
        }

        try await databaseManager.deleteEQAudioDevice(id: deviceId)
        let refreshedDevices = try await databaseManager.getAllEQAudioDevices()
        let refreshedProfiles = try await databaseManager.getAllEQDeviceProfiles()

        await MainActor.run {
            self.knownDevices = refreshedDevices
            self.deviceProfiles = refreshedProfiles
            if self.autoSwitchByDevice {
                self.evaluateAutoSwitchForCurrentOutput(forceApply: self.activeMatchedDevice?.id == deviceId)
            }
        }
    }

    /// Creates or updates the full EQ & Reverb auto-switch profile for any known device
    /// (whether currently connected or disconnected).
    @discardableResult
    func setDeviceProfile(
        forDeviceId deviceId: Int64,
        isEnabled: Bool = true,
        eqEnabled: Bool,
        presetId: Int64?,
        globalGain: Double = 0.0,
        reverbEnabled: Bool = false,
        reverbPreset: ReverbPreset = .defaultPreset,
        reverbWetDryMix: Double = ReverbPreset.defaultWetDryMix
    ) async throws -> EQDeviceProfile {
        let now = Int64(Date().timeIntervalSince1970)
        let existing = deviceProfile(forDeviceId: deviceId)
        let profile = EQDeviceProfile(
            id: existing?.id,
            deviceId: deviceId,
            isEnabled: isEnabled,
            eqEnabled: eqEnabled,
            presetId: presetId,
            globalGain: globalGain,
            reverbEnabled: reverbEnabled,
            reverbPreset: reverbPreset,
            reverbWetDryMix: Self.clampedWetDryMix(reverbWetDryMix),
            createdAt: existing?.createdAt ?? now,
            updatedAt: now
        )

        let saved = try await databaseManager.saveEQDeviceProfile(profile)
        let refreshedProfiles = try await databaseManager.getAllEQDeviceProfiles()

        await MainActor.run {
            self.deviceProfiles = refreshedProfiles
            if self.autoSwitchByDevice {
                let affectsActive = self.activeMatchedDevice?.id == deviceId
                    || self.knownDevices.first(where: { $0.id == deviceId }).map { self.isDeviceCurrentlyConnected($0) } == true
                self.evaluateAutoSwitchForCurrentOutput(forceApply: affectsActive)
            }
        }
        return saved
    }

    /// Convenience helper to assign an EQ preset to a device (connected or disconnected)
    /// while preserving any existing gain/reverb settings for that device.
    @discardableResult
    func assignPreset(
        _ preset: EQPreset?,
        toDeviceId deviceId: Int64,
        enableEQ: Bool = true
    ) async throws -> EQDeviceProfile {
        let existing = deviceProfile(forDeviceId: deviceId)
        return try await setDeviceProfile(
            forDeviceId: deviceId,
            isEnabled: existing?.isEnabled ?? true,
            eqEnabled: enableEQ,
            presetId: preset?.id,
            globalGain: existing?.globalGain ?? 0.0,
            reverbEnabled: existing?.reverbEnabled ?? false,
            reverbPreset: existing?.reverbPreset ?? .defaultPreset,
            reverbWetDryMix: existing?.reverbWetDryMix ?? ReverbPreset.defaultWetDryMix
        )
    }

    /// Toggles whether a specific device's saved auto-switch rule is active without deleting it.
    func setDeviceProfileEnabled(_ enabled: Bool, forDeviceId deviceId: Int64) async throws {
        guard let existing = deviceProfile(forDeviceId: deviceId) else {
            throw EQError.deviceProfileNotFound
        }
        _ = try await setDeviceProfile(
            forDeviceId: deviceId,
            isEnabled: enabled,
            eqEnabled: existing.eqEnabled,
            presetId: existing.presetId,
            globalGain: existing.globalGain,
            reverbEnabled: existing.reverbEnabled,
            reverbPreset: existing.reverbPreset,
            reverbWetDryMix: existing.reverbWetDryMix
        )
    }

    /// Removes the auto-switch rule for a device while keeping the device in `knownDevices`.
    func removeDeviceProfile(forDeviceId deviceId: Int64) async throws {
        try await databaseManager.deleteEQDeviceProfile(forDeviceId: deviceId)
        let refreshedProfiles = try await databaseManager.getAllEQDeviceProfiles()

        await MainActor.run {
            self.deviceProfiles = refreshedProfiles
            if self.autoSwitchByDevice {
                self.evaluateAutoSwitchForCurrentOutput(forceApply: self.activeMatchedDevice?.id == deviceId)
            }
        }
    }

    /// Saves the current live EQ & Reverb settings onto any known device's profile.
    @discardableResult
    func saveCurrentSettings(toDeviceId deviceId: Int64, enableProfile: Bool = true) async throws -> EQDeviceProfile {
        return try await setDeviceProfile(
            forDeviceId: deviceId,
            isEnabled: enableProfile,
            eqEnabled: isEnabled,
            presetId: currentPreset?.id,
            globalGain: globalGain,
            reverbEnabled: reverbEnabled,
            reverbPreset: reverbPreset,
            reverbWetDryMix: reverbWetDryMix
        )
    }

    /// Saves manual tweaks made during playback back to the currently matched auto-switch device.
    @discardableResult
    func saveCurrentSettingsToActiveDevice() async throws -> EQDeviceProfile? {
        guard let deviceId = activeMatchedDevice?.id else { return nil }
        return try await saveCurrentSettings(toDeviceId: deviceId, enableProfile: true)
    }

    // MARK: - GraphicEQ Import

    // MARK: - Import/Export

    func exportPreset(_ preset: EQPreset) async throws -> String {
        let bands = try await loadBands(for: preset)
        let sortedBands = bands.sorted { $0.bandIndex < $1.bandIndex }

        // Create GraphicEQ format string
        var graphicEQString = "GraphicEQ: "
        let bandStrings = sortedBands.map { band in
            "\(Int(band.frequency)) \(band.gain)"
        }
        graphicEQString += bandStrings.joined(separator: "; ")

        return graphicEQString
    }

    func createManualParametricPreset(name: String, bandCount: Int) async throws -> EQPreset {
        let frequencies = EQManager.defaultParametricFrequencies(for: bandCount)
        let gains = Array(repeating: 0.0, count: frequencies.count)
        let bandwidths = Array(repeating: 1.0, count: frequencies.count)

        return try await createPreset(
            name: name,
            frequencies: frequencies,
            gains: gains,
            bandwidths: bandwidths,
            type: .manual
        )
    }

    func createManual16BandPreset(name: String) async throws -> EQPreset {
        return try await createManualParametricPreset(name: name, bandCount: 16)
    }

    func importGraphicEQPreset(from content: String, name: String) async throws -> EQPreset {
        // Parse GraphicEQ format
        let (frequencies, gains) = try parseGraphicEQString(content)

        // Validate we have data
        guard !frequencies.isEmpty && frequencies.count == gains.count else {
            throw EQError.invalidImportData
        }

        return try await createPreset(name: name, frequencies: frequencies, gains: gains, type: .imported)
    }

    private func parseGraphicEQString(_ content: String) throws -> ([Double], [Double]) {
        // Find the GraphicEQ line
        let lines = content.components(separatedBy: .newlines)
        guard let graphicEQLine = lines.first(where: { $0.contains("GraphicEQ:") }) else {
            throw EQError.invalidGraphicEQFormat
        }

        // Extract the data part after "GraphicEQ:"
        guard let colonIndex = graphicEQLine.firstIndex(of: ":") else {
            throw EQError.invalidGraphicEQFormat
        }

        let dataString = String(graphicEQLine[graphicEQLine.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)

        // Parse frequency-gain pairs separated by semicolons
        let pairs = dataString.components(separatedBy: ";")

        var frequencies: [Double] = []
        var gains: [Double] = []

        for pair in pairs {
            let trimmedPair = pair.trimmingCharacters(in: .whitespaces)
            let components = trimmedPair.components(separatedBy: .whitespaces)

            guard components.count >= 2,
                  let frequency = Double(components[0]),
                  let gain = Double(components[1]) else {
                continue
            }

            frequencies.append(frequency)
            gains.append(gain)
        }

        guard !frequencies.isEmpty else {
            throw EQError.invalidGraphicEQFormat
        }

        return (frequencies, gains)
    }
}

// MARK: - Errors

enum EQError: Error, LocalizedError {
    case cannotDeleteBuiltInPreset
    case invalidImportData
    case invalidGraphicEQFormat
    case presetNotFound
    case invalidDeviceName
    case cannotModifyBuiltInDeviceCategory
    case deviceProfileNotFound

    var errorDescription: String? {
        switch self {
        case .cannotDeleteBuiltInPreset:
            return "Cannot delete built-in presets"
        case .invalidImportData:
            return "Invalid preset import data"
        case .invalidGraphicEQFormat:
            return "Invalid GraphicEQ format. Expected format: 'GraphicEQ: freq1 gain1; freq2 gain2; ...'"
        case .presetNotFound:
            return "Preset not found"
        case .invalidDeviceName:
            return "Device name cannot be empty"
        case .cannotModifyBuiltInDeviceCategory:
            return "Built-in output categories cannot be renamed or deleted"
        case .deviceProfileNotFound:
            return "Device EQ profile not found"
        }
    }
}
