import AVFoundation
import Combine
import SwiftUI
import UIKit

/// Central Phase 1 state coordinator wiring CameraSessionManager, RawBurstEngine,
/// DiskWriterQueue, and SystemHealthMonitor into the landscape cinema HUD.
@MainActor
final class CinemaCaptureCoordinator: ObservableObject {
    @Published var preset: CapturePreset = CapturePreset()
    @Published var slate: SlateMetadata = SlateMetadata()
    @Published var monitoring: MonitoringConfig = MonitoringConfig()
    @Published private(set) var telemetry: TelemetryState = TelemetryState()
    @Published var activeDrawer: ActiveControlDrawer? = nil
    @Published var focusReticlePoint: CGPoint? = nil

    let cameraManager: CameraSessionManager
    let diskWriter: DiskWriterQueue
    let healthMonitor: SystemHealthMonitor
    let rawEngine: RawBurstEngine

    private var cancellables = Set<AnyCancellable>()
    private var idleTimecodeTimer: Timer?
    private var statusDismissWorkItem: DispatchWorkItem?
    private var focusReticleWorkItem: DispatchWorkItem?

    init() {
        let camera = CameraSessionManager()
        let writer = DiskWriterQueue()
        let health = SystemHealthMonitor()
        let raw = RawBurstEngine(
            cameraManager: camera,
            diskWriter: writer,
            healthMonitor: health
        )

        self.cameraManager = camera
        self.diskWriter = writer
        self.healthMonitor = health
        self.rawEngine = raw

        bindSubsystems()
        startIdleTimecodeClock()
    }

    deinit {
        idleTimecodeTimer?.invalidate()
    }

    func onAppear() {
        cameraManager.requestAccessAndStart(preset: preset)
        refreshTelemetrySnapshot()
    }

    func onDisappear() {
        if rawEngine.isRecording {
            stopRecording()
        }
        cameraManager.stopSession()
    }

    // MARK: - Recording Control

