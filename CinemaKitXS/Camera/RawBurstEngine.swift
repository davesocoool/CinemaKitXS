import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import os

/// Engine A — CinemaDNG RAW Burst Engine (Section 2 & 8).
/// Drives `AVCapturePhotoOutput` (14-bit Bayer RGGB RAW, `processedFormat: nil`, `.speed`)
/// on a high-precision `DispatchSourceTimer`, strictly capped by a `DispatchSemaphore` to stay
/// well within the iPhone XS Max 4 GB RAM ceiling.
final class RawBurstEngine: NSObject, ObservableObject {
    @Published private(set) var isRecording: Bool = false
    @Published private(set) var framesRecorded: Int = 0
    @Published private(set) var droppedFrames: Int = 0
    @Published private(set) var inFlightFrames: Int = 0
    @Published private(set) var measuredFPS: Double = 0.0
    @Published private(set) var elapsedSeconds: TimeInterval = 0.0
    @Published private(set) var currentTimecode: String = "00:00:00:00"
    @Published private(set) var lastClipURL: URL?
    @Published private(set) var lastErrorMessage: String?

    private let cameraManager: CameraSessionManager
    private let diskWriter: DiskWriterQueue
    private let healthMonitor: SystemHealthMonitor

    private let timerQueue = DispatchQueue(
        label: "com.cinemakitxs.rawburst.timer",
        qos: .userInteractive
    )
    private var captureTimer: DispatchSourceTimer?
    private var telemetryTimer: DispatchSourceTimer?

    private let stateLock = OSAllocatedUnfairLock(initialState: RecordingState())

    private struct InFlightCapture {
        let frameIndex: Int
        let timecodeFrames: Int
        let fileURL: URL
        let runSemaphore: DispatchSemaphore
        var handedOffToDisk: Bool
    }

    private struct RecordingState {
        var isRecording: Bool = false
        var activeSemaphore: DispatchSemaphore?
        var clipDirectory: URL?
        var clipName: String = ""
        var preset: CapturePreset = CapturePreset()
        var slate: SlateMetadata = SlateMetadata()
        var startTimecodeFrames: Int = 0
        var startDate: Date = Date()
        var startMonotonicTime: CFAbsoluteTime = 0
        var nextFrameIndex: Int = 1
        var framesWritten: Int = 0
        var droppedFrames: Int = 0
        var inFlightCount: Int = 0
        var inFlightMap: [Int64: InFlightCapture] = [:]
        var rollingTimestamps: [CFAbsoluteTime] = []
        var cachedCalibration: DNGCalibrationMetadata?
    }

    init(
        cameraManager: CameraSessionManager,
        diskWriter: DiskWriterQueue,
        healthMonitor: SystemHealthMonitor
    ) {
        self.cameraManager = cameraManager
        self.diskWriter = diskWriter
        self.healthMonitor = healthMonitor
        super.init()
    }

    deinit {
        captureTimer?.cancel()
        telemetryTimer?.cancel()
    }

    // MARK: - Start / Stop Recording

    func startRecording(preset: CapturePreset, slate: SlateMetadata) {
        guard !isRecording else { return }

        guard cameraManager.isSessionRunning else {
            publishError("Camera session is not running.")
            return
        }

        guard let rawPixelFormat = resolveBayerRawFormat() else {
            publishError("14-bit Bayer RAW capture is unavailable for the active camera format.")
            return
        }

        guard !healthMonitor.isStorageFloorReached else {
            publishError("Free storage is below the safety floor. Free up space to record.")
            return
        }

        if preset.lockFocusOnRecord {
            cameraManager.lockFocusAtCurrentPosition()
        }

        let startDate = Date()
        let folderName = slate.clipFolderName(preset: preset, date: startDate)

        let clipDirectory: URL
        do {
            clipDirectory = try diskWriter.createClipDirectory(named: folderName)
        } catch {
            publishError(error.localizedDescription)
            return
        }

        let cap = max(4, min(10, preset.maxInFlightRawFrames))
        let runSemaphore = DispatchSemaphore(value: cap)
        diskWriter.resetClipMetrics()

        let startTCFrames: Int
        switch slate.timecodeMode {
        case .freeRun:
            startTCFrames = SlateMetadata.currentTimeOfDayFrames(fps: preset.fps, date: startDate)
        case .recordRun:
            startTCFrames = slate.recordRunFrames
        case .clipReset:
            startTCFrames = 0
        }

        let nowMonotonic = CFAbsoluteTimeGetCurrent()
        stateLock.withLock { state in
            state.isRecording = true
            state.activeSemaphore = runSemaphore
            state.clipDirectory = clipDirectory
            state.clipName = folderName
            state.preset = preset
            state.slate = slate
            state.startTimecodeFrames = startTCFrames
            state.startDate = startDate
            state.startMonotonicTime = nowMonotonic
            state.nextFrameIndex = 1
            state.framesWritten = 0
            state.droppedFrames = 0
            state.inFlightCount = 0
            state.rollingTimestamps.removeAll()
        }

        DispatchQueue.main.async {
            self.isRecording = true
            self.framesRecorded = 0
            self.droppedFrames = 0
            self.inFlightFrames = 0
            self.measuredFPS = 0.0
            self.elapsedSeconds = 0.0
            self.currentTimecode = SlateMetadata.formatSMPTE(totalFrames: startTCFrames, fps: preset.fps)
            self.lastErrorMessage = nil
        }

        startCaptureTimer(fps: preset.fps, rawPixelFormat: rawPixelFormat)
        startTelemetryRefreshTimer()
    }

