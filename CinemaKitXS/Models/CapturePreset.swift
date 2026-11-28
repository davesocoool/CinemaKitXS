import AVFoundation
import Foundation

/// Switchable three-engine capture architecture defined in CinemaKit XS spec.
enum CaptureEngine: String, CaseIterable, Codable, Identifiable {
    case raw
    case directLog
    case video

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .raw: return "RAW"
        case .directLog: return "LOG"
        case .video: return "VID"
        }
    }

    var displayName: String {
        switch self {
        case .raw: return "CinemaDNG RAW"
        case .directLog: return "DirectLog 10-Bit"
        case .video: return "Cinema Video"
        }
    }

    var subtitle: String {
        switch self {
        case .raw: return "14-bit Bayer .dng sequence"
        case .directLog: return "GPU Debayer Log -> HEVC 10-bit"
        case .video: return "Long takes & 60p HEVC .mov"
        }
    }

    /// Engine A (CinemaDNG RAW) is implemented in Phase 1; Engines B & C arrive in Phase 2.
    var isImplemented: Bool {
        switch self {
        case .raw: return true
        case .directLog, .video: return false
        }
    }
}

/// Resolution and aspect ratio targets from Section 3 of the specification.
enum ResolutionMode: String, CaseIterable, Codable, Identifiable {
    case openGate4K
    case openGate2K
    case dci4K
    case uhd4K
    case dci2K
    case fhd
    case scope239

    var id: String { rawValue }

    var width: Int {
        switch self {
        case .openGate4K: return 4032
        case .openGate2K: return 2016
        case .dci4K: return 4032
        case .uhd4K: return 3840
        case .dci2K: return 2048
        case .fhd: return 1920
        case .scope239: return 3840
        }
    }

    var height: Int {
        switch self {
        case .openGate4K: return 3024
        case .openGate2K: return 1512
        case .dci4K: return 2126
        case .uhd4K: return 2160
        case .dci2K: return 1080
        case .fhd: return 1080
        case .scope239: return 1608
        }
    }

    var shortLabel: String {
        switch self {
        case .openGate4K: return "4K OG"
        case .openGate2K: return "2K OG"
        case .dci4K: return "4K DCI"
        case .uhd4K: return "4K UHD"
        case .dci2K: return "2K DCI"
        case .fhd: return "FHD"
        case .scope239: return "2.39:1"
        }
    }

    var displayName: String {
        switch self {
        case .openGate4K: return "4K Open Gate (4032×3024)"
        case .openGate2K: return "2K Open Gate Binned (2016×1512)"
        case .dci4K: return "4K DCI (4032×2126)"
        case .uhd4K: return "4K UHD (3840×2160)"
        case .dci2K: return "2K DCI (2048×1080)"
        case .fhd: return "FHD 1080p (1920×1080)"
        case .scope239: return "2.39:1 Scope (3840×1608)"
        }
    }

    var aspectRatio: Double {
        Double(width) / Double(height)
    }

    var isFullOpenGateSensor: Bool {
        self == .openGate4K
    }

    /// 2K Open Gate performs phase-preserving 2x2 RGGB Bayer pixel binning for high-rate RAW stability.
    var usesRaw2x2Binning: Bool {
        self == .openGate2K
    }

    func supportedFrameRates(for engine: CaptureEngine) -> [Int] {
        switch engine {
        case .raw, .directLog:
            return [24, 25, 30]
        case .video:
            switch self {
            case .openGate4K, .openGate2K, .dci4K, .scope239:
                return [24, 25, 30]
            case .uhd4K, .dci2K:
                return [24, 25, 30, 60]
            case .fhd:
                return [24, 25, 30, 60, 120]
            }
        }
    }
}

/// Mathematical Log and delivery transfer profiles (Section 4).
enum LogProfile: String, CaseIterable, Codable, Identifiable {
    case slog3
    case clog3
    case clog2
    case logC3
    case rec709

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .slog3: return "S-Log3"
        case .clog3: return "C-Log3"
        case .clog2: return "C-Log2"
        case .logC3: return "LogC3"
        case .rec709: return "Rec.709"
        }
    }

    var colorGamut: String {
        switch self {
        case .slog3: return "S-Gamut3.Cine"
        case .clog3, .clog2: return "Cinema Gamut"
        case .logC3: return "ARRI Wide Gamut 3"
        case .rec709: return "ITU-R BT.709"
        }
    }
}

/// Physical rear lenses on iPhone XS Max (never virtual multi-cam for RAW).
enum CameraLens: String, CaseIterable, Codable, Identifiable {
    case wide26mm
    case tele52mm

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .wide26mm: return "26mm"
        case .tele52mm: return "52mm"
        }
    }

    var displayName: String {
        switch self {
        case .wide26mm: return "26mm Wide f/1.8"
        case .tele52mm: return "52mm Tele f/2.4"
        }
    }

    var apertureLabel: String {
        switch self {
        case .wide26mm: return "f/1.8"
        case .tele52mm: return "f/2.4"
        }
    }

    var avDeviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .wide26mm: return .builtInWideAngleCamera
        case .tele52mm: return .builtInTelephotoCamera
        }
    }
}

