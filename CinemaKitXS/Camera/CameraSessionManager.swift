import AVFoundation
import Combine
import CoreMedia
import Foundation
import UIKit

/// Manages the single-camera `AVCaptureSession`, physical lens selection (Wide 26mm / Tele 52mm),
/// 4:3 Open Gate sensor format selection, and strictly clamped manual exposure/focus/WB locks.
final class CameraSessionManager: NSObject, ObservableObject {
    let session = AVCaptureSession()
    let photoOutput = AVCapturePhotoOutput()

    private let sessionQueue = DispatchQueue(
        label: "com.cinemakitxs.camera.session",
        qos: .userInitiated
    )

    @Published private(set) var authorizationStatus: AVAuthorizationStatus
    @Published private(set) var isSessionRunning: Bool = false
    @Published private(set) var activeDevice: AVCaptureDevice?
    @Published private(set) var availableLenses: [CameraLens] = [.wide26mm]

    // Active format hardware limits for UI sliders
    @Published private(set) var minISO: Float = 24.0
    @Published private(set) var maxISO: Float = 2000.0
    @Published private(set) var minExposureDurationSeconds: Double = 1.0 / 8000.0
    @Published private(set) var maxExposureDurationSeconds: Double = 1.0 / 24.0
    @Published private(set) var isRawCaptureSupported: Bool = false

    // Live hardware readouts (updated via KVO)
    @Published private(set) var liveISO: Float = 100.0
    @Published private(set) var liveExposureDurationSeconds: Double = 1.0 / 48.0
    @Published private(set) var liveLensPosition: Float = 0.5
    @Published private(set) var liveExposureTargetOffset: Float = 0.0
    @Published private(set) var lastErrorMessage: String?

    private var currentVideoInput: AVCaptureDeviceInput?
    private var deviceObservations: [NSKeyValueObservation] = []
    private var isConfigured = false

    override init() {
        self.authorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
        super.init()
        discoverAvailableLenses()
    }

    deinit {
        invalidateDeviceObservations()
    }

    // MARK: - Permissions & Lifecycle