    func stopRecording(onCompleted: ((Int, URL?) -> Void)? = nil) {
        let wasRecording = stateLock.withLock { state -> Bool in
            guard state.isRecording else { return false }
            state.isRecording = false
            return true
        }
        guard wasRecording else {
            onCompleted?(0, lastClipURL)
            return
        }

        captureTimer?.cancel()
        captureTimer = nil
        telemetryTimer?.cancel()
        telemetryTimer = nil

        // Drain all queued NVMe frame writes cleanly before finalizing metadata.json.
        diskWriter.notifyWhenDrained { [weak self] in
            guard let self else { return }

            let endDate = Date()
            let snapshot = self.stateLock.withLock { state in
                (
                    clipDirectory: state.clipDirectory,
                    clipName: state.clipName,
                    preset: state.preset,
                    slate: state.slate,
                    startTimecodeFrames: state.startTimecodeFrames,
                    startDate: state.startDate,
                    elapsed: max(0.001, CFAbsoluteTimeGetCurrent() - state.startMonotonicTime),
                    framesWritten: state.framesWritten,
                    droppedFrames: state.droppedFrames
                )
            }

            if let clipDir = snapshot.clipDirectory {
                let isoFormatter = ISO8601DateFormatter()
                let endTCFrames = snapshot.startTimecodeFrames + snapshot.framesWritten
                let sidecar = ClipSidecarMetadata(
                    appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
                    deviceModel: "iPhone XS Max",
                    clipName: snapshot.clipName,
                    projectName: snapshot.slate.projectName,
                    cameraID: snapshot.slate.sanitizedCameraID,
                    reel: snapshot.slate.formattedReel,
                    clipNumber: snapshot.slate.clipNumber,
                    scene: snapshot.slate.sanitizedScene,
                    take: snapshot.slate.take,
                    isCircleTake: snapshot.slate.isCircleTake,
                    engine: snapshot.preset.engine.displayName,
                    resolutionWidth: snapshot.preset.resolution.width,
                    resolutionHeight: snapshot.preset.resolution.height,
                    resolutionLabel: snapshot.preset.resolution.displayName,
                    targetFPS: snapshot.preset.fps,
                    measuredAverageFPS: Double(snapshot.framesWritten) / snapshot.elapsed,
                    shutterSeconds: snapshot.preset.effectiveShutterSeconds,
                    shutterLabel: snapshot.preset.formattedShutterBadge,
                    iso: snapshot.preset.iso,
                    whiteBalanceKelvin: snapshot.preset.kelvin,
                    whiteBalanceTint: snapshot.preset.tint,
                    lens: snapshot.preset.lens.displayName,
                    focusPosition: snapshot.preset.manualFocusPosition,
                    timecodeMode: snapshot.slate.timecodeMode.displayName,
                    startTimecode: SlateMetadata.formatSMPTE(totalFrames: snapshot.startTimecodeFrames, fps: snapshot.preset.fps),
                    endTimecode: SlateMetadata.formatSMPTE(totalFrames: endTCFrames, fps: snapshot.preset.fps),
                    framesRecorded: snapshot.framesWritten,
                    droppedFrames: snapshot.droppedFrames,
                    totalBytesWritten: self.diskWriter.totalClipBytesWritten,
                    startedAtISO8601: isoFormatter.string(from: snapshot.startDate),
                    endedAtISO8601: isoFormatter.string(from: endDate)
                )

                let metadataURL = clipDir.appendingPathComponent("metadata.json")
                self.diskWriter.enqueueMetadataJSON(sidecar, to: metadataURL) { [weak self] error in
                    if let error {
                        self?.publishError("Metadata write warning: \(error.localizedDescription)")
                    }
                }
            }

            self.healthMonitor.pollFreeStorageNow()

            DispatchQueue.main.async {
                self.isRecording = false
                self.framesRecorded = snapshot.framesWritten
                self.droppedFrames = snapshot.droppedFrames
                self.inFlightFrames = 0
                self.measuredFPS = 0.0
                self.lastClipURL = snapshot.clipDirectory
                onCompleted?(snapshot.framesWritten, snapshot.clipDirectory)
            }
        }
    }