    func toggleRecording() {
        let impact = UIImpactFeedbackGenerator(style: .heavy)
        impact.prepare()
        impact.impactOccurred()

        if rawEngine.isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    func startRecording() {
        guard preset.engine.isImplemented else {
            showTransientStatus("\(preset.engine.displayName) launches in Phase 2. Switch to CinemaDNG RAW to record.")
            return
        }
        guard cameraManager.isRawCaptureSupported else {
            showTransientStatus("14-bit Bayer RAW unavailable on this camera format.")
            return
        }
        guard !healthMonitor.isStorageFloorReached else {
            showTransientStatus("Storage below \(String(format: "%.1f GB", healthMonitor.storageFloorGB)) safety floor.")
            return
        }

        activeDrawer = nil
        rawEngine.startRecording(preset: preset, slate: slate)
    }

    func stopRecording() {
        rawEngine.stopRecording { [weak self] framesWritten, clipURL in
            Task { @MainActor in
                guard let self else { return }
                if framesWritten > 0 {
                    self.slate.advanceAfterRecording(recordedFrames: framesWritten)
                    let name = clipURL?.lastPathComponent ?? self.slate.formattedClipPrefix
                    self.showTransientStatus("Saved \(framesWritten) DNG frames -> \(name)")
                }
                self.refreshTelemetrySnapshot()
            }
        }
    }

    // MARK: - Preset Mutations

    func selectLens(_ lens: CameraLens) {
        guard !rawEngine.isRecording else {
            showTransientStatus("Stop recording before switching physical lenses.")
            return
        }
        guard preset.lens != lens else { return }
        preset.lens = lens
        cameraManager.reconfigure(for: preset)
    }

    func selectFPS(_ fps: Int) {
        guard !rawEngine.isRecording else {
            showTransientStatus("Stop recording before changing frame rate.")
            return
        }
        guard preset.fps != fps else { return }
        preset.fps = fps
        cameraManager.reconfigure(for: preset)
        refreshTelemetrySnapshot()
    }

    func selectResolution(_ resolution: ResolutionMode) {
        guard !rawEngine.isRecording else {
            showTransientStatus("Stop recording before changing resolution.")
            return
        }
        preset.resolution = resolution
        let allowedFPS = resolution.supportedFrameRates(for: preset.engine)
        if !allowedFPS.contains(preset.fps), let fallback = allowedFPS.first {
            preset.fps = fallback
        }
        cameraManager.reconfigure(for: preset)
        refreshTelemetrySnapshot()
    }

    func selectEngine(_ engine: CaptureEngine) {
        guard !rawEngine.isRecording else {
            showTransientStatus("Stop recording before switching engines.")
            return
        }
        preset.engine = engine
        let allowedFPS = preset.resolution.supportedFrameRates(for: engine)
        if !allowedFPS.contains(preset.fps), let fallback = allowedFPS.first {
            preset.fps = fallback
        }
        if !engine.isImplemented {
            showTransientStatus("\(engine.displayName) arrives in Phase 2. CinemaDNG RAW is active for recording.")
        }
        refreshTelemetrySnapshot()
    }

    func applyExposureUpdate() {
        preset.iso = max(cameraManager.minISO, min(cameraManager.maxISO, preset.iso))
        cameraManager.updateExposure(preset: preset)
    }

    func applyWhiteBalanceUpdate() {
        preset.kelvin = max(2000.0, min(10000.0, preset.kelvin))
        preset.tint = max(-150.0, min(150.0, preset.tint))
        cameraManager.updateWhiteBalance(preset: preset)
    }

    func applyFocusUpdate() {
        preset.manualFocusPosition = max(0.0, min(1.0, preset.manualFocusPosition))
        cameraManager.updateFocus(preset: preset)
    }

    func toggleStabilizationLock() {
        preset.lockStabilization.toggle()
        cameraManager.updateStabilization(locked: preset.lockStabilization)
        showTransientStatus(preset.lockStabilization ? "Stabilization Locked (OFF)" : "Stabilization Enabled")
    }

    func handleTapToFocus(normalizedDevicePoint: CGPoint, viewPoint: CGPoint) {
        guard !monitoring.isControlLocked else { return }
        if activeDrawer != nil {
            activeDrawer = nil
            return
        }
        preset.isAutoFocus = false
        cameraManager.tapToFocus(at: normalizedDevicePoint, lockExposureToo: false)

        focusReticlePoint = viewPoint
        focusReticleWorkItem?.cancel()
        let dismissItem = DispatchWorkItem { [weak self] in
            self?.focusReticlePoint = nil
        }
        focusReticleWorkItem = dismissItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3, execute: dismissItem)
    }

    func toggleLoupeZoom() {
        monitoring.cycleLoupeZoom()
        let label = monitoring.loupeZoomFactor > 1.0 ? String(format: "Focus Loupe %.0fx", monitoring.loupeZoomFactor) : "Focus Loupe Off"
        showTransientStatus(label)
    }

