import Combine
import Foundation

/// An AP business session owns 0x37 replies; the recording handler must not consume them.
@MainActor
final class Gen1HotspotSession {
    let identity: Gen1APImportIdentity
    private let ble: AstraA1BleManager
    private var subscription: AnyCancellable?
    private var availabilityObservation: AnyCancellable?
    @Published private(set) var availability = Gen1HotspotAvailability.awaitingNetwork
    private var response: Result<Gen1HotspotCredentials, Error>?
    private var needsCleanup = false
    private var awaitingTransferShutdown = false

    init(ble: AstraA1BleManager, identity: Gen1APImportIdentity) {
        self.ble = ble
        self.identity = identity
    }

    func open(timeout: TimeInterval = 30) async throws -> Gen1HotspotCredentials {
        do {
            return try await openOnce(timeout: timeout)
        } catch Gen1APImportError.hotspotTimeout {
            try Task.checkCancellation()
            guard ble.isGen1MediaImportCurrent(identity) else { throw Gen1APImportError.targetChanged }
            DebugLogStore.logWiFi("热点信息超时，准备唯一一次自动重试", detail: "target=\(identity.targetID) retry=1/1 next=close_0x38_then_fresh_standby")
            let reportSequenceBeforeClose = ble.deviceRuntimeStatusReportSequence
            guard await close() == .settled else { throw Gen1APImportError.hotspotCleanupPending }
            needsCleanup = false
            try Task.checkCancellation()
            guard ble.isGen1MediaImportCurrent(identity) else { throw Gen1APImportError.targetChanged }
            return try await openOnce(timeout: timeout, requiresFreshStandby: true, reportSequenceBeforeClose: reportSequenceBeforeClose)
        }
    }