    // MARK: - Capture Timer Loop

    private func resolveBayerRawFormat() -> OSType? {
        let available = cameraManager.photoOutput.availableRawPhotoPixelFormatTypes
        if available.contains(kCVPixelFormatType_14Bayer_RGGB) {
            return kCVPixelFormatType_14Bayer_RGGB
        }
        return available.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) })
    }

    private func startCaptureTimer(fps: Int, rawPixelFormat: OSType) {
        let intervalNanos = UInt64((1_000_000_000.0 / Double(max(1, fps))).rounded())
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: timerQueue)
        timer.schedule(
            deadline: .now(),
            repeating: .nanoseconds(Int(intervalNanos)),
            leeway: .microseconds(500)
        )
        timer.setEventHandler { [weak self] in
            self?.triggerRawFrameCapture(rawPixelFormat: rawPixelFormat)
        }
        timer.resume()
        self.captureTimer = timer
    }

    private func triggerRawFrameCapture(rawPixelFormat: OSType) {
        guard let runSemaphore = stateLock.withLock({ $0.isRecording ? $0.activeSemaphore : nil }) else {
            return
        }

        // Hard RAM ceiling safeguard: drop cleanly if in-flight cap is saturated (never OOM).
        guard runSemaphore.wait(timeout: .now()) == .success else {
            stateLock.withLock { state in
                if state.isRecording {
                    state.droppedFrames += 1
                }
            }
            return
        }

        let photoOutput = cameraManager.photoOutput

        let capturePlan: (settings: AVCapturePhotoSettings, frameIndex: Int, fileURL: URL, tcFrames: Int)? = stateLock.withLock { state in
            guard state.isRecording, let clipDir = state.clipDirectory else {
                return nil
            }

            let settings = AVCapturePhotoSettings(rawPixelFormatType: rawPixelFormat)
            settings.photoQualityPrioritization = .speed
            settings.flashMode = .off
            settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions

            if #available(iOS 18.0, *) {
                if photoOutput.isShutterSoundSuppressionSupported {
                    settings.isShutterSoundSuppressionEnabled = true
                }
            }

            let frameIndex = state.nextFrameIndex
            state.nextFrameIndex += 1

            let tcFrames = state.startTimecodeFrames + (frameIndex - 1)
            let fileName = state.slate.dngFrameFileName(frameNumber: frameIndex)
            let fileURL = clipDir.appendingPathComponent(fileName)

            state.inFlightCount += 1
            state.inFlightMap[settings.uniqueID] = InFlightCapture(
                frameIndex: frameIndex,
                timecodeFrames: tcFrames,
                fileURL: fileURL,
                runSemaphore: runSemaphore,
                handedOffToDisk: false
            )

            return (settings, frameIndex, fileURL, tcFrames)
        }

        guard let plan = capturePlan else {
            runSemaphore.signal()
            return
        }

        photoOutput.capturePhoto(with: plan.settings, delegate: self)
    }

    private func startTelemetryRefreshTimer() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1, leeway: .milliseconds(25))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let snap = self.stateLock.withLock { state -> (Bool, Int, Int, Int, Double, TimeInterval, String) in
                guard state.isRecording else {
                    return (false, state.framesWritten, state.droppedFrames, state.inFlightCount, 0.0, 0.0, "00:00:00:00")
                }

                // Prune rolling 1.5s timestamp window for accurate live FPS readout.
                state.rollingTimestamps.removeAll { now - $0 > 1.5 }
                let liveFPS: Double
                if state.rollingTimestamps.count >= 2,
                   let first = state.rollingTimestamps.first,
                   let last = state.rollingTimestamps.last,
                   last > first {
                    liveFPS = Double(state.rollingTimestamps.count - 1) / (last - first)
                } else {
                    liveFPS = 0.0
                }

                let elapsed = max(0.0, now - state.startMonotonicTime)
                let currentFrames = state.startTimecodeFrames + Int(elapsed * Double(state.preset.fps))
                let tc = SlateMetadata.formatSMPTE(totalFrames: currentFrames, fps: state.preset.fps)
                return (true, state.framesWritten, state.droppedFrames, state.inFlightCount, liveFPS, elapsed, tc)
            }

            DispatchQueue.main.async {
                guard snap.0 else { return }
                self.framesRecorded = snap.1
                self.droppedFrames = snap.2
                self.inFlightFrames = snap.3
                self.measuredFPS = snap.4
                self.elapsedSeconds = snap.5
                self.currentTimecode = snap.6
            }
        }
        timer.resume()
        self.telemetryTimer = timer
    }

    private func publishError(_ message: String) {
        DispatchQueue.main.async {
            self.lastErrorMessage = message
        }
    }
}

