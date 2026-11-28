import Darwin
import Foundation
import os

/// Errors emitted during direct NVMe CinemaDNG writes.
enum DiskWriterError: LocalizedError {
    case failedToOpenFile(path: String, errnoValue: Int32)
    case writeFailed(path: String, errnoValue: Int32)
    case directoryCreationFailed(URL, Error)

    var errorDescription: String? {
        switch self {
        case let .failedToOpenFile(path, code):
            return "Failed to open \(path) for writing (errno \(code): \(String(cString: strerror(code))))."
        case let .writeFailed(path, code):
            return "Failed writing to \(path) (errno \(code): \(String(cString: strerror(code))))."
        case let .directoryCreationFailed(url, error):
            return "Failed creating directory \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }
}

/// Non-atomic, serial NVMe disk writer optimized for sustained CinemaDNG capture on A12.
/// Strictly uses POSIX `open`/`write`/`close` wrapped in `autoreleasepool` (never `.atomic`).
final class DiskWriterQueue {
    private let ioQueue = DispatchQueue(
        label: "com.cinemakitxs.diskwriter.serial",
        qos: .userInitiated
    )
    private let metricsLock = OSAllocatedUnfairLock(initialState: MetricsState())

    private struct MetricsState {
        var pendingWrites: Int = 0
        var clipBytesWritten: Int64 = 0
        var rollingBytes: Int64 = 0
        var rollingWindowStart: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        var currentMBps: Double = 0.0
    }

    let documentsDirectory: URL
    let clipsRootDirectory: URL
    let lutsRootDirectory: URL

    init(fileManager: FileManager = .default) {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        self.documentsDirectory = docs
        self.clipsRootDirectory = docs.appendingPathComponent("Clips", isDirectory: true)
        self.lutsRootDirectory = docs.appendingPathComponent("LUTs", isDirectory: true)

        ensureStandardDirectoriesExist(fileManager: fileManager)
    }

    var pendingWriteCount: Int {
        metricsLock.withLock { $0.pendingWrites }
    }

    var currentWriteMBps: Double {
        metricsLock.withLock { $0.currentMBps }
    }

    var totalClipBytesWritten: Int64 {
        metricsLock.withLock { $0.clipBytesWritten }
    }

    func resetClipMetrics() {
        metricsLock.withLock { state in
            state.clipBytesWritten = 0
            state.rollingBytes = 0
            state.rollingWindowStart = CFAbsoluteTimeGetCurrent()
            state.currentMBps = 0.0
        }
    }

    func ensureStandardDirectoriesExist(fileManager: FileManager = .default) {
        for directory in [clipsRootDirectory, lutsRootDirectory] {
            if !fileManager.fileExists(atPath: directory.path) {
                try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }
    }

    /// Creates a unique folder inside `Documents/Clips/` for a CinemaDNG sequence.
    func createClipDirectory(named folderName: String) throws -> URL {
        let fm = FileManager.default
        ensureStandardDirectoriesExist(fileManager: fm)

        var targetURL = clipsRootDirectory.appendingPathComponent(folderName, isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: targetURL.path) {
            targetURL = clipsRootDirectory.appendingPathComponent("\(folderName)_\(suffix)", isDirectory: true)
            suffix += 1
        }

        do {
            try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
            return targetURL
        } catch {
            throw DiskWriterError.directoryCreationFailed(targetURL, error)
        }
    }

    /// Enqueues a non-atomic direct POSIX write for a single `.dng` frame.
    func enqueueRawFrame(
        data: Data,
        to fileURL: URL,
        completion: @escaping (Result<Int, Error>) -> Void
    ) {
        metricsLock.withLock { $0.pendingWrites += 1 }

        ioQueue.async { [weak self] in
            guard let self else {
                completion(.failure(DiskWriterError.writeFailed(path: fileURL.path, errnoValue: ECANCELED)))
                return
            }

            let writeResult: Result<Int, Error> = autoreleasepool {
                Self.writeDirectlyPOSIX(data: data, to: fileURL)
            }

            let now = CFAbsoluteTimeGetCurrent()
            self.metricsLock.withLock { state in
                state.pendingWrites = max(0, state.pendingWrites - 1)
                if case let .success(writtenBytes) = writeResult {
                    state.clipBytesWritten += Int64(writtenBytes)
                    state.rollingBytes += Int64(writtenBytes)
                    let elapsed = now - state.rollingWindowStart
                    if elapsed >= 0.5 {
                        state.currentMBps = (Double(state.rollingBytes) / 1_048_576.0) / elapsed
                        state.rollingBytes = 0
                        state.rollingWindowStart = now
                    }
                }
            }

            completion(writeResult)
        }
    }

    /// Writes clip metadata JSON sequentially on the same I/O queue after pending frames.
    func enqueueMetadataJSON<T: Encodable>(
        _ payload: T,
        to fileURL: URL,
        completion: ((Error?) -> Void)? = nil
    ) {
        ioQueue.async {
            let errorResult: Error? = autoreleasepool {
                do {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    let encoded = try encoder.encode(payload)
                    switch Self.writeDirectlyPOSIX(data: encoded, to: fileURL) {
                    case .success:
                        return nil
                    case let .failure(error):
                        return error
                    }
                } catch {
                    return error
                }
            }
            completion?(errorResult)
        }
    }

    /// Executes `completion` once all previously enqueued disk writes have drained.
    func notifyWhenDrained(completion: @escaping () -> Void) {
        ioQueue.async {
            completion()
        }
    }

    // MARK: - POSIX Direct Write Implementation

    private static func writeDirectlyPOSIX(data: Data, to fileURL: URL) -> Result<Int, Error> {
        let path = fileURL.path
        let fileMode: mode_t = S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH
        let fd = path.withCString { cPath in
            Darwin.open(cPath, O_WRONLY | O_CREAT | O_TRUNC, fileMode)
        }
        guard fd >= 0 else {
            return .failure(DiskWriterError.failedToOpenFile(path: path, errnoValue: errno))
        }
        defer {
            Darwin.close(fd)
        }

        let totalBytes = data.count
        var bytesWritten = 0

        let status: Result<Int, Error> = data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                return .success(0)
            }
            while bytesWritten < totalBytes {
                let remaining = totalBytes - bytesWritten
                let pointer = baseAddress.advanced(by: bytesWritten)
                let written = Darwin.write(fd, pointer, remaining)
                if written < 0 {
                    if errno == EINTR {
                        continue
                    }
                    return .failure(DiskWriterError.writeFailed(path: path, errnoValue: errno))
                }
                bytesWritten += written
            }
            return .success(bytesWritten)
        }

        return status
    }
}
