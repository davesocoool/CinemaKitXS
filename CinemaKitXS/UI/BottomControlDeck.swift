import SwiftUI

/// Active floating parameter drawer anchored directly above `BottomControlDeck`.
enum ActiveControlDrawer: String, Equatable {
    case lens
    case fps
    case shutter
    case iso
    case whiteBalance
    case focus
    case format
    case slate
}

/// Bottom cinema control deck exposing Lens, FPS, Shutter Angle/Speed, ISO, White Balance,
/// Focus wheel, Format/Engine/Resolution drawer, and quick Slate editor.
struct BottomControlDeck: View {
    @Binding var preset: CapturePreset
    @Binding var slate: SlateMetadata
    @Binding var monitoring: MonitoringConfig
    @Binding var activeDrawer: ActiveControlDrawer?

    let availableLenses: [CameraLens]
    let minISO: Float
    let maxISO: Float
    let liveISO: Float
    let liveExposureSeconds: Double
    let liveLensPosition: Float
    let liveExposureOffsetEV: Float
    let isRecording: Bool
    @Binding var storageFloorGB: Double

    let onSelectLens: (CameraLens) -> Void
    let onSelectFPS: (Int) -> Void
    let onSelectResolution: (ResolutionMode) -> Void
    let onSelectEngine: (CaptureEngine) -> Void
    let onExposureChanged: () -> Void
    let onWhiteBalanceChanged: () -> Void
    let onFocusChanged: () -> Void
    let onToggleStabilization: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let drawer = activeDrawer, !monitoring.isControlLocked {
                drawerPanel(for: drawer)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            HStack(spacing: 6) {
                controlPill(
                    title: "LENS",
                    value: preset.lens.shortLabel,
                    subvalue: preset.lens.apertureLabel,
                    drawer: .lens
                )

                controlPill(
                    title: "FPS",
                    value: "\(preset.fps)",
                    subvalue: "FPS",
                    drawer: .fps
                )

                controlPill(
                    title: "SHUTTER",
                    value: preset.isAutoExposure ? "AUTO" : (preset.shutterAngleLock ? preset.shutterAngle.label : preset.formattedShutterSpeed),
                    subvalue: preset.isAutoExposure ? formattedLiveShutter : preset.formattedShutterSpeed,
                    drawer: .shutter
                )

                controlPill(
                    title: "ISO",
                    value: preset.isAutoExposure ? "AUTO" : "\(Int(preset.iso.rounded()))",
                    subvalue: String(format: "%+.1f EV", liveExposureOffsetEV),
                    drawer: .iso
                )

                controlPill(
                    title: "WB",
                    value: preset.isAutoWhiteBalance ? "AWB" : "\(Int(preset.kelvin.rounded()))K",
                    subvalue: preset.isAutoWhiteBalance ? "AUTO" : String(format: "T%+.0f", preset.tint),
                    drawer: .whiteBalance
                )

                controlPill(
                    title: "FOCUS",
                    value: preset.isAutoFocus ? "AF" : String(format: "%.2f", preset.manualFocusPosition),
                    subvalue: preset.lockFocusOnRecord ? "REC LOCK" : "MANUAL",
                    drawer: .focus
                )

                controlPill(
                    title: "FORMAT",
                    value: preset.resolution.shortLabel,
                    subvalue: preset.engine.shortLabel,
                    drawer: .format
                )
            }
            .opacity(monitoring.isControlLocked ? 0.55 : 1.0)
        }
    }

    private var formattedLiveShutter: String {
        let clamped = max(1.0 / 8000.0, liveExposureSeconds)
        return "1/\(max(1, Int((1.0 / clamped).rounded())))"
    }

    // MARK: - Control Pill

    private func controlPill(
        title: String,
        value: String,
        subvalue: String,
        drawer: ActiveControlDrawer
    ) -> some View {
        let isSelected = (activeDrawer == drawer)
        return Button {
            guard !monitoring.isControlLocked else { return }
            withAnimation(.easeInOut(duration: 0.16)) {
                activeDrawer = isSelected ? nil : drawer
            }
        } label: {
            VStack(spacing: 2) {
                Text(title)
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundColor(isSelected ? .amberAccent : .white.opacity(0.55))
                Text(value)
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundColor(isSelected ? .amberAccent : .white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(subvalue)
                    .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.65))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? Color.amberAccent.opacity(0.18) : Color.hudSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(isSelected ? Color.amberAccent : Color.white.opacity(0.16), lineWidth: isSelected ? 1.2 : 0.75)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Floating Parameter Drawers

    @ViewBuilder
    private func drawerPanel(for drawer: ActiveControlDrawer) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            switch drawer {
            case .lens:
                lensDrawer
            case .fps:
                fpsDrawer
            case .shutter:
                shutterDrawer
            case .iso:
                isoDrawer
            case .whiteBalance:
                whiteBalanceDrawer
            case .focus:
                focusDrawer
            case .format:
                formatDrawer
            case .slate:
                slateDrawer
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.black.opacity(0.88))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.white.opacity(0.20), lineWidth: 1)
                )
        )
    }

    private var lensDrawer: some View {
        HStack(spacing: 10) {
            drawerHeader("OPTICS")
            ForEach(availableLenses) { lens in
                chipButton(lens.displayName, isActive: preset.lens == lens, disabled: isRecording) {
                    onSelectLens(lens)
                }
            }
            Spacer()
            chipButton(
                preset.lockStabilization ? "OIS: LOCKED" : "OIS: ACTIVE",
                isActive: preset.lockStabilization
            ) {
                onToggleStabilization()
            }
        }
    }

    private var fpsDrawer: some View {
        let supported = preset.resolution.supportedFrameRates(for: preset.engine)
        return HStack(spacing: 8) {
            drawerHeader("FRAME RATE")
            ForEach(supported, id: \.self) { rate in
                chipButton("\(rate) fps", isActive: preset.fps == rate, disabled: isRecording) {
                    onSelectFPS(rate)
                }
            }
            Spacer()
            if preset.engine == .raw && preset.fps >= 30 && preset.resolution == .openGate4K {
                Text("Tip: 2K OG Binned recommended for 30p stability")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.amberAccent)
            }
        }
    }

    private var shutterDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                drawerHeader("SHUTTER")
                chipButton("AUTO EXP", isActive: preset.isAutoExposure) {
                    preset.isAutoExposure.toggle()
                    onExposureChanged()
                }
                chipButton("ANGLE LOCK", isActive: !preset.isAutoExposure && preset.shutterAngleLock) {
                    preset.isAutoExposure = false
                    preset.shutterAngleLock = true
                    onExposureChanged()
                }
                chipButton("MANUAL SPEED", isActive: !preset.isAutoExposure && !preset.shutterAngleLock) {
                    preset.isAutoExposure = false
                    preset.shutterAngleLock = false
                    onExposureChanged()
                }
                Spacer()
                Text(preset.formattedShutterBadge)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.amberAccent)
            }

            if !preset.isAutoExposure {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        if preset.shutterAngleLock {
                            ForEach(ShutterAngle.allCases) { angle in
                                chipButton(angle.label, isActive: preset.shutterAngle == angle) {
                                    preset.shutterAngle = angle
                                    onExposureChanged()
                                }
                            }
                        } else {
                            ForEach(CapturePreset.standardManualShutterDenominators, id: \.self) { denom in
                                let seconds = 1.0 / Double(denom)
                                let active = abs(preset.manualShutterSeconds - seconds) < 0.0001
                                chipButton("1/\(denom)", isActive: active) {
                                    preset.manualShutterSeconds = seconds
                                    onExposureChanged()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var isoDrawer: some View {
        let quickStops: [Float] = [50, 100, 200, 400, 800, 1600].filter { $0 >= minISO && $0 <= maxISO }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                drawerHeader("ISO SENSITIVITY")
                chipButton(preset.isAutoExposure ? "AUTO" : "LOCKED", isActive: preset.isAutoExposure) {
                    preset.isAutoExposure.toggle()
                    onExposureChanged()
                }
                ForEach(quickStops, id: \.self) { stop in
                    chipButton("\(Int(stop))", isActive: !preset.isAutoExposure && abs(preset.iso - stop) < 5) {
                        preset.isAutoExposure = false
                        preset.iso = stop
                        onExposureChanged()
                    }
                }
                Spacer()
                Text("ISO \(Int((preset.isAutoExposure ? liveISO : preset.iso).rounded()))  \(String(format: "%+.1f EV", liveExposureOffsetEV))")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.amberAccent)
            }

            if !preset.isAutoExposure {
                HStack(spacing: 10) {
                    Text("\(Int(minISO))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.white.opacity(0.6))
                    Slider(
                        value: Binding(
                            get: { Double(max(minISO, min(maxISO, preset.iso))) },
                            set: { newVal in
                                preset.iso = Float(newVal)
                                onExposureChanged()
                            }
                        ),
                        in: Double(minISO)...Double(max(minISO + 1, maxISO))
                    )
                    .tint(.amberAccent)
                    Text("\(Int(maxISO))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.white.opacity(0.6))
                }
            }
        }
    }

    private var whiteBalanceDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                drawerHeader("WHITE BALANCE")
                chipButton("AWB", isActive: preset.isAutoWhiteBalance) {
                    preset.isAutoWhiteBalance.toggle()
                    onWhiteBalanceChanged()
                }
                ForEach(WhiteBalancePreset.allCases) { wb in
                    let isSelected = !preset.isAutoWhiteBalance && abs(preset.kelvin - wb.kelvin) < 60
                    chipButton(wb.label, isActive: isSelected) {
                        preset.isAutoWhiteBalance = false
                        preset.kelvin = wb.kelvin
                        preset.tint = wb.tint
                        onWhiteBalanceChanged()
                    }
                }
                Spacer()
                Text("\(Int(preset.kelvin.rounded()))K  T\(Int(preset.tint.rounded()))")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.amberAccent)
            }

            if !preset.isAutoWhiteBalance {
                HStack(spacing: 14) {
                    HStack(spacing: 6) {
                        Text("TEMP")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.65))
                        Slider(
                            value: Binding(
                                get: { Double(preset.kelvin) },
                                set: {
                                    preset.kelvin = Float($0)
                                    onWhiteBalanceChanged()
                                }
                            ),
                            in: 2000...10000,
                            step: 50
                        )
                        .tint(.amberAccent)
                    }

                    HStack(spacing: 6) {
                        Text("TINT")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.65))
                        Slider(
                            value: Binding(
                                get: { Double(preset.tint) },
                                set: {
                                    preset.tint = Float($0)
                                    onWhiteBalanceChanged()
                                }
                            ),
                            in: -150...150,
                            step: 1
                        )
                        .tint(.green)
                    }
                }
            }
        }
    }

    private var focusDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                drawerHeader("MANUAL FOCUS")
                chipButton(preset.isAutoFocus ? "AF-C" : "MANUAL", isActive: preset.isAutoFocus) {
                    preset.isAutoFocus.toggle()
                    onFocusChanged()
                }
                chipButton("LOCK ON REC", isActive: preset.lockFocusOnRecord) {
                    preset.lockFocusOnRecord.toggle()
                }
                Spacer()
                Text(String(format: "POS %.3f", preset.isAutoFocus ? liveLensPosition : preset.manualFocusPosition))
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.amberAccent)
            }

            HStack(spacing: 10) {
                Text("NEAR")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.65))
                Slider(
                    value: Binding(
                        get: { Double(preset.manualFocusPosition) },
                        set: { newVal in
                            preset.isAutoFocus = false
                            preset.manualFocusPosition = Float(newVal)
                            onFocusChanged()
                        }
                    ),
                    in: 0.0...1.0
                )
                .tint(.amberAccent)
                Text("INF ∞")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.65))
            }
        }
    }

    private var formatDrawer: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                drawerHeader("ENGINE")
                ForEach(CaptureEngine.allCases) { engine in
                    let label = engine.isImplemented ? engine.displayName : "\(engine.shortLabel) (Ph 2)"
                    chipButton(label, isActive: preset.engine == engine, disabled: isRecording) {
                        onSelectEngine(engine)
                    }
                }
                Spacer()
                Text("RAM CAP: \(preset.maxInFlightRawFrames)")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.8))
                Stepper("", value: $preset.maxInFlightRawFrames, in: 4...10)
                    .labelsHidden()
                    .disabled(isRecording)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    drawerHeader("RES")
                    ForEach(ResolutionMode.allCases) { res in
                        chipButton("\(res.shortLabel) (\(res.width)×\(res.height))", isActive: preset.resolution == res, disabled: isRecording) {
                            onSelectResolution(res)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                drawerHeader("FLOOR")
                Text(String(format: "%.1f GB", storageFloorGB))
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.amberAccent)
                Stepper("", value: $storageFloorGB, in: 1.0...8.0, step: 0.5)
                    .labelsHidden()
                Spacer()
                chipButton("THIRDS", isActive: monitoring.showRuleOfThirds) {
                    monitoring.showRuleOfThirds.toggle()
                }
                chipButton("CROSSHAIR", isActive: monitoring.showCenterCrosshair) {
                    monitoring.showCenterCrosshair.toggle()
                }
                chipButton("DIM REC", isActive: monitoring.dimScreenDuringLongTakes) {
                    monitoring.dimScreenDuringLongTakes.toggle()
                }
            }
        }
    }

    private var slateDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                drawerHeader("DIGITAL SLATE")
                Text(slate.clipFolderName(preset: preset))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(.amberAccent)
                    .lineLimit(1)
                Spacer()
                ForEach(TimecodeMode.allCases) { mode in
                    chipButton("TC: \(mode.shortLabel)", isActive: slate.timecodeMode == mode) {
                        slate.timecodeMode = mode
                    }
                }
            }

            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Text("CAM")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.6))
                    ForEach(["A", "B", "C"], id: \.self) { cam in
                        chipButton(cam, isActive: slate.sanitizedCameraID == cam) {
                            slate.cameraID = cam
                        }
                    }
                }

                HStack(spacing: 4) {
                    Text("REEL \(String(format: "%03d", slate.reelNumber))")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                    Stepper("", value: $slate.reelNumber, in: 1...999)
                        .labelsHidden()
                }

                HStack(spacing: 4) {
                    Text("TAKE \(String(format: "%02d", slate.take))")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                    Stepper("", value: $slate.take, in: 1...99)
                        .labelsHidden()
                }

                Spacer()

                chipButton(slate.isCircleTake ? "★ CIRCLE TAKE" : "☆ CIRCLE TAKE", isActive: slate.isCircleTake) {
                    slate.isCircleTake.toggle()
                }
            }
        }
    }

    // MARK: - Helpers

    private func drawerHeader(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundColor(.white.opacity(0.6))
    }

    private func chipButton(
        _ title: String,
        isActive: Bool,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundColor(isActive ? .black : .white)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isActive ? Color.amberAccent : Color.white.opacity(0.12))
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1.0)
    }
}
