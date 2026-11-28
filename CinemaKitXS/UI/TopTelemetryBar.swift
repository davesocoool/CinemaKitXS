import SwiftUI

/// Top cinema telemetry strip displaying Timecode, Slate badge, Format, FPS/Drops,
/// A12 RAM buffer bar, stereo audio VU meters, remaining storage, thermal status, and battery.
struct TopTelemetryBar: View {
    let telemetry: TelemetryState
    let preset: CapturePreset
    let slate: SlateMetadata
    let onTapSlate: () -> Void
    let onTapFormat: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            // Left Cluster: Recording Tally + SMPTE Timecode + Slate Badge
            HStack(spacing: 8) {
                timecodeCluster
                dividerLine
                Button(action: onTapSlate) {
                    HStack(spacing: 5) {
                        if slate.isCircleTake {
                            Image(systemName: "star.fill")
                                .font(.system(size: 10))
                                .foregroundColor(.amberAccent)
                        }
                        Text(slate.formattedSlateBadge)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.white.opacity(0.10))
                    )
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 4)

            // Center Cluster: Format Pill + Live FPS/Drops + In-Flight RAM Buffer
            HStack(spacing: 8) {
                Button(action: onTapFormat) {
                    Text(preset.formatSummaryBadge)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.amberAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.amberAccent.opacity(0.14))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(Color.amberAccent.opacity(0.35), lineWidth: 0.75)
                                )
                        )
                }
                .buttonStyle(.plain)

                fpsAndDropsBadge
                bufferHealthIndicator
            }

            Spacer(minLength: 4)

            // Right Cluster: Compact Audio VU + Storage Remaining + Thermal + Battery
            HStack(spacing: 8) {
                compactAudioMeter
                dividerLine
                storageBadge
                dividerLine
                thermalBadge
                batteryBadge
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.hudSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.75)
                )
        )
    }

    // MARK: - Subcomponents

    private var timecodeCluster: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(telemetry.isRecording ? Color.cinemaTallyRed : Color.white.opacity(0.28))
                .frame(width: 8, height: 8)
                .shadow(color: telemetry.isRecording ? .cinemaTallyRed : .clear, radius: 4)

            Text(telemetry.timecodeString)
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(telemetry.isRecording ? Color(red: 1.0, green: 0.35, blue: 0.35) : .white)

            Text(slate.timecodeMode.shortLabel)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.65))
                .padding(.horizontal, 4)
                .padding(.vertical, 1.5)
                .background(RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.12)))
        }
    }

    private var fpsAndDropsBadge: some View {
        HStack(spacing: 5) {
            let displayFPS = telemetry.isRecording ? telemetry.measuredFPS : Double(telemetry.targetFPS)
            Text(String(format: "%.1f", displayFPS))
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(.white)
            Text("FPS")
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.6))

            if telemetry.isRecording || telemetry.droppedFrames > 0 {
                Text("\(telemetry.droppedFrames) DRP")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(telemetry.droppedFrames > 0 ? .cinemaTallyRed : Color(red: 0.30, green: 0.88, blue: 0.50))
            }
        }
    }

    private var bufferHealthIndicator: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text("BUF \(telemetry.inFlightFrames)/\(telemetry.maxInFlightFrames)")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.8))
                if telemetry.isRecording && telemetry.diskWriteMBps > 0.1 {
                    Text(String(format: "%.0fMB/s", telemetry.diskWriteMBps))
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundColor(.white.opacity(0.6))
                }
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.18))
                    Capsule()
                        .fill(bufferBarColor)
                        .frame(width: geo.size.width * CGFloat(telemetry.bufferUtilization))
                }
            }
            .frame(width: 56, height: 3.5)
        }
    }

    private var bufferBarColor: Color {
        switch telemetry.bufferUtilization {
        case ..<0.5: return Color(red: 0.20, green: 0.85, blue: 0.45)
        case 0.5..<0.85: return .amberAccent
        default: return .cinemaTallyRed
        }
    }

    private var compactAudioMeter: some View {
        VStack(spacing: 2.5) {
            audioBarRow(label: "L", db: telemetry.audioLeftDB)
            audioBarRow(label: "R", db: telemetry.audioRightDB)
        }
    }

    private func audioBarRow(label: String, db: Float) -> some View {
        let normalized = CGFloat(max(0.0, min(1.0, (db + 60.0) / 60.0)))
        return HStack(spacing: 3) {
            Text(label)
                .font(.system(size: 8, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.55))
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.white.opacity(0.14))
                    .frame(width: 34, height: 4)
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(db > -3 ? Color.cinemaTallyRed : (db > -12 ? Color.amberAccent : Color.green))
                    .frame(width: 34 * normalized, height: 4)
            }
        }
    }

    private var storageBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "internaldrive")
                .font(.system(size: 10))
                .foregroundColor(storageWarningColor)
            VStack(alignment: .leading, spacing: 0) {
                Text(telemetry.formattedRemainingTime)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(storageWarningColor)
                Text(telemetry.formattedFreeStorage)
                    .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.6))
            }
        }
    }

    private var storageWarningColor: Color {
        if telemetry.isStorageFloorReached {
            return .cinemaTallyRed
        }
        if telemetry.remainingRecordSeconds < 180 {
            return .amberAccent
        }
        return .white
    }

    private var thermalBadge: some View {
        HStack(spacing: 3) {
            Circle()
                .fill(telemetry.thermalStatus.indicatorColor)
                .frame(width: 7, height: 7)
            Text(telemetry.thermalStatus.shortLabel)
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundColor(telemetry.thermalStatus.indicatorColor)
        }
    }

    private var batteryBadge: some View {
        HStack(spacing: 2) {
            Image(systemName: telemetry.isCharging ? "battery.100.bolt" : "battery.75")
                .font(.system(size: 10))
                .foregroundColor(telemetry.batteryLevel < 0.20 ? .cinemaTallyRed : .white.opacity(0.8))
            Text(telemetry.formattedBatteryPercent)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.9))
        }
    }

    private var dividerLine: some View {
        Rectangle()
            .fill(Color.white.opacity(0.16))
            .frame(width: 1, height: 18)
    }
}
