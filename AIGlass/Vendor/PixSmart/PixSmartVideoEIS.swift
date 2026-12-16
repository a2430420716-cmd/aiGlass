import Foundation
import UIKit

/// PixSmart 视频防抖 Swift 封装。处理失败返回 false，由导入流程保留原视频。
enum PixSmartVideoEIS {
    /// Enable Gen1 stabilization and its import-time license preflight.
    static let gen1StabilizationEnabled = true
    /// Explicit entry point prevents a Gen1 import from inheriting Gen2 parameters.
    static func stabilizeGen1Video(from inputURL: URL, to outputURL: URL, serialNumber: String?, progress: @escaping (Int) -> Void = { _ in }) async -> Bool {
        guard let serialNumber, !serialNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard gen1StabilizationEnabled else {
            DebugLogStore.logWiFi("临时测试版跳过视频防抖", detail: "file=\(inputURL.lastPathComponent) stabilizationEnabled=false rotationEnabled=true audioPreserved=true testVariant=gen1-no-eis")
            return false
        }
        try? FileManager.default.removeItem(at: outputURL)
        let cancellation = Gen1VideoCancellation()
        let diagnosticID = UUID().uuidString
        let started = ProcessInfo.processInfo.systemUptime
        func logAppState(_ event: String) {
            DebugLogStore.logWiFi("视频防抖运行状态", detail: "processingID=\(diagnosticID) file=\(inputURL.lastPathComponent) event=\(event) elapsedSeconds=\(ProcessInfo.processInfo.systemUptime - started) appState=\(UIApplication.shared.applicationState.rawValue) cancellationRequested=\(cancellation.wasCancelled)")
        }
        logAppState("start")
        let observers = [UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification,
                         UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in logAppState(name.rawValue) }
            }
        }
        defer { observers.forEach { NotificationCenter.default.removeObserver($0) } }
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return false }
            return await withCheckedContinuation { continuation in
                let task = PixSmartVideoStabilizer.stabilizeGen1Video(
                    at: inputURL,
                    outputURL: outputURL,
                    serialNumber: serialNumber,
                    progress: { current, total in
                        guard total > 0, current > 0 else { return }
                        let percent = min(99, current * 100 / total)
                        if cancellation.shouldPublishProgress(percent) {
                            Task { @MainActor in progress(percent) }
                        }
                        if cancellation.shouldLogProgress(percent) {
                            DebugLogStore.logWiFi("视频防抖进度", detail: "processingID=\(diagnosticID) percent=\(percent) elapsedSeconds=\(ProcessInfo.processInfo.systemUptime - started) callbackOnMainThread=\(Thread.isMainThread)")
                        }
                    },
                    completion: { success, message in
                        Task { @MainActor in
                            logAppState("completion")
                            DebugLogStore.logWiFi("视频防抖处理结束", detail: "processingID=\(diagnosticID) success=\(success) elapsedSeconds=\(ProcessInfo.processInfo.systemUptime - started) cancellationRequested=\(cancellation.wasCancelled) error=\(message ?? "none") interruptionCause=notInferredFromErrorText")
                            if !success { try? FileManager.default.removeItem(at: outputURL) }
                            continuation.resume(returning: success)
                        }
                    }
                )
                cancellation.install(task)
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    static func stabilizeVideo(from inputURL: URL, to outputURL: URL, serialNumber: String?, progress: @escaping (Int) -> Void = { _ in }) async -> Bool {
        guard let serialNumber, !serialNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        try? FileManager.default.removeItem(at: outputURL)
        let progressGate = VideoImportProgressGate()

        return await withCheckedContinuation { continuation in
            PixSmartVideoStabilizer.stabilizeVideo(
                at: inputURL,
                outputURL: outputURL,
                serialNumber: serialNumber,
                progress: { current, total in
                    guard total > 0, current > 0 else { return }
                    let percent = min(99, current * 100 / total)
                    if progressGate.shouldPublish(percent) {
                        Task { @MainActor in progress(percent) }
                    }
                    if percent % 10 == 0 {
                        print("[PixSmartVideoEIS] progress \(current)/\(total) \(percent)%")
                    }
                },
                completion: { success, errorMessage in
                    if success {
                        print("[PixSmartVideoEIS] processing succeeded")
                    } else {
                        print("[PixSmartVideoEIS] fallback to original: \(errorMessage ?? "unknown error")")
                        try? FileManager.default.removeItem(at: outputURL)
                    }
                    continuation.resume(returning: success)
                }
            )
        }
    }
}

nonisolated private final class VideoImportProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastPercent = -1

    func shouldPublish(_ percent: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard percent > lastPercent else { return false }
        lastPercent = percent
        return true
    }
}

/// Cancellation can race the Objective-C method returning its handle.
/// Remember it until installation so neither ordering loses the stop request.
nonisolated private final class Gen1VideoCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: PixSmartVideoStabilizationTask?
    private var isCancelled = false
    private var lastLoggedProgress = -10
    private var lastPublishedProgress = -1

    var wasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isCancelled
    }

    func shouldPublishProgress(_ percent: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard percent > lastPublishedProgress else { return false }
        lastPublishedProgress = percent
        return true
    }

    func shouldLogProgress(_ percent: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard percent >= lastLoggedProgress + 10 else { return false }
        lastLoggedProgress = percent
        return true
    }

    func install(_ task: PixSmartVideoStabilizationTask) {
        lock.lock()
        self.task = task
        let cancelled = isCancelled
        lock.unlock()
        if cancelled { task.cancel() }
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let task = task
        lock.unlock()
        task?.cancel()
    }
}
