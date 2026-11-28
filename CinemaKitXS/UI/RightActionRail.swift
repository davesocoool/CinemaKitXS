import SwiftUI

/// Right-hand vertical cinema action rail for single-thumb landscape operation:
/// Tally Record button, Focus Loupe, Frame Guides, Circle Take flag, HUD Lock, OIS Lock, and Clean Feed.
struct RightActionRail: View {
    let isRecording: Bool
    let isCircleTake: Bool
    let isControlLocked: Bool
    let isStabilizationLocked: Bool
    let loupeZoom: CGFloat
    let frameGuideLabel: String

    let onToggleRecord: () -> Void
    let onCycleLoupe: () -> Void
    let onCycleFrameGuide: () -> Void
    let onToggleCircleTake: () -> Void
    let onToggleLock: () -> Void
    let onToggleStabilization: () -> Void
    let onEnableCleanFeed: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            railButton(
                icon: "plus.magnifyingglass",
                label: loupeZoom > 1.0 ? "\(Int(loupeZoom))x" : "LOUPE",
                isHighlighted: loupeZoom > 1.0,
                action: onCycleLoupe
            )

            railButton(
                icon: "aspectratio",
                label: frameGuideLabel,
                isHighlighted: frameGuideLabel != "OFF",
                action: onCycleFrameGuide
            )

            railButton(
                icon: isCircleTake ? "star.fill" : "star",
                label: "GOOD",
                isHighlighted: isCircleTake,
                action: onToggleCircleTake
            )

            Spacer(minLength: 2)

            // Cinema Tally Record Trigger
            Button(action: onToggleRecord) {
                ZStack {
                    Circle()
                        .stroke(isRecording ? Color.cinemaTallyRed : Color.white.opacity(0.9), lineWidth: 3.5)
                        .frame(width: 60, height: 60)

                    RoundedRectangle(cornerRadius: isRecording ? 7 : 24)
                        .fill(Color.cinemaTallyRed)
                        .frame(width: isRecording ? 24 : 46, height: isRecording ? 24 : 46)
                        .animation(.easeInOut(duration: 0.16), value: isRecording)
                }
                .shadow(color: isRecording ? .cinemaTallyRed.opacity(0.55) : .black.opacity(0.5), radius: 8)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isRecording ? "Stop Recording" : "Start Recording")

            Spacer(minLength: 2)

            railButton(
                icon: isControlLocked ? "lock.fill" : "lock.open",
                label: "LOCK",
                isHighlighted: isControlLocked,
                highlightColor: .cinemaTallyRed,
                action: onToggleLock
            )

            railButton(
                icon: "hand.raised.slash",
                label: isStabilizationLocked ? "OIS OFF" : "OIS ON",
                isHighlighted: isStabilizationLocked,
                action: onToggleStabilization
            )

            railButton(
                icon: "eye.slash",
                label: "CLEAN",
                isHighlighted: false,
                action: onEnableCleanFeed
            )
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 6)
        .frame(width: 72)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.hudSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.75)
                )
        )
    }

    private func railButton(
        icon: String,
        label: String,
        isHighlighted: Bool,
        highlightColor: Color = .amberAccent,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(label)
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundColor(isHighlighted ? highlightColor : .white.opacity(0.85))
            .frame(width: 56, height: 32)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isHighlighted ? highlightColor.opacity(0.18) : Color.white.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(isHighlighted ? highlightColor.opacity(0.6) : Color.clear, lineWidth: 0.8)
                    )
            )
        }
        .buttonStyle(.plain)
    }
}