/// Standard cinema rotary shutter angles.
enum ShutterAngle: Double, CaseIterable, Codable, Identifiable {
    case deg45 = 45.0
    case deg90 = 90.0
    case deg144 = 144.0
    case deg172_8 = 172.8
    case deg180 = 180.0
    case deg270 = 270.0
    case deg360 = 360.0

    var id: Double { rawValue }

    var label: String {
        if rawValue.truncatingRemainder(dividingBy: 1.0) == 0 {
            return "\(Int(rawValue))°"
        }
        return String(format: "%.1f°", rawValue)
    }

    func exposureDurationSeconds(forFPS fps: Int) -> Double {
        let clampedFPS = Double(max(fps, 1))
        return rawValue / (360.0 * clampedFPS)
    }
}

/// Quick white balance Kelvin / Tint presets.
enum WhiteBalancePreset: String, CaseIterable, Identifiable {
    case tungsten
    case fluorescent
    case daylight
    case cloudy
    case shade

    var id: String { rawValue }

    var label: String {
        switch self {
        case .tungsten: return "3200K"
        case .fluorescent: return "4200K"
        case .daylight: return "5600K"
        case .cloudy: return "6500K"
        case .shade: return "7000K"
        }
    }

    var title: String {
        switch self {
        case .tungsten: return "Tungsten"
        case .fluorescent: return "Fluor"
        case .daylight: return "Daylight"
        case .cloudy: return "Cloudy"
        case .shade: return "Shade"
        }
    }

    var kelvin: Float {
        switch self {
        case .tungsten: return 3200
        case .fluorescent: return 4200
        case .daylight: return 5600
        case .cloudy: return 6500
        case .shade: return 7000
        }
    }

    var tint: Float {
        switch self {
        case .fluorescent: return 10
        case .cloudy: return 5
        default: return 0
        }
    }
}

/// Complete active capture configuration shared by the camera session, capture engines, and HUD.
struct CapturePreset: Codable, Equatable {
    var engine: CaptureEngine = .raw
    var resolution: ResolutionMode = .openGate4K
    var fps: Int = 24
    var logProfile: LogProfile = .slog3
    var bitrateMbps: Int = 150
    var lens: CameraLens = .wide26mm

    // Exposure
    var isAutoExposure: Bool = false
    var shutterAngleLock: Bool = true
    var shutterAngle: ShutterAngle = .deg180
    var manualShutterSeconds: Double = 1.0 / 48.0
    var iso: Float = 100.0

    // White Balance
    var isAutoWhiteBalance: Bool = false
    var kelvin: Float = 5600.0
    var tint: Float = 0.0

    // Focus & Optics
    var isAutoFocus: Bool = false
    var manualFocusPosition: Float = 0.5
    var lockFocusOnRecord: Bool = true
    var lockStabilization: Bool = true

    // A12 RAM Ceiling Safeguard (Engine A hard cap: 4...10, default 6)
    var maxInFlightRawFrames: Int = 6

    var effectiveShutterSeconds: Double {
        if shutterAngleLock {
            return shutterAngle.exposureDurationSeconds(forFPS: fps)
        }
        return manualShutterSeconds
    }

    var formattedShutterSpeed: String {
        let seconds = max(effectiveShutterSeconds, 1.0 / 8000.0)
        if seconds >= 0.5 {
            return String(format: "%.1fs", seconds)
        }
        let denominator = max(1, Int((1.0 / seconds).rounded()))
        return "1/\(denominator)"
    }

    var formattedShutterBadge: String {
        if isAutoExposure {
            return "AUTO"
        }
        if shutterAngleLock {
            return "\(shutterAngle.label) · \(formattedShutterSpeed)"
        }
        return formattedShutterSpeed
    }

    var formatSummaryBadge: String {
        switch engine {
        case .raw:
            return "RAW · \(resolution.shortLabel) · \(fps)p"
        case .directLog:
            return "\(logProfile.shortLabel) · \(resolution.shortLabel) · \(fps)p"
        case .video:
            return "VID · \(resolution.shortLabel) · \(fps)p"
        }
    }

    /// Estimated disk throughput in bytes per second for live remaining record time calculations.
    var estimatedBytesPerSecond: Double {
        switch engine {
        case .raw:
            // 16-bit container per 14-bit Bayer sample + ~3% DNG IFD/calibration metadata overhead
            let bytesPerFrame = Double(resolution.width * resolution.height * 2) * 1.03
            return bytesPerFrame * Double(max(fps, 1))
        case .directLog, .video:
            return (Double(max(bitrateMbps, 10)) * 1_000_000.0) / 8.0
        }
    }

    /// Standard cinema manual shutter speed stops from 1/24s to 1/8000s.
    static let standardManualShutterDenominators: [Int] = [
        24, 25, 30, 48, 50, 60, 96, 100, 120, 180, 200, 250, 500, 1000, 2000, 4000, 8000
    ]
}