// MARK: - AVCapturePhotoCaptureDelegate

extension RawBurstEngine: AVCapturePhotoCaptureDelegate {
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        let uniqueID = photo.resolvedSettings.uniqueID

        if let error {
            stateLock.withLock { $0.droppedFrames += 1 }
            publishError("RAW frame capture error: \(error.localizedDescription)")
            return
        }

        let context: (capture: InFlightCapture, preset: CapturePreset, slate: SlateMetadata, calibration: DNGCalibrationMetadata?)? = stateLock.withLock { state in
            guard let entry = state.inFlightMap[uniqueID] else { return nil }
            return (entry, state.preset, state.slate, state.cachedCalibration)
        }

        guard let ctx = context else { return }

        // Produce CinemaDNG payload strictly inside an autoreleasepool to keep A12 RAM flat.
        let encodedDNG: Data? = autoreleasepool {
            let customizer = CinemaDNGPhotoCustomizer(
                slate: ctx.slate,
                preset: ctx.preset,
                timecodeFrames: ctx.capture.timecodeFrames
            )

            // Full Open Gate (4032x3024): write Apple's native 14-bit DNG directly (zero pixel copy).
            if ctx.preset.resolution.isFullOpenGateSensor {
                return photo.fileDataRepresentation(withCustomizer: customizer)
            }

            // Cropped or 2x2-binned RAW modes: preserve exact sensor calibration tags + RGGB phase.
            var calibration = ctx.calibration
            if calibration == nil {
                if let sampleDNG = photo.fileDataRepresentation() {
                    calibration = DNGCalibrationMetadata.extract(fromDNGData: sampleDNG)
                }
                if calibration == nil {
                    calibration = DNGCalibrationMetadata.extract(fromPhotoMetadata: photo.metadata)
                }
                let resolvedCalibration = calibration ?? DNGCalibrationMetadata.defaultXSMax
                stateLock.withLock { $0.cachedCalibration = resolvedCalibration }
                calibration = resolvedCalibration
            }

            if let pixelBuffer = photo.pixelBuffer,
               let builtDNG = CinemaDNGPackager.packageBayerDNG(
                from: pixelBuffer,
                targetResolution: ctx.preset.resolution,
                calibration: calibration ?? .defaultXSMax,
                timecodeFrames: ctx.capture.timecodeFrames,
                fps: ctx.preset.fps,
                slate: ctx.slate
               ) {
                return builtDNG
            }

            return photo.fileDataRepresentation(withCustomizer: customizer)
        }

        guard let dngData = encodedDNG else {
            stateLock.withLock { $0.droppedFrames += 1 }
            return
        }

        // Mark ownership transferred to DiskWriterQueue so semaphore is signaled when NVMe write completes.
        let handedOff: Bool = stateLock.withLock { state in
            guard var entry = state.inFlightMap[uniqueID] else { return false }
            entry.handedOffToDisk = true
            state.inFlightMap[uniqueID] = entry
            return true
        }
        guard handedOff else { return }

        let runSemaphore = ctx.capture.runSemaphore
        let nowTimestamp = CFAbsoluteTimeGetCurrent()
        diskWriter.enqueueRawFrame(data: dngData, to: ctx.capture.fileURL) { [weak self] result in
            defer { runSemaphore.signal() }
            guard let self else { return }
            self.stateLock.withLock { state in
                state.inFlightCount = max(0, state.inFlightCount - 1)
                switch result {
                case .success:
                    state.framesWritten += 1
                    state.rollingTimestamps.append(nowTimestamp)
                case .failure:
                    state.droppedFrames += 1
                }
            }
            if case let .failure(diskError) = result {
                self.publishError(diskError.localizedDescription)
            }
        }
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        let uniqueID = resolvedSettings.uniqueID
        let semaphoreToRelease: DispatchSemaphore? = stateLock.withLock { state in
            guard let entry = state.inFlightMap.removeValue(forKey: uniqueID) else {
                return nil
            }
            if !entry.handedOffToDisk {
                state.inFlightCount = max(0, state.inFlightCount - 1)
                return entry.runSemaphore
            }
            return nil
        }

        semaphoreToRelease?.signal()

