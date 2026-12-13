//
//  PlaybackSpeedViews.swift
//  Cosmos Music Player
//
//  The player's playback-speed controls: the sheet with the slider, the
//  "…" menu item that opens it, and the optional bottom-row button.
//

import SwiftUI

/// The speed sheet: a big readout, a 0.5x-2x slider in 0.05x steps with a
/// step button either side, presets one tap away, and Reset.
///
/// Drawn like the player it opens from - white on the player's own dark
/// colour, the player's accent for what is on - and sized to its content, so
/// on a phone it covers only the bottom of the player.
struct PlaybackSpeedSheet: View {
    @ObservedObject private var state = PlayerEngine.shared.playbackSpeed
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The player's control accent - see `PlayerView.controlAccent`.
    let accent: Color
    /// The player backdrop's dark end, behind the sheet.
    let background: Color

    @State private var contentHeight: CGFloat = 340

    private var isNormal: Bool { PlaybackSpeed.isNormal(state.speed) }

    var body: some View {
        VStack(spacing: Design.Spacing.l) {
            header
            readout
            sliderRow
            presets
            if !state.isAvailable {
                Label(Localized.playbackSpeedUnavailable, systemImage: "info.circle")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Design.Spacing.xl)
        .padding(.top, Design.Spacing.xl)
        .padding(.bottom, Design.Spacing.l)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { height in
            contentHeight = height
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.white)
        .tint(accent)
        .environment(\.colorScheme, .dark)
        // Same cap as the player, so the largest sizes still fit one screen.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        // A tick per 0.05x step while dragging, like a detent.
        .sensoryFeedback(.selection, trigger: state.speed)
        .presentationDetents([.height(contentHeight)])
        .presentationDragIndicator(.visible)
        .presentationBackground {
            // The backdrop's own colour, deepened so white text keeps its
            // contrast whichever background style is chosen.
            ZStack {
                background
                Color.black.opacity(0.35)
            }
        }
    }

    // MARK: - Parts

    private var header: some View {
        HStack(spacing: Design.Spacing.m) {
            Text(Localized.playbackSpeed)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 0)

            Button(Localized.playbackSpeedReset) {
                set(PlaybackSpeed.normal)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(accent)
            .disabled(isNormal)
            .opacity(isNormal ? 0.4 : 1)

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.bold))
                    .frame(width: Design.Size.minTouch, height: Design.Size.minTouch)
                    .background(.white.opacity(0.14), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Localized.done)
        }
    }

    private var readout: some View {
        Text(PlaybackSpeed.label(state.speed))
            .font(.system(size: 48, weight: .bold, design: .rounded))
            .monospacedDigit()
            .contentTransition(.numericText(value: state.speed))
            .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: state.speed)
            .frame(maxWidth: .infinity)
            .opacity(state.isAvailable ? 1 : 0.5)
            // The slider below carries the value for VoiceOver.
            .accessibilityHidden(true)
    }

    private var sliderRow: some View {
        HStack(spacing: Design.Spacing.m) {
            stepButton(
                systemImage: "minus",
                label: Localized.playbackSpeedSlower,
                isEnabled: state.speed > PlaybackSpeed.range.lowerBound
            ) {
                set(state.speed - PlaybackSpeed.step)
            }

            VStack(spacing: Design.Spacing.xs) {
                Slider(
                    value: Binding(
                        get: { state.speed },
                        set: { PlayerEngine.shared.setPlaybackSpeed($0) }
                    ),
                    in: PlaybackSpeed.range,
                    step: PlaybackSpeed.step
                ) {
                    Text(Localized.playbackSpeed)
                }
                .accessibilityValue(PlaybackSpeed.spokenLabel(state.speed))

                HStack {
                    Text(PlaybackSpeed.label(PlaybackSpeed.range.lowerBound))
                    Spacer()
                    Text(PlaybackSpeed.label(PlaybackSpeed.range.upperBound))
                }
                .font(.caption2.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.6))
                .accessibilityHidden(true)
            }

            stepButton(
                systemImage: "plus",
                label: Localized.playbackSpeedFaster,
                isEnabled: state.speed < PlaybackSpeed.range.upperBound
            ) {
                set(state.speed + PlaybackSpeed.step)
            }
        }
    }

    private var presets: some View {
        HStack(spacing: Design.Spacing.s) {
            ForEach(PlaybackSpeed.presets, id: \.self) { preset in
                let isSelected = abs(state.speed - preset) < 0.001
                Button {
                    set(preset)
                } label: {
                    Text(PlaybackSpeed.label(preset))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(isSelected ? Color.black : Color.white)
                        .frame(maxWidth: .infinity, minHeight: Design.Size.minTouch)
                        .background(isSelected ? accent : Color.white.opacity(0.14), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(PlaybackSpeed.spokenLabel(preset))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }

    private func stepButton(
        systemImage: String,
        label: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .frame(width: Design.Size.minTouch, height: Design.Size.minTouch)
                .background(.white.opacity(0.14), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .accessibilityLabel(label)
    }

    private func set(_ speed: Double) {
        PlayerEngine.shared.setPlaybackSpeed(speed)
    }
}

/// "Playback Speed" in the player's "…" menu, with the speed playing now as
/// its subtitle. Its own view so only it - not the whole player - watches
/// the speed.
struct PlaybackSpeedMenuItem: View {
    @ObservedObject private var state = PlayerEngine.shared.playbackSpeed
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(Localized.playbackSpeed, systemImage: "gauge.with.dots.needle.67percent")
            Text(PlaybackSpeed.label(state.effective))
        }
    }
}

/// The optional bottom-row button: the speed playing now, filled with the
/// accent when it is not normal - the way the sleep timer shows it is on.
struct PlaybackSpeedRowButton: View {
    @ObservedObject private var state = PlayerEngine.shared.playbackSpeed
    let accent: Color
    let action: () -> Void

    var body: some View {
        let speed = state.effective
        let isChanged = !PlaybackSpeed.isNormal(speed)
        Button(action: action) {
            Text(PlaybackSpeed.label(speed))
                .font(.footnote.weight(.bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(isChanged ? Color.black : Color.white.opacity(0.85))
                .frame(width: Design.Size.minTouch, height: Design.Size.minTouch)
                .background(isChanged ? accent : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .accessibilityLabel(Localized.playbackSpeed)
        .accessibilityValue(PlaybackSpeed.spokenLabel(speed))
    }
}