    func showTransientStatus(_ message: String) {
        telemetry.statusMessage = message
        statusDismissWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.telemetry.statusMessage = nil
        }
        statusDismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: item)
    }

    // MARK: - Reactive Bindings

    private func bindSubsystems() {
        healthMonitor.onSafetyAutoStopTriggered = { [weak self] reason in
            Task { @MainActor in
                guard let self else { return }
                if self.rawEngine.isRecording {
                    self.stopRecording()
                }
                self.showTransientStatus(reason)
            }
        }

        Publishers.Merge4(
            rawEngine.objectWillChange.map { _ in () },
            healthMonitor.objectWillChange.map { _ in () },
            cameraManager.objectWillChange.map { _ in () },
            $preset.map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.refreshTelemetrySnapshot()
        }
        .store(in: &cancellables)

        rawEngine.$lastErrorMessage
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] msg in
                self?.showTransientStatus(msg)
            }
            .store(in: &cancellables)

        cameraManager.$lastErrorMessage
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] msg in
                self?.showTransientStatus(msg)
            }
            .store(in: &cancellables)

        cameraManager.$liveLensPosition
            .receive(on: DispatchQueue.main)
            .sink { [weak self] pos in
                guard let self, self.preset.isAutoFocus else { return }
                self.preset.manualFocusPosition = pos
            }
            .store(in: &cancellables)
    }

    private func startIdleTimecodeClock() {
        idleTimecodeTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.rawEngine.isRecording else { return }
                self.updateIdleTimecode()
            }
        }
    }

    private func updateIdleTimecode() {
        switch slate.timecodeMode {
        case .freeRun:
            let frames = SlateMetadata.currentTimeOfDayFrames(fps: preset.fps)
            telemetry.timecodeString = SlateMetadata.formatSMPTE(totalFrames: frames, fps: preset.fps)
        case .recordRun:
            telemetry.timecodeString = SlateMetadata.formatSMPTE(totalFrames: slate.recordRunFrames, fps: preset.fps)
        case .clipReset:
            telemetry.timecodeString = "00:00:00:00"
        }
    }

    private func refreshTelemetrySnapshot() {
        telemetry.isRecording = rawEngine.isRecording
        telemetry.recordingElapsedSeconds = rawEngine.elapsedSeconds
        if rawEngine.isRecording {
            telemetry.timecodeString = rawEngine.currentTimecode
        } else {
            updateIdleTimecode()
        }
        telemetry.measuredFPS = rawEngine.measuredFPS
        telemetry.targetFPS = preset.fps
        telemetry.framesRecorded = rawEngine.framesRecorded
        telemetry.droppedFrames = rawEngine.droppedFrames
        telemetry.inFlightFrames = rawEngine.inFlightFrames
        telemetry.maxInFlightFrames = preset.maxInFlightRawFrames
        telemetry.pendingDiskWrites = diskWriter.pendingWriteCount
        telemetry.diskWriteMBps = diskWriter.currentWriteMBps

        telemetry.freeStorageBytes = healthMonitor.freeStorageBytes
        telemetry.remainingRecordSeconds = healthMonitor.remainingRecordSeconds(for: preset)
        telemetry.storageFloorGB = healthMonitor.storageFloorGB
        telemetry.isStorageFloorReached = healthMonitor.isStorageFloorReached
        telemetry.thermalStatus = healthMonitor.thermalStatus
        telemetry.batteryLevel = healthMonitor.batteryLevel
        telemetry.isCharging = healthMonitor.isCharging
    }
}

/// Master landscape cinema viewfinder and HUD layout (Section 10).
struct CinemaHUDView: View {
    @StateObject private var coordinator = CinemaCaptureCoordinator()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Live 4:3 Open Gate Camera Viewfinder
            CameraPreviewRepresentable(
                session: coordinator.cameraManager.session,
                device: coordinator.cameraManager.activeDevice,
                loupeZoom: coordinator.monitoring.loupeZoomFactor,
                onTapFocus: { devicePoint, viewPoint in
                    coordinator.handleTapToFocus(normalizedDevicePoint: devicePoint, viewPoint: viewPoint)
                },
                onDoubleTapLoupe: {
                    coordinator.toggleLoupeZoom()
                }
            )
            .ignoresSafeArea()

            // Target Resolution Crop & Frame Guide Overlay
            ViewfinderGuidesOverlay(
                resolution: coordinator.preset.resolution,
                monitoring: coordinator.monitoring
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // Tap-to-Focus Reticle
            if let point = coordinator.focusReticlePoint {
                FocusReticleView()
                    .position(point)
                    .allowsHitTesting(false)
            }

            // Optional OLED Screen Dimming During Long Takes (Section 8)
            if coordinator.telemetry.isRecording && coordinator.monitoring.dimScreenDuringLongTakes {
                Color.black.opacity(0.68)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            // Subtle Red Recording Tally Border
            if coordinator.telemetry.isRecording {
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color(red: 0.94, green: 0.16, blue: 0.20), lineWidth: 3)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            // Camera Permission Blocker
            if coordinator.cameraManager.authorizationStatus == .denied ||
                coordinator.cameraManager.authorizationStatus == .restricted {
                cameraPermissionOverlay
            }

            // Main Cinema HUD Chrome (Hidden in Clean Feed mode)
            if !coordinator.monitoring.isCleanFeedEnabled {
                hudChromeLayout
            } else {
                cleanFeedOverlay
            }
        }
        .onAppear {
            coordinator.onAppear()
        }
        .onDisappear {
            coordinator.onDisappear()
        }
    }