    func requestAccessAndStart(preset: CapturePreset) {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        DispatchQueue.main.async {
            self.authorizationStatus = status
        }

        switch status {
        case .authorized:
            configureAndStart(preset: preset)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                let updatedStatus = AVCaptureDevice.authorizationStatus(for: .video)
                DispatchQueue.main.async {
                    self.authorizationStatus = updatedStatus
                }
                if granted {
                    self.configureAndStart(preset: preset)
                } else {
                    self.publishError("Camera permission denied. Enable Camera access in iOS Settings.")
                }
            }
        default:
            publishError("Camera permission is required. Enable access in iOS Settings.")
        }
    }

    func startSession() {
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, !self.session.isRunning else { return }
            self.session.startRunning()
            DispatchQueue.main.async {
                self.isSessionRunning = self.session.isRunning
            }
        }
    }

    func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
            DispatchQueue.main.async {
                self.isSessionRunning = false
            }
        }
    }

    // MARK: - Session & Format Configuration

    func configureAndStart(preset: CapturePreset) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureSessionLocked(preset: preset)
            if self.isConfigured && !self.session.isRunning {
                self.session.startRunning()
            }
            DispatchQueue.main.async {
                self.isSessionRunning = self.session.isRunning
            }
        }
    }

    func reconfigure(for preset: CapturePreset) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureSessionLocked(preset: preset)
        }
    }

    private func discoverAvailableLenses() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInTelephotoCamera],
            mediaType: .video,
            position: .back
        )
        var found: [CameraLens] = []
        if discovery.devices.contains(where: { $0.deviceType == .builtInWideAngleCamera }) {
            found.append(.wide26mm)
        }
        if discovery.devices.contains(where: { $0.deviceType == .builtInTelephotoCamera }) {
            found.append(.tele52mm)
        }
        let result = found.isEmpty ? [.wide26mm] : found
        DispatchQueue.main.async {
            self.availableLenses = result
        }
    }

    private func configureSessionLocked(preset: CapturePreset) {
        guard let device = physicalDevice(for: preset.lens)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            publishError("No compatible physical rear camera found on this device.")
            return
        }

        session.beginConfiguration()
        // `.inputPriority` ensures our chosen 4:3 Open Gate activeFormat is never overridden.
        session.sessionPreset = .inputPriority

        do {
            if currentVideoInput?.device.uniqueID != device.uniqueID {
                if let existing = currentVideoInput {
                    session.removeInput(existing)
                }
                let newInput = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(newInput) else {
                    session.commitConfiguration()
                    publishError("Unable to attach camera input for \(preset.lens.displayName).")
                    return
                }
                session.addInput(newInput)
                currentVideoInput = newInput
            }

            if !session.outputs.contains(photoOutput) {
                guard session.canAddOutput(photoOutput) else {
                    session.commitConfiguration()
                    publishError("Unable to attach AVCapturePhotoOutput to session.")
                    return
                }
                session.addOutput(photoOutput)
            }

            if let bestFormat = selectBestFormat(for: device, preset: preset) {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }

                device.activeFormat = bestFormat

                // Disable ISP video HDR to keep preview/capture clean and linear-predictable.
                if bestFormat.isVideoHDRSupported {
                    device.automaticallyAdjustsVideoHDREnabled = false
                    device.isVideoHDREnabled = false
                }

                // Lock frame duration cleanly within active format supported ranges.
                applyFrameRateLocked(fps: preset.fps, device: device, format: bestFormat)

                // Unlock full 12MP (4032x3024) max photo dimensions for Bayer RAW Open Gate.
                if let maxDims = bestFormat.supportedMaxPhotoDimensions.max(by: {
                    Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height)
                }) {
                    photoOutput.maxPhotoDimensions = maxDims
                }
            }

            photoOutput.maxPhotoQualityPrioritization = .speed

            if let photoConnection = photoOutput.connection(with: .video) {
                if photoConnection.isVideoStabilizationSupported {
                    photoConnection.preferredVideoStabilizationMode = preset.lockStabilization ? .off : .standard
                }
            }

            session.commitConfiguration()
            isConfigured = true

            // Apply initial manual exposure, white balance, and focus locks cleanly clamped.
            applyExposureLocked(device: device, preset: preset)
            applyWhiteBalanceLocked(device: device, preset: preset)
            applyFocusLocked(device: device, preset: preset)

            let rawSupported = photoOutput.availableRawPhotoPixelFormatTypes.contains(kCVPixelFormatType_14Bayer_RGGB)
                || photoOutput.availableRawPhotoPixelFormatTypes.contains(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) })

            let fmt = device.activeFormat
            let fmtMinISO = fmt.minISO
            let fmtMaxISO = fmt.maxISO
            let fmtMinExp = max(1.0 / 8000.0, CMTimeGetSeconds(fmt.minExposureDuration))
            let fmtMaxExp = min(1.0, CMTimeGetSeconds(fmt.maxExposureDuration))

            observeDeviceTelemetry(device)

            DispatchQueue.main.async {
                self.activeDevice = device
                self.minISO = fmtMinISO
                self.maxISO = fmtMaxISO
                self.minExposureDurationSeconds = fmtMinExp
                self.maxExposureDurationSeconds = fmtMaxExp
                self.isRawCaptureSupported = rawSupported
                self.lastErrorMessage = nil
            }
        } catch {
            session.commitConfiguration()
            publishError("Camera configuration failed: \(error.localizedDescription)")
        }
    }

    private func physicalDevice(for lens: CameraLens) -> AVCaptureDevice? {
        AVCaptureDevice.default(lens.avDeviceType, for: .video, position: .back)
    }

    /// Selects the highest-quality 4:3 full-sensor Open Gate format supporting target FPS and 12MP Bayer RAW.
    private func selectBestFormat(for device: AVCaptureDevice, preset: CapturePreset) -> AVCaptureDevice.Format? {
        let targetFPS = Double(preset.fps)
        let wantsFourByThree = preset.engine == .raw || preset.engine == .directLog
            || preset.resolution == .openGate4K || preset.resolution == .openGate2K

        let candidates = device.formats.filter { format in
            guard CMFormatDescriptionGetMediaType(format.formatDescription) == kCMMediaType_Video else {
                return false
            }
            let supportsFPS = format.videoSupportedFrameRateRanges.contains { range in
                range.minFrameRate <= targetFPS && targetFPS <= range.maxFrameRate
            }
            return supportsFPS
        }

        guard !candidates.isEmpty else { return device.formats.first }

        return candidates.max { lhs, rhs in
            scoreFormat(lhs, wantsFourByThree: wantsFourByThree, targetFPS: targetFPS)
                < scoreFormat(rhs, wantsFourByThree: wantsFourByThree, targetFPS: targetFPS)
        }
    }

    private func scoreFormat(_ format: AVCaptureDevice.Format, wantsFourByThree: Bool, targetFPS: Double) -> Double {
        let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let width = Double(dims.width)
        let height = Double(max(1, dims.height))
        let ratio = width / height

        let maxPhotoArea = format.supportedMaxPhotoDimensions
            .map { Double($0.width) * Double($0.height) }
            .max() ?? 0.0

        var score = 0.0

        // Strongly prioritize formats exposing full 12MP (4032x3024 ≈ 12.19M px) sensor area.
        if maxPhotoArea >= 12_000_000 {
            score += 10_000.0
        } else {
            score += maxPhotoArea / 2_000.0
        }

        // Aspect ratio match: 4:3 (~1.333) for Open Gate/RAW, 16:9 (~1.778) for widescreen video.
        let targetRatio = wantsFourByThree ? (4.0 / 3.0) : (16.0 / 9.0)
        let ratioDelta = abs(ratio - targetRatio)
        if ratioDelta < 0.05 {
            score += 5_000.0
        } else {
            score -= ratioDelta * 3_000.0
        }

        // Prefer unbinned full-readout formats for maximum sharpness and dynamic range.
        if !format.isVideoBinned {
            score += 1_500.0
        }

        // Prefer crisp preview resolution up to 4K without starving A12 thermal headroom.
        let pixelCount = width * height
        if pixelCount >= 1_920 * 1_080 && pixelCount <= 4_032 * 3_024 {
            score += 1_000.0 + (pixelCount / 100_000.0)
        }

        // Prefer standard 8-bit 420f/420v preview formats supported cleanly by AVFoundation.
        let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
        if subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
            subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            score += 500.0
        }

        // Small preference for tighter max FPS ceiling close to target (avoids high-speed binned modes at 24p).
        let maxSupportedFPS = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 60.0
        if maxSupportedFPS <= max(60.0, targetFPS) {
            score += 250.0
        }

        return score
    }

    private func applyFrameRateLocked(fps: Int, device: AVCaptureDevice, format: AVCaptureDevice.Format) {
        let targetDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        guard let matchingRange = format.videoSupportedFrameRateRanges.first(where: {
            $0.minFrameRate <= Double(fps) && Double(fps) <= $0.maxFrameRate
        }) else {
            return
        }
        let clampedDuration = clampCMTime(
            targetDuration,
            min: matchingRange.minFrameDuration,
            max: matchingRange.maxFrameDuration
        )
        device.activeVideoMinFrameDuration = clampedDuration
        device.activeVideoMaxFrameDuration = clampedDuration
    }

    // MARK: - Manual Pro Cinematography Controls (Strictly Clamped)

    func updateExposure(preset: CapturePreset) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoInput?.device else { return }
            self.applyExposureLocked(device: device, preset: preset)
        }
    }

    func updateWhiteBalance(preset: CapturePreset) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoInput?.device else { return }
            self.applyWhiteBalanceLocked(device: device, preset: preset)
        }
    }

    func updateFocus(preset: CapturePreset) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoInput?.device else { return }
            self.applyFocusLocked(device: device, preset: preset)
        }
    }

    func lockFocusAtCurrentPosition() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if device.isFocusModeSupported(.locked) && device.isLockingFocusWithCustomLensPositionSupported {
                    let currentPosition = max(0.0, min(1.0, device.lensPosition))
                    device.setFocusModeLocked(lensPosition: currentPosition, completionHandler: nil)
                }
            } catch {
                self.publishError("Failed to lock focus: \(error.localizedDescription)")
            }
        }
    }

    func tapToFocus(at normalizedPoint: CGPoint, lockExposureToo: Bool = false) {
        let clampedPoint = CGPoint(
            x: max(0.0, min(1.0, normalizedPoint.x)),
            y: max(0.0, min(1.0, normalizedPoint.y))
        )
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentVideoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }

                if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.autoFocus) {
                    device.focusPointOfInterest = clampedPoint
                    device.focusMode = .autoFocus
                }
                if lockExposureToo && device.isExposurePointOfInterestSupported && device.isExposureModeSupported(.autoExpose) {
                    device.exposurePointOfInterest = clampedPoint
                    device.exposureMode = .autoExpose
                }
            } catch {
                self.publishError("Tap-to-focus failed: \(error.localizedDescription)")
            }
        }
    }

    func updateStabilization(locked: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if let connection = self.photoOutput.connection(with: .video),
               connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = locked ? .off : .standard
            }
        }
    }

    private func applyExposureLocked(device: AVCaptureDevice, preset: CapturePreset) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            if preset.isAutoExposure {
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                return
            }

            guard device.isExposureModeSupported(.custom) else { return }

            let format = device.activeFormat
            let clampedISO = max(format.minISO, min(format.maxISO, preset.iso))

            // Clamp shutter duration strictly to format bounds and frame interval ceiling.
            let frameCeiling = 1.0 / Double(max(1, preset.fps))
            let desiredSeconds = min(preset.effectiveShutterSeconds, frameCeiling)
            let desiredCMTime = CMTimeMakeWithSeconds(desiredSeconds, preferredTimescale: 1_000_000)
            let clampedDuration = clampCMTime(
                desiredCMTime,
                min: format.minExposureDuration,
                max: format.maxExposureDuration
            )

            device.setExposureModeCustom(duration: clampedDuration, iso: clampedISO, completionHandler: nil)
        } catch {
            publishError("Failed to apply exposure settings: \(error.localizedDescription)")
        }
    }

    private func applyWhiteBalanceLocked(device: AVCaptureDevice, preset: CapturePreset) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            if preset.isAutoWhiteBalance {
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                return
            }

            guard device.isWhiteBalanceModeSupported(.locked) else { return }

            let clampedKelvin = max(2000.0, min(10000.0, preset.kelvin))
            let clampedTint = max(-150.0, min(150.0, preset.tint))
            let tempAndTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                temperature: clampedKelvin,
                tint: clampedTint
            )
            let rawGains = device.deviceWhiteBalanceGains(for: tempAndTint)
            let maxGain = max(1.0, device.maxWhiteBalanceGain)
            let clampedGains = AVCaptureDevice.WhiteBalanceGains(
                redGain: max(1.0, min(maxGain, rawGains.redGain)),
                greenGain: max(1.0, min(maxGain, rawGains.greenGain)),
                blueGain: max(1.0, min(maxGain, rawGains.blueGain))
            )

            device.setWhiteBalanceModeLocked(with: clampedGains, completionHandler: nil)
        } catch {
            publishError("Failed to apply white balance: \(error.localizedDescription)")
        }
    }

    private func applyFocusLocked(device: AVCaptureDevice, preset: CapturePreset) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            if preset.isAutoFocus {
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                return
            }

            guard device.isFocusModeSupported(.locked),
                  device.isLockingFocusWithCustomLensPositionSupported else { return }

            let clampedPosition = max(0.0, min(1.0, preset.manualFocusPosition))
            device.setFocusModeLocked(lensPosition: clampedPosition, completionHandler: nil)
        } catch {
            publishError("Failed to apply focus position: \(error.localizedDescription)")
        }
    }

    // MARK: - Device KVO Telemetry

    private func observeDeviceTelemetry(_ device: AVCaptureDevice) {
        invalidateDeviceObservations()

        let isoObs = device.observe(\.iso, options: [.initial, .new]) { [weak self] dev, _ in
            let value = dev.iso
            DispatchQueue.main.async {
                self?.liveISO = value
            }
        }

        let expObs = device.observe(\.exposureDuration, options: [.initial, .new]) { [weak self] dev, _ in
            let seconds = CMTimeGetSeconds(dev.exposureDuration)
            DispatchQueue.main.async {
                self?.liveExposureDurationSeconds = seconds.isFinite ? seconds : (1.0 / 48.0)
            }
        }

        let focusObs = device.observe(\.lensPosition, options: [.initial, .new]) { [weak self] dev, _ in
            let pos = dev.lensPosition
            DispatchQueue.main.async {
                self?.liveLensPosition = pos
            }
        }

        let offsetObs = device.observe(\.exposureTargetOffset, options: [.initial, .new]) { [weak self] dev, _ in
            let offset = dev.exposureTargetOffset
            DispatchQueue.main.async {
                self?.liveExposureTargetOffset = offset
            }
        }

        deviceObservations = [isoObs, expObs, focusObs, offsetObs]
    }

    private func invalidateDeviceObservations() {
        for observation in deviceObservations {
            observation.invalidate()
        }
        deviceObservations.removeAll()
    }

    // MARK: - Helpers

    private func clampCMTime(_ value: CMTime, min lower: CMTime, max upper: CMTime) -> CMTime {
        if CMTimeCompare(value, lower) < 0 { return lower }
        if CMTimeCompare(value, upper) > 0 { return upper }
        return value
    }

    private func publishError(_ message: String) {
        DispatchQueue.main.async {
            self.lastErrorMessage = message
        }
    }
}