        if let error {
            publishError("Photo capture finished with error: \(error.localizedDescription)")
        }
    }
}

// MARK: - Native Open Gate DNG Metadata Customizer

private final class CinemaDNGPhotoCustomizer: NSObject, AVCapturePhotoFileDataRepresentationCustomizer {
    private let slate: SlateMetadata
    private let preset: CapturePreset
    private let timecodeFrames: Int

    init(slate: SlateMetadata, preset: CapturePreset, timecodeFrames: Int) {
        self.slate = slate
        self.preset = preset
        self.timecodeFrames = timecodeFrames
        super.init()
    }

    func replacementMetadata(for photo: AVCapturePhoto) -> [String: Any]? {
        var metadata = photo.metadata
        var tiff = (metadata[kCGImagePropertyTIFFDictionary as String] as? [String: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFSoftware as String] = "CinemaKit XS"
        tiff[kCGImagePropertyTIFFImageDescription as String] = "\(slate.formattedSlateBadge) TC:\(SlateMetadata.formatSMPTE(totalFrames: timecodeFrames, fps: preset.fps))"
        metadata[kCGImagePropertyTIFFDictionary as String] = tiff
        return metadata
    }
}

// MARK: - Sensor Calibration & Cropped/Binned CinemaDNG 1.4 Packager

private struct DNGCalibrationMetadata {
    let blackLevel: UInt32
    let whiteLevel: UInt32
    let colorMatrix1: [Double]
    let colorMatrix2: [Double]
    let asShotNeutral: [Double]
    let baselineExposure: Double

    /// Reference iPhone XS Max (Sony IMX372 / Wide) calibration defaults if tags are absent.
    static let defaultXSMax = DNGCalibrationMetadata(
        blackLevel: 528,
        whiteLevel: 16383,
        colorMatrix1: [
            0.9460, -0.3510, -0.0880,
            -0.3120, 1.1580, 0.1750,
            -0.0680, 0.1950, 0.6250
        ],
        colorMatrix2: [
            0.7930, -0.2280, -0.0720,
            -0.3910, 1.2150, 0.1980,
            -0.0560, 0.1460, 0.5620
        ],
        asShotNeutral: [0.515, 1.0, 0.640],
        baselineExposure: 0.0
    )

    static func extract(fromDNGData data: Data) -> DNGCalibrationMetadata? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
            return nil
        }
        return extract(fromPhotoMetadata: props)
    }

    static func extract(fromPhotoMetadata metadata: [String: Any]) -> DNGCalibrationMetadata? {
        guard let dng = metadata[kCGImagePropertyDNGDictionary as String] as? [String: Any] else {
            return nil
        }

        let blackLevel: UInt32
        if let blNumber = dng["BlackLevel"] as? NSNumber {
            blackLevel = blNumber.uint32Value
        } else if let blArray = dng["BlackLevel"] as? [NSNumber], let first = blArray.first {
            blackLevel = first.uint32Value
        } else {
            blackLevel = defaultXSMax.blackLevel
        }

        let whiteLevel: UInt32
        if let wlNumber = dng["WhiteLevel"] as? NSNumber {
            whiteLevel = wlNumber.uint32Value
        } else if let wlArray = dng["WhiteLevel"] as? [NSNumber], let first = wlArray.first {
            whiteLevel = first.uint32Value
        } else {
            whiteLevel = defaultXSMax.whiteLevel
        }

        let cm1 = extractDoubleArray(dng["ColorMatrix1"], expectedCount: 9) ?? defaultXSMax.colorMatrix1
        let cm2 = extractDoubleArray(dng["ColorMatrix2"], expectedCount: 9) ?? cm1
        let neutral = extractDoubleArray(dng["AsShotNeutral"], expectedCount: 3) ?? defaultXSMax.asShotNeutral
        let baselineExp = (dng["BaselineExposure"] as? NSNumber)?.doubleValue ?? defaultXSMax.baselineExposure

        return DNGCalibrationMetadata(
            blackLevel: blackLevel,
            whiteLevel: whiteLevel,
            colorMatrix1: cm1,
            colorMatrix2: cm2,
            asShotNeutral: neutral,
            baselineExposure: baselineExp
        )
    }

    private static func extractDoubleArray(_ raw: Any?, expectedCount: Int) -> [Double]? {
        guard let numbers = raw as? [NSNumber], numbers.count == expectedCount else {
            return nil
        }
        return numbers.map(\.doubleValue)
    }
}