    private var hudChromeLayout: some View {
        VStack(spacing: 6) {
            TopTelemetryBar(
                telemetry: coordinator.telemetry,
                preset: coordinator.preset,
                slate: coordinator.slate,
                onTapSlate: {
                    guard !coordinator.monitoring.isControlLocked else { return }
                    toggleDrawer(.slate)
                },
                onTapFormat: {
                    guard !coordinator.monitoring.isControlLocked else { return }
                    toggleDrawer(.format)
                }
            )
            .padding(.top, 6)
            .padding(.horizontal, 12)

            HStack(alignment: .bottom, spacing: 8) {
                VStack(spacing: 6) {
                    // Transient Status / Safety Warning Pill
                    if let message = coordinator.telemetry.statusMessage {
                        Text(message)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                Capsule()
                                    .fill(Color.black.opacity(0.82))
                                    .overlay(
                                        Capsule().stroke(Color.amberAccent.opacity(0.75), lineWidth: 1)
                                    )
                            )
                            .transition(.opacity)
                    }

                    Spacer(minLength: 0)

                    BottomControlDeck(
                        preset: $coordinator.preset,
                        slate: $coordinator.slate,
                        monitoring: $coordinator.monitoring,
                        activeDrawer: $coordinator.activeDrawer,
                        availableLenses: coordinator.cameraManager.availableLenses,
                        minISO: coordinator.cameraManager.minISO,
                        maxISO: coordinator.cameraManager.maxISO,
                        liveISO: coordinator.cameraManager.liveISO,
                        liveExposureSeconds: coordinator.cameraManager.liveExposureDurationSeconds,
                        liveLensPosition: coordinator.cameraManager.liveLensPosition,
                        liveExposureOffsetEV: coordinator.cameraManager.liveExposureTargetOffset,
                        isRecording: coordinator.telemetry.isRecording,
                        storageFloorGB: Binding(
                            get: { coordinator.healthMonitor.storageFloorGB },
                            set: { coordinator.healthMonitor.storageFloorGB = $0 }
                        ),
                        onSelectLens: { coordinator.selectLens($0) },
                        onSelectFPS: { coordinator.selectFPS($0) },
                        onSelectResolution: { coordinator.selectResolution($0) },
                        onSelectEngine: { coordinator.selectEngine($0) },
                        onExposureChanged: { coordinator.applyExposureUpdate() },
                        onWhiteBalanceChanged: { coordinator.applyWhiteBalanceUpdate() },
                        onFocusChanged: { coordinator.applyFocusUpdate() },
                        onToggleStabilization: { coordinator.toggleStabilizationLock() }
                    )
                }

                // Right Action Rail sits cleanly beneath TopTelemetryBar with zero overlap
                RightActionRail(
                    isRecording: coordinator.telemetry.isRecording,
                    isCircleTake: coordinator.slate.isCircleTake,
                    isControlLocked: coordinator.monitoring.isControlLocked,
                    isStabilizationLocked: coordinator.preset.lockStabilization,
                    loupeZoom: coordinator.monitoring.loupeZoomFactor,
                    frameGuideLabel: coordinator.monitoring.frameGuide.label,
                    onToggleRecord: { coordinator.toggleRecording() },
                    onCycleLoupe: { coordinator.toggleLoupeZoom() },
                    onCycleFrameGuide: { coordinator.monitoring.cycleFrameGuide() },
                    onToggleCircleTake: {
                        coordinator.slate.isCircleTake.toggle()
                        coordinator.showTransientStatus(
                            coordinator.slate.isCircleTake ? "Marked Circle Take ★" : "Circle Take Cleared"
                        )
                    },
                    onToggleLock: {
                        coordinator.monitoring.isControlLocked.toggle()
                        if coordinator.monitoring.isControlLocked {
                            coordinator.activeDrawer = nil
                        }
                    },
                    onToggleStabilization: { coordinator.toggleStabilizationLock() },
                    onEnableCleanFeed: {
                        coordinator.activeDrawer = nil
                        coordinator.monitoring.isCleanFeedEnabled = true
                    }
                )
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }

    private var cleanFeedOverlay: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    coordinator.monitoring.isCleanFeedEnabled = false
                }

