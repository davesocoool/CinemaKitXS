import Combine
import Foundation
import UIKit

/// Monitors A12 thermal state, battery charge, and NVMe free storage floor (Section 8).
final class SystemHealthMonitor: ObservableObject {
    @Published private(set) var thermalStatus: ThermalStatus
    @Published private(set) var batteryLevel: Float
    @Published private(set) var isCharging: Bool
    @Published private(set) var freeStorageBytes: Int64 = 0
    @Published private(set) var isStorageFloorReached: Bool = false

    @Published var storageFloorGB: Double = 2.0 {
        didSet {
            evaluateStorageFloor()
        }
    }

    @Published var autoStopOnCriticalThermal: Bool = true

    /// Invoked on the main thread when a recording safety limit (storage floor or critical thermal) trips.
    var onSafetyAutoStopTriggered: ((String) -> Void)?

    private var cancellables = Set<AnyCancellable>()
    private var storageTimer: DispatchSourceTimer?
    private let pollingQueue = DispatchQueue(label: "com.cinemakitxs.health.polling", qos: .utility)

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        self.thermalStatus = ThermalStatus(processThermalState: ProcessInfo.processInfo.thermalState)
        self.batteryLevel = UIDevice.current.batteryLevel
        self.isCharging = Self.isBatteryCharging(UIDevice.current.batteryState)

        observeSystemNotifications()
        startStoragePolling()
        pollFreeStorageNow()
    }

    deinit {
        storageTimer?.cancel()
        storageTimer = nil
    }

    /// Dynamically computes remaining recording time in seconds based on active preset throughput.
    func remainingRecordSeconds(for preset: CapturePreset) -> Double {
        let floorBytes = Int64(storageFloorGB * 1_073_741_824.0)
        let usableBytes = max(0, freeStorageBytes - floorBytes)
        let bytesPerSecond = max(1.0, preset.estimatedBytesPerSecond)
        return Double(usableBytes) / bytesPerSecond
    }

    func pollFreeStorageNow() {
        pollingQueue.async { [weak self] in
            let freeBytes = Self.queryAvailableStorageBytes()
            DispatchQueue.main.async {
                guard let self else { return }
                self.freeStorageBytes = freeBytes
                self.evaluateStorageFloor()
            }
        }
    }

    // MARK: - Private Monitoring

    private func observeSystemNotifications() {
        NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let updated = ThermalStatus(processThermalState: ProcessInfo.processInfo.thermalState)
                self.thermalStatus = updated
                if updated == .critical && self.autoStopOnCriticalThermal {
                    self.onSafetyAutoStopTriggered?("Thermal limit reached (Critical). Recording stopped safely.")
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.batteryLevel = UIDevice.current.batteryLevel
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.isCharging = Self.isBatteryCharging(UIDevice.current.batteryState)
            }
            .store(in: &cancellables)
    }

    private func startStoragePolling() {
        let timer = DispatchSource.makeTimerSource(queue: pollingQueue)
        timer.schedule(deadline: .now() + 1.5, repeating: 2.0, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            let freeBytes = Self.queryAvailableStorageBytes()
            DispatchQueue.main.async {
                guard let self else { return }
                self.freeStorageBytes = freeBytes
                self.evaluateStorageFloor()
            }
        }
        timer.resume()
        self.storageTimer = timer
    }

    private func evaluateStorageFloor() {
        let floorBytes = Int64(storageFloorGB * 1_073_741_824.0)
        let reached = freeStorageBytes > 0 && freeStorageBytes <= floorBytes
        let wasReached = isStorageFloorReached
        isStorageFloorReached = reached

        if reached && !wasReached {
            let formattedFloor = String(format: "%.1f GB", storageFloorGB)
            onSafetyAutoStopTriggered?("Storage floor (\(formattedFloor)) reached. Recording stopped safely.")
        }
    }

    private static func isBatteryCharging(_ state: UIDevice.BatteryState) -> Bool {
        state == .charging || state == .full
    }

    private static func queryAvailableStorageBytes() -> Int64 {
        let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        do {
            let values = try docsURL.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey
            ])
            if let important = values.volumeAvailableCapacityForImportantUsage {
                return important
            }
            if let standard = values.volumeAvailableCapacity {
                return Int64(standard)
            }
        } catch {
            return 0
        }
        return 0
    }
}
