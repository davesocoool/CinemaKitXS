import CoreGraphics
import Foundation

/// GPU video scope overlay selection (Section 5.2).
enum ScopeType: String, CaseIterable, Codable, Identifiable {
    case none
    case waveform
    case rgbParade
    case vectorscope
    case histogram

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .none: return "OFF"
        case .waveform: return "WFM"
        case .rgbParade: return "RGB"
        case .vectorscope: return "VEC"
        case .histogram: return "HIST"
        }
    }

    var displayName: String {
        switch self {
        case .none: return "Off"
        case .waveform: return "Luma Waveform"
        case .rgbParade: return "RGB Parade"
        case .vectorscope: return "Vectorscope"
        case .histogram: return "RGB Histogram"
        }
    }
}

/// Focus peaking edge highlight color (Section 5.3).
enum FocusPeakingColor: String, CaseIterable, Codable, Identifiable {
    case red
    case green
    case cyan
    case yellow

    var id: String { rawValue }
}

/// Focus peaking Sobel threshold level.
enum FocusPeakingSensitivity: String, CaseIterable, Codable, Identifiable {
    case low
    case medium
    case high

    var id: String { rawValue }

    var sobelThreshold: Float {
        switch self {
        case .low: return 0.35
        case .medium: return 0.20
        case .high: return 0.10
        }
    }
}

/// Anamorphic horizontal desqueeze ratios (Section 5.4).
enum AnamorphicDesqueeze: Double, CaseIterable, Codable, Identifiable {
    case x1_0 = 1.0
    case x1_33 = 1.33
    case x1_5 = 1.5
    case x1_55 = 1.55
    case x1_8 = 1.8
    case x2_0 = 2.0

    var id: Double { rawValue }

    var label: String {
        String(format: "%.2gx", rawValue)
    }
}

/// Cinema frame guide aspect ratios (Section 5.4).
enum FrameGuideAspect: String, CaseIterable, Codable, Identifiable {
    case none
    case ratio4x3
    case ratio16x9
    case ratio185
    case ratio200
    case ratio239
    case ratio1x1
    case ratio9x16

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: return "OFF"
        case .ratio4x3: return "4:3"
        case .ratio16x9: return "16:9"
        case .ratio185: return "1.85:1"
        case .ratio200: return "2.00:1"
        case .ratio239: return "2.39:1"
        case .ratio1x1: return "1:1"
        case .ratio9x16: return "9:16"
        }
    }

    var numericRatio: Double? {
        switch self {
        case .none: return nil
        case .ratio4x3: return 4.0 / 3.0
        case .ratio16x9: return 16.0 / 9.0
        case .ratio185: return 1.85
        case .ratio200: return 2.00
        case .ratio239: return 2.39
        case .ratio1x1: return 1.0
        case .ratio9x16: return 9.0 / 16.0
        }
    }
}

/// Matte mask opacity behind frame guides.
enum MatteOpacity: Double, CaseIterable, Codable, Identifiable {
    case clear = 0.0
    case light = 0.25
    case medium = 0.50
    case heavy = 0.80
    case solid = 1.0

    var id: Double { rawValue }

    var label: String {
        "\(Int(rawValue * 100))%"
    }
}

/// 3D LUT pipeline behavior (Section 5.1).
enum LUTApplicationMode: String, CaseIterable, Codable, Identifiable {
    case viewAssist
    case bakeIn

    var id: String { rawValue }

    var label: String {
        switch self {
        case .viewAssist: return "View Assist"
        case .bakeIn: return "Bake-In"
        }
    }
}

/// Full monitoring suite state shared across the HUD and Metal pipeline.
struct MonitoringConfig: Codable, Equatable {
    // Scopes & LUT
    var activeScope: ScopeType = .none
    var isLUTEnabled: Bool = false
    var selectedLUTName: String = "SLog3_to_Rec709"
    var lutMode: LUTApplicationMode = .viewAssist

    // Exposure & Focus Assists
    var isFalseColorEnabled: Bool = false
    var isZebra1Enabled: Bool = false
    var zebra1ThresholdIRE: Float = 70.0
    var isZebra2Enabled: Bool = false
    var zebra2ThresholdIRE: Float = 95.0
    var isFocusPeakingEnabled: Bool = false
    var peakingColor: FocusPeakingColor = .red
    var peakingSensitivity: FocusPeakingSensitivity = .medium

    /// Viewfinder punch-in zoom: 1.0 (off), 2.0 (2x), 4.0 (4x). Never alters recorded image.
    var loupeZoomFactor: CGFloat = 1.0

    // Framing, Anamorphic & Leveling
    var desqueeze: AnamorphicDesqueeze = .x1_0
    var frameGuide: FrameGuideAspect = .ratio239
    var matteOpacity: MatteOpacity = .medium
    var showRuleOfThirds: Bool = false
    var showCenterCrosshair: Bool = true
    var showSafeZones: Bool = false
    var showSpiritLevel: Bool = false

    // UI & Thermal Convenience
    var isControlLocked: Bool = false
    var isCleanFeedEnabled: Bool = false
    var dimScreenDuringLongTakes: Bool = false

    mutating func cycleLoupeZoom() {
        switch loupeZoomFactor {
        case ..<1.5:
            loupeZoomFactor = 2.0
        case 1.5..<3.0:
            loupeZoomFactor = 4.0
        default:
            loupeZoomFactor = 1.0
        }
    }

    mutating func cycleFrameGuide() {
        let all = FrameGuideAspect.allCases
        guard let currentIndex = all.firstIndex(of: frameGuide) else {
            frameGuide = .none
            return
        }
        let nextIndex = (currentIndex + 1) % all.count
        frameGuide = all[nextIndex]
    }
}