            HStack(spacing: 8) {
                if coordinator.telemetry.isRecording {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 9, height: 9)
                    Text(coordinator.telemetry.timecodeString)
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                }
                Text("TAP FOR HUD")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.black.opacity(0.6)))
            .padding(14)
        }
    }

    private var cameraPermissionOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill")
                .font(.system(size: 32))
                .foregroundColor(.amberAccent)
            Text("Camera Access Required")
                .font(.system(size: 17, weight: .bold, design: .monospaced))
                .foregroundColor(.white)
            Text("Enable Camera access in Settings -> CinemaKit XS to capture Open Gate Bayer RAW footage.")
                .font(.system(size: 13))
                .foregroundColor(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button("Open iOS Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .font(.system(size: 13, weight: .bold, design: .monospaced))
            .foregroundColor(.black)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(Capsule().fill(Color.amberAccent))
        }
        .padding(24)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.black.opacity(0.9))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.2), lineWidth: 1))
        )
    }

    private func toggleDrawer(_ drawer: ActiveControlDrawer) {
        withAnimation(.easeInOut(duration: 0.16)) {
            coordinator.activeDrawer = (coordinator.activeDrawer == drawer) ? nil : drawer
        }
    }
}

// MARK: - Live AVFoundation Preview Layer with iOS 17 RotationCoordinator

private struct CameraPreviewRepresentable: UIViewRepresentable {
    let session: AVCaptureSession
    let device: AVCaptureDevice?
    let loupeZoom: CGFloat
    let onTapFocus: (CGPoint, CGPoint) -> Void
    let onDoubleTapLoupe: () -> Void

    func makeCoordinator() -> PreviewCoordinator {
        PreviewCoordinator(onTapFocus: onTapFocus, onDoubleTapLoupe: onDoubleTapLoupe)
    }

    func makeUIView(context: Context) -> PreviewHostView {
        let view = PreviewHostView()
        view.backgroundColor = .black
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspect

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(PreviewCoordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2

        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(PreviewCoordinator.handleSingleTap(_:))
        )
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)

        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(doubleTap)
        context.coordinator.attach(device: device, to: view.videoPreviewLayer)
        return view
    }

    func updateUIView(_ uiView: PreviewHostView, context: Context) {
        if uiView.videoPreviewLayer.session !== session {
            uiView.videoPreviewLayer.session = session
        }
        context.coordinator.onTapFocus = onTapFocus
        context.coordinator.onDoubleTapLoupe = onDoubleTapLoupe
        context.coordinator.attach(device: device, to: uiView.videoPreviewLayer)

        let targetTransform = CGAffineTransform(scaleX: loupeZoom, y: loupeZoom)
        if uiView.transform != targetTransform {
            UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
                uiView.transform = targetTransform
            }
        }
    }

    final class PreviewHostView: UIView {
        override class var layerClass: AnyClass {
            AVCaptureVideoPreviewLayer.self
        }

        var videoPreviewLayer: AVCaptureVideoPreviewLayer {
            // Safe because layerClass is AVCaptureVideoPreviewLayer.
            layer as! AVCaptureVideoPreviewLayer
        }
    }

    final class PreviewCoordinator: NSObject {
        var onTapFocus: (CGPoint, CGPoint) -> Void
        var onDoubleTapLoupe: () -> Void

        private weak var previewLayer: AVCaptureVideoPreviewLayer?
        private var currentDeviceID: String?
        private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
        private var rotationObservation: NSKeyValueObservation?

        init(
            onTapFocus: @escaping (CGPoint, CGPoint) -> Void,
            onDoubleTapLoupe: @escaping () -> Void
        ) {
            self.onTapFocus = onTapFocus
            self.onDoubleTapLoupe = onDoubleTapLoupe
            super.init()
        }

        deinit {
            rotationObservation?.invalidate()
        }

        func attach(device: AVCaptureDevice?, to layer: AVCaptureVideoPreviewLayer) {
            self.previewLayer = layer
            guard let device else { return }
            if currentDeviceID == device.uniqueID && rotationCoordinator != nil {
                applyCurrentRotation()
                return
            }

            currentDeviceID = device.uniqueID
            rotationObservation?.invalidate()

            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
            self.rotationCoordinator = coordinator
            applyCurrentRotation()

            rotationObservation = coordinator.observe(
                \.videoRotationAngleForHorizonLevelPreview,
                options: [.initial, .new]
            ) { [weak self] _, _ in
                DispatchQueue.main.async {
                    self?.applyCurrentRotation()
                }
            }
        }

        private func applyCurrentRotation() {
            guard let layer = previewLayer,
                  let connection = layer.connection,
                  let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelPreview else {
                return
            }
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        }

        @objc func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view, let layer = previewLayer else { return }
            let location = recognizer.location(in: view)
            let devicePoint = layer.captureDevicePointConverted(fromLayerPoint: location)
            onTapFocus(devicePoint, location)
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            onDoubleTapLoupe()
        }
    }
}

