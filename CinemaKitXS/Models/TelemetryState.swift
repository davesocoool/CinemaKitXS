import Foundation
import SwiftUI

/// Thermal state mapped cleanly from `ProcessInfo.ThermalState`.
enum ThermalStatus: Int, Codable, Equatable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    init(processThermalState: ProcessInfo.ThermalState) {
        switch processThermalState {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .nominal
        }
    }

    var shortLabel: String {
        switch self {
        case .nominal: return "COOL"
        case .fair: return "WARM"
        case .serious: return "HOT"
        case .critical: return "CRIT"
        }
    }

    var indicatorColor: Color {
        switch self {
        case .nominal: return Color(red: 0.20, green: 0.85, blue: 0.45)
        case .fair: return Color(red: 0.96, green: 0.78, blue: 0.20)
        case .serious: return Color(red: 0.98, green: 0.48, blue: 0.14)
        case .critical: return Color(red: 0.95, green: 0.20, blue: 0.22)
        }
    }
}

/// Real-time camera, buffer, storage, audio, and system health telemetry displayed in the HUD.
struct TelemetryState: Equatable {
    // Capture State
    var isRecording: Bool = false
    var recordingElapsedSeconds: TimeInterval = 0
    var timecodeString: String = "00:00:00:00"
    var measuredFPS: Double = 0.0
    var targetFPS: Int = 24
    var framesRecorded: Int = 0
    var droppedFrames: Int = 0

    // Memory & NVMe Buffer State
    var inFlightFrames: Int = 0
    var maxInFlightFrames: Int = 6
    var pendingDiskWrites: Int = 0
    var diskWriteMBps: Double = 0.0

    // Storage & Power Health
    var freeStorageBytes: Int64 = 0
    var remainingRecordSeconds: Double = 0
    var storageFloorGB: Double = 2.0
    var isStorageFloorReached: Bool = false
    var thermalStatus: ThermalStatus = .nominal
    var batteryLevel: Float = 1.0
    var isCharging: Bool = false

    // Audio Meters (dBFS, -60...0; active telemetry wired in Phase 4)
    var audioLeftDB: Float = -60.0
    var audioRightDB: Float = -60.0
    var audioPeakClip: Bool = false

    // User-facing transient alert / status message
    var statusMessage: String? = nil

    var bufferUtilization: Double {
        let cap = Double(max(1, maxInFlightFrames))
        return min(1.0, max(0.0, Double(inFlightFrames) / cap))
    }

    var formattedFreeStorage: String {
        let gb = Double(max(0, freeStorageBytes)) / 1_073_741_824.0
        if gb >= 100.0 {
            return String(format: "%.0f GB", gb)
        }
        return String(format: "%.1f GB", gb)
    }

    var formattedRemainingTime: String {
        let totalSeconds = max(0, Int(remainingRecordSeconds))
        if totalSeconds >= 3600 {
            let hours = totalSeconds / 3600
            let minutes = (totalSeconds % 3600) / 60
            return String(format: "%dh %02dm", hours, minutes)
        } else if totalSeconds >= 60 {
            let minutes = totalSeconds / 60
            let seconds = totalSeconds % 60
            return String(format: "%02dm %02ds", minutes, seconds)
        }
        return String(format: "%02ds", totalSeconds)
    }

    var formattedBatteryPercent: String {
        if batteryLevel < 0 {
            return "--%"
        }
        return "\(Int((batteryLevel * 100.0).rounded()))%"
    }
}
