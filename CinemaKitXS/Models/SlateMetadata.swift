import Foundation

/// SMPTE Timecode progression modes (Section 7.2).
enum TimecodeMode: String, CaseIterable, Codable, Identifiable {
    case freeRun
    case recordRun
    case clipReset

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .freeRun: return "TOD"
        case .recordRun: return "REC"
        case .clipReset: return "00:00"
        }
    }

    var displayName: String {
        switch self {
        case .freeRun: return "Time of Day (Free Run)"
        case .recordRun: return "Record Run"
        case .clipReset: return "Clip Reset (00:00:00:00)"
        }
    }
}

/// Digital production slate state and ARRI/RED/Sony standardized clip naming (Section 7.2 & 9).
struct SlateMetadata: Codable, Equatable {
    var cameraID: String = "A"
    var reelNumber: Int = 1
    var clipNumber: Int = 1
    var scene: String = "01A"
    var take: Int = 1
    var projectName: String = "CINEMAKIT_XS"
    var isCircleTake: Bool = false
    var timecodeMode: TimecodeMode = .freeRun
    var recordRunFrames: Int = 0

    var sanitizedCameraID: String {
        let filtered = cameraID.uppercased().filter { $0.isLetter || $0.isNumber }
        return filtered.isEmpty ? "A" : String(filtered.prefix(2))
    }

    var sanitizedScene: String {
        let filtered = scene.uppercased().filter { $0.isLetter || $0.isNumber }
        return filtered.isEmpty ? "01A" : String(filtered.prefix(6))
    }

    var formattedReel: String {
        String(format: "%@%03d", sanitizedCameraID, max(1, reelNumber))
    }

    var formattedClipPrefix: String {
        String(format: "%@_C%03d", formattedReel, max(1, clipNumber))
    }

    var formattedTake: String {
        String(format: "T%02d", max(1, take))
    }

    var formattedSlateBadge: String {
        "\(formattedReel) · S\(sanitizedScene) \(formattedTake)"
    }

    /// Produces standard naming: `A001_C001_S01A_T01_20261128`
    func clipBaseName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd"
        let dateStamp = formatter.string(from: date)
        return "\(formattedClipPrefix)_S\(sanitizedScene)_\(formattedTake)_\(dateStamp)"
    }

    /// Produces clip folder or file stem matching Section 9 storage layout.
    func clipFolderName(preset: CapturePreset, date: Date = Date()) -> String {
        let suffix: String
        switch preset.engine {
        case .raw:
            suffix = "RAW"
        case .directLog:
            suffix = "\(preset.logProfile.shortLabel.replacingOccurrences(of: "-", with: "").uppercased())_\(preset.resolution.shortLabel.replacingOccurrences(of: " ", with: ""))"
        case .video:
            suffix = "VID_\(preset.resolution.shortLabel.replacingOccurrences(of: " ", with: ""))"
        }
        return "\(clipBaseName(date: date))_\(suffix)"
    }

    /// Produces 1-based CinemaDNG sequence file name: `A001_C001_000001.dng`
    func dngFrameFileName(frameNumber: Int) -> String {
        String(format: "%@_%06d.dng", formattedClipPrefix, max(1, frameNumber))
    }

    mutating func advanceAfterRecording(recordedFrames: Int) {
        clipNumber += 1
        take += 1
        if timecodeMode == .recordRun {
            recordRunFrames += max(0, recordedFrames)
        }
        isCircleTake = false
    }

    // MARK: - SMPTE Timecode Utilities

    static func currentTimeOfDayFrames(fps: Int, date: Date = Date()) -> Int {
        let clampedFPS = max(1, fps)
        let calendar = Calendar.current
        let components = calendar.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let hours = components.hour ?? 0
        let minutes = components.minute ?? 0
        let seconds = components.second ?? 0
        let nanos = components.nanosecond ?? 0
        let subFrame = Int((Double(nanos) / 1_000_000_000.0) * Double(clampedFPS))
        return (((hours * 60 + minutes) * 60 + seconds) * clampedFPS) + min(subFrame, clampedFPS - 1)
    }

    static func formatSMPTE(totalFrames: Int, fps: Int) -> String {
        let clampedFPS = max(1, fps)
        let safeFrames = max(0, totalFrames) % (24 * 3600 * clampedFPS)
        let frames = safeFrames % clampedFPS
        let totalSeconds = safeFrames / clampedFPS
        let seconds = totalSeconds % 60
        let minutes = (totalSeconds / 60) % 60
        let hours = (totalSeconds / 3600) % 24
        return String(format: "%02d:%02d:%02d:%02d", hours, minutes, seconds, frames)
    }

    /// Encodes 8-byte SMPTE 12M BCD payload for CinemaDNG `TimeCodes` TIFF tag (51043).
    static func smpteBCDBytes(totalFrames: Int, fps: Int) -> [UInt8] {
        let clampedFPS = max(1, fps)
        let safeFrames = max(0, totalFrames) % (24 * 3600 * clampedFPS)
        let f = safeFrames % clampedFPS
        let totalSeconds = safeFrames / clampedFPS
        let s = totalSeconds % 60
        let m = (totalSeconds / 60) % 60
        let h = (totalSeconds / 3600) % 24

        func bcd(_ value: Int) -> UInt8 {
            let clamped = max(0, min(99, value))
            return UInt8(((clamped / 10) << 4) | (clamped % 10))
        }

        // Standard 8-byte CinemaDNG TimeCodes layout: [frames, seconds, minutes, hours, 0, 0, 0, 0]
        return [bcd(f), bcd(s), bcd(m), bcd(h), 0, 0, 0, 0]
    }
}

/// JSON metadata sidecar written alongside every CinemaDNG sequence or MOV clip.
struct ClipSidecarMetadata: Codable {
    let appVersion: String
    let deviceModel: String
    let clipName: String
    let projectName: String
    let cameraID: String
    let reel: String
    let clipNumber: Int
    let scene: String
    let take: Int
    let isCircleTake: Bool
    let engine: String
    let resolutionWidth: Int
    let resolutionHeight: Int
    let resolutionLabel: String
    let targetFPS: Int
    let measuredAverageFPS: Double
    let shutterSeconds: Double
    let shutterLabel: String
    let iso: Float
    let whiteBalanceKelvin: Float
    let whiteBalanceTint: Float
    let lens: String
    let focusPosition: Float
    let timecodeMode: String
    let startTimecode: String
    let endTimecode: String
    let framesRecorded: Int
    let droppedFrames: Int
    let totalBytesWritten: Int64
    let startedAtISO8601: String
    let endedAtISO8601: String
}