/// Standards-compliant uncompressed CinemaDNG 1.4 writer for cropped (4K UHD, 4K DCI, 2K DCI, FHD, 2.39:1)
/// and 2x2 RGGB pixel-binned (2K Open Gate) sensor Bayer buffers, with embedded SMPTE TimeCodes (51043)
/// and FrameRate (51044) tags for direct DaVinci Resolve ingestion.
private enum CinemaDNGPackager {
    private struct IFDEntry {
        let tag: UInt16
        let type: UInt16
        let count: UInt32
        let valueBytes: Data
    }

    private enum TIFFType {
        static let byte: UInt16 = 1
        static let ascii: UInt16 = 2
        static let short: UInt16 = 3
        static let long: UInt16 = 4
        static let rational: UInt16 = 5
        static let srational: UInt16 = 10
    }

    static func packageBayerDNG(
        from pixelBuffer: CVPixelBuffer,
        targetResolution: ResolutionMode,
        calibration: DNGCalibrationMetadata,
        timecodeFrames: Int,
        fps: Int,
        slate: SlateMetadata
    ) -> Data? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }

        let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let srcStridePixels = srcBytesPerRow / MemoryLayout<UInt16>.size
        let srcPtr = baseAddress.assumingMemoryBound(to: UInt16.self)

        let outWidth: Int
        let outHeight: Int
        var pixelPayload: Data

        if targetResolution.usesRaw2x2Binning {
            // Phase-preserving 2x2 RGGB Bayer binning (even dimensions guaranteed).
            outWidth = ((srcWidth / 2) & ~1)
            outHeight = ((srcHeight / 2) & ~1)
            let byteCount = outWidth * outHeight * 2
            pixelPayload = Data(count: byteCount)

            pixelPayload.withUnsafeMutableBytes { dstRaw in
                guard let dstPtr = dstRaw.bindMemory(to: UInt16.self).baseAddress else { return }
                var outY = 0
                while outY < outHeight {
                    let sy0 = outY * 2
                    let sy1 = sy0 + 2
                    let row0 = srcPtr.advanced(by: sy0 * srcStridePixels)
                    let row1 = srcPtr.advanced(by: (sy0 + 1) * srcStridePixels)
                    let row2 = srcPtr.advanced(by: sy1 * srcStridePixels)
                    let row3 = srcPtr.advanced(by: (sy1 + 1) * srcStridePixels)

                    let dstEvenRow = dstPtr.advanced(by: outY * outWidth)
                    let dstOddRow = dstPtr.advanced(by: (outY + 1) * outWidth)

                    var outX = 0
                    while outX < outWidth {
                        let sx0 = outX * 2
                        let sx1 = sx0 + 2
                        // Average 4 same-phase R, G1, G2, B samples across each 4x4 sensor block -> 2x2 RGGB block
                        let rSum = UInt32(row0[sx0]) + UInt32(row0[sx1]) + UInt32(row2[sx0]) + UInt32(row2[sx1])
                        let g1Sum = UInt32(row0[sx0 + 1]) + UInt32(row0[sx1 + 1]) + UInt32(row2[sx0 + 1]) + UInt32(row2[sx1 + 1])
                        let g2Sum = UInt32(row1[sx0]) + UInt32(row1[sx1]) + UInt32(row3[sx0]) + UInt32(row3[sx1])
                        let bSum = UInt32(row1[sx0 + 1]) + UInt32(row1[sx1 + 1]) + UInt32(row3[sx0 + 1]) + UInt32(row3[sx1 + 1])

                        dstEvenRow[outX] = UInt16(rSum >> 2)
                        dstEvenRow[outX + 1] = UInt16(g1Sum >> 2)
                        dstOddRow[outX] = UInt16(g2Sum >> 2)
                        dstOddRow[outX + 1] = UInt16(bSum >> 2)
                        outX += 2
                    }
                    outY += 2
                }
            }
        } else {
            // Center sensor crop with strictly even origin to preserve RGGB Bayer phase.
            outWidth = min(srcWidth, targetResolution.width) & ~1
            outHeight = min(srcHeight, targetResolution.height) & ~1
            let originX = ((srcWidth - outWidth) / 2) & ~1
            let originY = ((srcHeight - outHeight) / 2) & ~1

            let rowBytes = outWidth * 2
            pixelPayload = Data(count: rowBytes * outHeight)

            pixelPayload.withUnsafeMutableBytes { dstRaw in
                guard let dstBase = dstRaw.baseAddress else { return }
                for y in 0..<outHeight {
                    let srcRow = srcPtr.advanced(by: (originY + y) * srcStridePixels + originX)
                    memcpy(dstBase.advanced(by: y * rowBytes), srcRow, rowBytes)
                }
            }
        }

        return serializeTIFF(
            width: UInt32(outWidth),
            height: UInt32(outHeight),
            pixelPayload: pixelPayload,
            calibration: calibration,
            timecodeFrames: timecodeFrames,
            fps: fps,
            slate: slate
        )
    }

    private static func serializeTIFF(
        width: UInt32,
        height: UInt32,
        pixelPayload: Data,
        calibration: DNGCalibrationMetadata,
        timecodeFrames: Int,
        fps: Int,
        slate: SlateMetadata
    ) -> Data {
        let stripByteCount = UInt32(pixelPayload.count)
        let tcBytes = SlateMetadata.smpteBCDBytes(totalFrames: timecodeFrames, fps: fps)

        var entries: [IFDEntry] = [
            IFDEntry(tag: 254, type: TIFFType.long, count: 1, valueBytes: leUInt32(0)), // NewSubfileType
            IFDEntry(tag: 256, type: TIFFType.long, count: 1, valueBytes: leUInt32(width)), // ImageWidth
            IFDEntry(tag: 257, type: TIFFType.long, count: 1, valueBytes: leUInt32(height)), // ImageLength
            IFDEntry(tag: 258, type: TIFFType.short, count: 1, valueBytes: leUInt16(16)), // BitsPerSample
            IFDEntry(tag: 259, type: TIFFType.short, count: 1, valueBytes: leUInt16(1)), // Compression: None
            IFDEntry(tag: 262, type: TIFFType.short, count: 1, valueBytes: leUInt16(32803)), // Photometric: CFA
            IFDEntry(tag: 270, type: TIFFType.ascii, count: UInt32(slate.formattedSlateBadge.utf8.count + 1), valueBytes: asciiData(slate.formattedSlateBadge)),
            IFDEntry(tag: 271, type: TIFFType.ascii, count: 6, valueBytes: asciiData("Apple")),
            IFDEntry(tag: 272, type: TIFFType.ascii, count: 14, valueBytes: asciiData("iPhone XS Max")),
            IFDEntry(tag: 273, type: TIFFType.long, count: 1, valueBytes: leUInt32(0)), // StripOffsets placeholder
            IFDEntry(tag: 274, type: TIFFType.short, count: 1, valueBytes: leUInt16(1)), // Orientation
            IFDEntry(tag: 277, type: TIFFType.short, count: 1, valueBytes: leUInt16(1)), // SamplesPerPixel
            IFDEntry(tag: 278, type: TIFFType.long, count: 1, valueBytes: leUInt32(height)), // RowsPerStrip
            IFDEntry(tag: 279, type: TIFFType.long, count: 1, valueBytes: leUInt32(stripByteCount)), // StripByteCounts
            IFDEntry(tag: 284, type: TIFFType.short, count: 1, valueBytes: leUInt16(1)), // PlanarConfiguration
            IFDEntry(tag: 305, type: TIFFType.ascii, count: 13, valueBytes: asciiData("CinemaKit XS")),
            IFDEntry(tag: 33421, type: TIFFType.short, count: 2, valueBytes: leUInt16(2) + leUInt16(2)), // CFARepeatPatternDim
            IFDEntry(tag: 33422, type: TIFFType.byte, count: 4, valueBytes: Data([0, 1, 1, 2])), // CFAPattern: RGGB
            IFDEntry(tag: 50706, type: TIFFType.byte, count: 4, valueBytes: Data([1, 4, 0, 0])), // DNGVersion 1.4.0.0
            IFDEntry(tag: 50707, type: TIFFType.byte, count: 4, valueBytes: Data([1, 4, 0, 0])), // DNGBackwardVersion
            IFDEntry(tag: 50708, type: TIFFType.ascii, count: 20, valueBytes: asciiData("Apple iPhone XS Max")),
            IFDEntry(tag: 50714, type: TIFFType.long, count: 1, valueBytes: leUInt32(calibration.blackLevel)), // BlackLevel
            IFDEntry(tag: 50717, type: TIFFType.long, count: 1, valueBytes: leUInt32(calibration.whiteLevel)), // WhiteLevel
            IFDEntry(tag: 50719, type: TIFFType.long, count: 2, valueBytes: leUInt32(0) + leUInt32(0)), // DefaultCropOrigin
            IFDEntry(tag: 50720, type: TIFFType.long, count: 2, valueBytes: leUInt32(width) + leUInt32(height)), // DefaultCropSize
            IFDEntry(tag: 50721, type: TIFFType.srational, count: 9, valueBytes: srationalArray(calibration.colorMatrix1)),
            IFDEntry(tag: 50722, type: TIFFType.srational, count: 9, valueBytes: srationalArray(calibration.colorMatrix2)),
            IFDEntry(tag: 50728, type: TIFFType.rational, count: 3, valueBytes: rationalArray(calibration.asShotNeutral)),
            IFDEntry(tag: 50730, type: TIFFType.srational, count: 1, valueBytes: srational(calibration.baselineExposure)),
            IFDEntry(tag: 50778, type: TIFFType.short, count: 1, valueBytes: leUInt16(17)), // CalibrationIlluminant1: StdA
            IFDEntry(tag: 50779, type: TIFFType.short, count: 1, valueBytes: leUInt16(21)), // CalibrationIlluminant2: D65
            IFDEntry(tag: 50829, type: TIFFType.long, count: 4, valueBytes: leUInt32(0) + leUInt32(0) + leUInt32(height) + leUInt32(width)), // ActiveArea
            IFDEntry(tag: 51043, type: TIFFType.byte, count: 8, valueBytes: Data(tcBytes)), // CinemaDNG TimeCodes
            IFDEntry(tag: 51044, type: TIFFType.srational, count: 1, valueBytes: leInt32(Int32(max(1, fps))) + leInt32(1)) // CinemaDNG FrameRate
        ]

        // TIFF 6.0 mandates IFD entries be sorted in strictly ascending Tag ID order.
        entries.sort { $0.tag < $1.tag }

        // Layout: 8-byte header | 2-byte count | 12*N IFD entries | 4-byte nextIFD(0) | overflow values | 4-byte aligned pixels
        let headerSize = 8
        let ifdSize = 2 + (entries.count * 12) + 4
        var overflowOffset = UInt32(headerSize + ifdSize)
        var overflowData = Data()

        // First pass: measure overflow values and compute final StripOffsets.
        var entryOffsets: [Int: UInt32] = [:]
        for (index, entry) in entries.enumerated() where entry.valueBytes.count > 4 {
            entryOffsets[index] = overflowOffset
            overflowData.append(entry.valueBytes)
            overflowOffset += UInt32(entry.valueBytes.count)
            if overflowData.count % 2 != 0 {
                overflowData.append(0)
                overflowOffset += 1
            }
        }

        // Align pixel strip start to 4-byte boundary.
        while overflowOffset % 4 != 0 {
            overflowData.append(0)
            overflowOffset += 1
        }
        let stripOffset = overflowOffset

        var fileData = Data(capacity: Int(stripOffset) + pixelPayload.count)
        // Little-endian TIFF magic header ("II", 42, IFD offset 8)
        fileData.append(contentsOf: [0x49, 0x49])
        fileData.append(leUInt16(42))
        fileData.append(leUInt32(8))

        // IFD entry count
        fileData.append(leUInt16(UInt16(entries.count)))

        for (index, entry) in entries.enumerated() {
            fileData.append(leUInt16(entry.tag))
            fileData.append(leUInt16(entry.type))
            fileData.append(leUInt32(entry.count))

            if entry.tag == 273 {
                fileData.append(leUInt32(stripOffset))
            } else if let offset = entryOffsets[index] {
                fileData.append(leUInt32(offset))
            } else {
                var inlineBytes = entry.valueBytes
                while inlineBytes.count < 4 {
                    inlineBytes.append(0)
                }
                fileData.append(inlineBytes.prefix(4))
            }
        }

        // Next IFD offset = 0
        fileData.append(leUInt32(0))
        fileData.append(overflowData)
        fileData.append(pixelPayload)
        return fileData
    }

    private static func asciiData(_ string: String) -> Data {
        var d = Data(string.utf8)
        d.append(0)
        return d
    }

    private static func leUInt16(_ value: UInt16) -> Data {
        var v = value.littleEndian
        return Data(bytes: &v, count: 2)
    }

    private static func leUInt32(_ value: UInt32) -> Data {
        var v = value.littleEndian
        return Data(bytes: &v, count: 4)
    }

    private static func leInt32(_ value: Int32) -> Data {
        var v = value.littleEndian
        return Data(bytes: &v, count: 4)
    }

    private static func srational(_ value: Double) -> Data {
        let denom: Int32 = 10_000
        let numer = Int32((value * Double(denom)).rounded())
        return leInt32(numer) + leInt32(denom)
    }

    private static func srationalArray(_ values: [Double]) -> Data {
        var data = Data(capacity: values.count * 8)
        for v in values {
            data.append(srational(v))
        }
        return data
    }

    private static func rationalArray(_ values: [Double]) -> Data {
        let denom: UInt32 = 10_000
        var data = Data(capacity: values.count * 8)
        for v in values {
            let numer = UInt32(max(0.0, (v * Double(denom)).rounded()))
            data.append(leUInt32(numer))
            data.append(leUInt32(denom))
        }
        return data
    }
}