// MARK: - Viewfinder Framing Guides & Focus Reticle

private struct ViewfinderGuidesOverlay: View {
    let resolution: ResolutionMode
    let monitoring: MonitoringConfig

    var body: some View {
        GeometryReader { geo in
            // Base 4:3 sensor display rect inside landscape viewport
            let sensorRect = fittedRect(aspect: 4.0 / 3.0, inside: geo.size)
            let activeGuideRatio = monitoring.frameGuide.numericRatio ?? resolution.aspectRatio
            let guideRect = fittedRect(aspect: activeGuideRatio, inside: sensorRect.size, originOffset: sensorRect.origin)

            ZStack {
                // Letterbox / pillarbox matte outside active frame guide
                if monitoring.frameGuide != .none || !resolution.isFullOpenGateSensor {
                    Path { path in
                        path.addRect(CGRect(origin: .zero, size: geo.size))
                        path.addRect(guideRect)
                    }
                    .fill(Color.black.opacity(monitoring.matteOpacity.rawValue), style: FillStyle(eoFill: true))

                    Rectangle()
                        .stroke(Color.white.opacity(0.45), lineWidth: 1)
                        .frame(width: guideRect.width, height: guideRect.height)
                        .position(x: guideRect.midX, y: guideRect.midY)
                }

                // Rule of Thirds
                if monitoring.showRuleOfThirds {
                    Path { path in
                        for i in 1...2 {
                            let x = guideRect.minX + guideRect.width * CGFloat(i) / 3.0
                            path.move(to: CGPoint(x: x, y: guideRect.minY))
                            path.addLine(to: CGPoint(x: x, y: guideRect.maxY))

                            let y = guideRect.minY + guideRect.height * CGFloat(i) / 3.0
                            path.move(to: CGPoint(x: guideRect.minX, y: y))
                            path.addLine(to: CGPoint(x: guideRect.maxX, y: y))
                        }
                    }
                    .stroke(Color.white.opacity(0.28), lineWidth: 0.75)
                }

                // Center Crosshair
                if monitoring.showCenterCrosshair {
                    Path { path in
                        let cx = guideRect.midX
                        let cy = guideRect.midY
                        path.move(to: CGPoint(x: cx - 10, y: cy))
                        path.addLine(to: CGPoint(x: cx + 10, y: cy))
                        path.move(to: CGPoint(x: cx, y: cy - 10))
                        path.addLine(to: CGPoint(x: cx, y: cy + 10))
                    }
                    .stroke(Color.white.opacity(0.5), lineWidth: 1)
                }
            }
        }
    }

    private func fittedRect(aspect: Double, inside bounds: CGSize, originOffset: CGPoint = .zero) -> CGRect {
        guard bounds.width > 0, bounds.height > 0, aspect > 0 else { return .zero }
        let containerAspect = Double(bounds.width / bounds.height)
        let width: CGFloat
        let height: CGFloat
        if aspect > containerAspect {
            width = bounds.width
            height = bounds.width / CGFloat(aspect)
        } else {
            height = bounds.height
            width = bounds.height * CGFloat(aspect)
        }
        let x = originOffset.x + (bounds.width - width) / 2.0
        let y = originOffset.y + (bounds.height - height) / 2.0
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

private struct FocusReticleView: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color.amberAccent, lineWidth: 1.5)
                .frame(width: 58, height: 58)
            Circle()
                .fill(Color.amberAccent)
                .frame(width: 4, height: 4)
        }
    }
}

extension Color {
    static let amberAccent = Color(red: 0.98, green: 0.72, blue: 0.16)
    static let cinemaTallyRed = Color(red: 0.94, green: 0.16, blue: 0.20)
    static let hudSurface = Color.black.opacity(0.74)
}