    private func openOnce(timeout: TimeInterval, requiresFreshStandby: Bool = false, reportSequenceBeforeClose: Int? = nil) async throws -> Gen1HotspotCredentials {
        try await requireStandbyBeforeOpen(requiresFresh: requiresFreshStandby, reportSequenceBeforeClose: reportSequenceBeforeClose)
        availabilityObservation?.cancel()
        availability = .awaitingNetwork
        availabilityObservation = ble.gen1ControlSubject.sink { [weak self] frame in
            guard let self, self.ble.isGen1MediaImportCurrent(self.identity),
                  self.ble.deviceBluetoothIdentifier == self.identity.targetID.uuidString else { return }
            var next = self.availability
            next.receive(command: frame.command, payload: frame.payload)
            guard next != self.availability else { return }
            self.availability = next
            DebugLogStore.logWiFi("本轮热点收到主控关机状态", detail: "target=\(self.identity.targetID) availability=\(next.rawValue) source=0x73 requiresRestart=\(next.requiresRestart) historyRetainedBeforeManualJoin=true")
        }
        response = nil
        subscription = ble.gen1ControlSubject.sink { [weak self] frame in
            guard let self, frame.command == Gen1Commands.openHotspot,
                  self.ble.isGen1MediaImportCurrent(self.identity),
                  self.ble.deviceBluetoothIdentifier == self.identity.targetID.uuidString,
                  self.response == nil else { return }
            // BUSY explicitly rejects this open. Do not send a shutdown that
            // could interrupt the operation which made the glasses busy.
            if frame.payload == Data([0xE3]) { self.needsCleanup = false }
            self.response = Result { try Gen1APImportProtocol.credentials(from: frame.payload) }
        }
        defer { subscription?.cancel(); subscription = nil }
        try Task.checkCancellation()
        guard ble.isGen1MediaImportCurrent(identity),
              ble.sendGen1Command(command: Gen1Commands.openHotspot) else {
            throw Gen1APImportError.sendFailed
        }
        needsCleanup = true
        DebugLogStore.logWiFi("已请求开启热点", detail: "command=0x37 payloadBytes=0 target=\(identity.targetID)")
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            guard ble.isGen1MediaImportCurrent(identity) else { throw Gen1APImportError.targetChanged }
            if let response { return try response.get() }
            if availability == .closed {
                DebugLogStore.logWiFi("热点启动期间已关闭，提前结束凭据等待", detail: "target=\(identity.targetID) evidence=0x73_04_then_00 next=existing_bounded_retry")
                throw Gen1APImportError.hotspotTimeout
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw Gen1APImportError.hotspotTimeout
    }

    /// Prefer fresh query/notification evidence; change-only firmware can fall
    /// back to its last reported standby if the current session is still idle.
    private func requireStandbyBeforeOpen(requiresFresh: Bool = false, reportSequenceBeforeClose: Int? = nil) async throws {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let initialStatus = Gen1DomainDeviceStatus(rawValue: ble.deviceRuntimeStatus.rawValue) ?? .unknown
        var statusWait = Gen1APImportStatusWait(startedAt: startedAt, current: initialStatus, requiresFresh: requiresFresh)
        var loggedShutdown = false
        // A fresh idle report received during the confirmed close also counts;
        // change-only firmware may not repeat it in response to another query.
        if let sequence = reportSequenceBeforeClose,
           ble.deviceRuntimeStatusReportSequence > sequence,
           ble.deviceRuntimeStatus == .standby,
           ble.lastReportedDeviceRuntimeStatus == .standby {
            statusWait.observe(.standby, at: startedAt)
        }
        var latestCommand: UInt8?
        let observation = ble.gen1ControlSubject.sink { [weak self] frame in
            guard let self, self.ble.isGen1MediaImportCurrent(self.identity),
                  self.ble.deviceBluetoothIdentifier == self.identity.targetID.uuidString,
                  frame.payload.count == 1,
                  let rawStatus = frame.payload.first,
                  (frame.command == Gen1Commands.deviceStatusQuery
                    || frame.command == Gen1Commands.deviceStatusChanged) else { return }
            latestCommand = frame.command
            let status = Gen1DeviceStatusMapper.toDomainStatus(rawStatus)
            let now = ProcessInfo.processInfo.systemUptime
            statusWait.observe(status, at: now)
        }
        defer { observation.cancel() }
        try Task.checkCancellation()
        guard ble.isGen1MediaImportCurrent(identity) else { throw Gen1APImportError.targetChanged }
        DebugLogStore.logWiFi("开启热点前查询最新设备状态", detail: "command=0x72 target=\(identity.targetID) cachedStatus=\(ble.deviceRuntimeStatus) queryTimeout=3s bootRecovery=\(statusWait.waitsForBoot) bootWaitLimit=30s shutdownWait=10s standbyStable=0.75s")
        guard ble.sendGen1Command(command: Gen1Commands.deviceStatusQuery) else {
            throw Gen1APImportError.statusUnconfirmed
        }
        while ProcessInfo.processInfo.systemUptime < statusWait.deadline {
            try Task.checkCancellation()
            guard ble.isGen1MediaImportCurrent(identity) else { throw Gen1APImportError.targetChanged }
            if let latestStatus = statusWait.latestStatus {
                if latestStatus == .shuttingDown {
                    if !loggedShutdown {
                        DebugLogStore.logWiFi("开启热点前等待主控收尾", detail: "target=\(identity.targetID) freshDeviceReport=true bootRecovery=\(statusWait.waitsForBoot) remainingSeconds=\(max(0, statusWait.deadline - ProcessInfo.processInfo.systemUptime)) openSent=false")
                        loggedShutdown = true
                    }
                } else {
                    try Gen1APImportProtocol.requireStandby(fresh: latestStatus, current: .unknown, lastReported: .unknown)
                    if statusWait.isReady(at: ProcessInfo.processInfo.systemUptime) {
                        DebugLogStore.logWiFi("开启热点前状态确认", detail: "freshDeviceReport=true sourceCommand=\(latestCommand.map { String(format: "0x%02X", $0) } ?? "none") status=\(latestStatus) stableStandby=true allowOpen=true target=\(identity.targetID)")
                        return
                    }
                }
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try Task.checkCancellation()
        guard ble.isGen1MediaImportCurrent(identity) else { throw Gen1APImportError.targetChanged }
        if statusWait.latestStatus != nil {
            // A fresh shutdown/unstable standby must never fall back to old idle.
            throw Gen1APImportError.deviceBusy
        }
        if requiresFresh || statusWait.waitsForBoot {
            DebugLogStore.logWiFi("等待结束仍未取得新的设备状态，未开启热点", detail: "target=\(identity.targetID) bootRecovery=\(statusWait.waitsForBoot) requiresFresh=\(requiresFresh) elapsedSeconds=\(ProcessInfo.processInfo.systemUptime - startedAt) openSent=false cachedStandbyNotAccepted=true")
            throw Gen1APImportError.statusUnconfirmed
        }
        let current = Gen1DomainDeviceStatus(rawValue: ble.deviceRuntimeStatus.rawValue) ?? .unknown
        let reported = Gen1DomainDeviceStatus(rawValue: ble.lastReportedDeviceRuntimeStatus.rawValue) ?? .unknown
        do {
            try Gen1APImportProtocol.requireStandby(fresh: nil, current: current, lastReported: reported)
            DebugLogStore.logWiFi("状态查询无回包，兼容设备已报告的空闲状态", detail: "target=\(identity.targetID) current=\(current) lastReported=\(reported) freshReport=false fallback=reportedStandby deviceBusyReplyStillRequired=true")
        } catch {
            DebugLogStore.logWiFi("状态未满足空闲条件，未开启热点", detail: "target=\(identity.targetID) current=\(current) lastReported=\(reported) openSent=false wifiApply=false error=\(error.localizedDescription)")
            throw error
        }
    }

    /// Must run before the TCP write, so fast 4 -> 0 notifications are retained.
    func prepareForTransferCompletion() throws {
        guard needsCleanup, ble.prepareGen1TransferCompletion(identity) else {
            throw Gen1APImportError.targetChanged
        }
        awaitingTransferShutdown = true
    }

    func transferCompletionFailed() {
        guard awaitingTransferShutdown else { return }
        ble.gen1TransferCompletionFailed(identity)
    }

    /// The manager owns cleanup beyond cancellation, timeout and session teardown.
    func close() async -> Gen1HotspotCleanup.Outcome {
        guard needsCleanup else { return .settled }
        if awaitingTransferShutdown {
            return await ble.waitForGen1TransferCompletion(identity)
        }
        return await ble.closeGen1Hotspot(identity)
    }
}
