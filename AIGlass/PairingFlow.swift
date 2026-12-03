import Combine
import SwiftUI

enum PairingDestination: Hashable {
    case device
    case preparation
    case selectDevice
    case notFoundReason
}

@MainActor
final class PairingCoordinator: ObservableObject {
    @Published var path: [PairingDestination] = []
    @Published var showSearchingSheet = false
    /// Recreate the navigation container after a completed bind, once its sheet is gone.
    @Published private(set) var navigationResetID = UUID()
    @Published private(set) var pairingModel: GlassDeviceModel?
    @Published private(set) var selectedAPIModelName: String?
    @Published private(set) var selectedDeviceType: APIDeviceType?
    @Published private(set) var selectedEqName: String?
    @Published private(set) var selectedGuideItems: [DeviceGuideItem] = []
    @Published private(set) var selectedPrepareHTML: String?
    @Published private(set) var isBindingDevice = false
    @Published private(set) var bindStatusMessage: String?
    /// 用户已在列表中点「配对」后锁定弹窗为加载态，直到成功或失败。
    @Published private(set) var userConfirmedPairingDevice = false
    /// 配对列表点选后的即时提示（如设备已绑定）。
    @Published var pairingAlertMessage: String?
    @Published private(set) var pairingSearchNotice: String?
    /// 绑定成功但经典蓝牙（A2DP/AVRCP）未连上时的引导提示。
    @Published var classicAudioTipMessage: String?
    @Published private(set) var isWaitingForUnpairFactoryReset = false

    /// Gen1 G5K61 与Gen2 G5T71 共用连接管理，按 GATT 服务选择协议。
    let astraA1BleManager = AstraA1BleManager()

    weak var authSession: AuthSession? {
        didSet { observeDeviceCards() }
    }

    private var cancellables = Set<AnyCancellable>()
    private var deviceCardsObservation: AnyCancellable?
    private var hasStartedBind = false
    private var pairingAttempt = PairingAttemptState()
    private var deviceIdentityTimeout: Task<Void, Never>?
    private var isUnpairRequestInProgress = false
    private var isSearchingSheetPresented = false
    private var pendingSuccessfulPairingReturn: Int?

    init() {
        astraA1BleManager.pendingUnpairProvider = { [weak self] id in
            DeviceUnpairRecoveryStore.blocksReconnect(accountID: self?.authSession?.userInfo?.id,
                                                       serialNumber: id.uuidString, backendOrigin: BackendRouting.rootURL.absoluteString)
        }
        astraA1BleManager.deviceCardPresenceProvider = { [weak self] in
            self?.hasCorrespondingDeviceCard == true
        }
        astraA1BleManager.boundDeviceTypeProvider = { [weak self] targetID, hardwareSN in
            guard let auth = self?.authSession, auth.isLoggedIn else { return nil }
            return auth.userInfo?.device.first(where: {
                DeviceAvailabilityPolicy.matches(
                    serialNumber: $0.serialNumber, hardwareSN: $0.hardwareSN,
                    currentPeripheralID: targetID.uuidString, currentHardwareSN: hardwareSN
                )
            })?.deviceType
        }
        astraA1BleManager.gen1ImportAccountProvider = { [weak self] targetID, hardwareSN in
            guard let self, let auth = self.authSession, auth.isLoggedIn,
                  auth.homeDeviceCards.contains(where: { card in
                      !card.isFindDevice && DeviceAvailabilityPolicy.matches(
                          serialNumber: card.serialNumber, hardwareSN: card.hardwareSN,
                          currentPeripheralID: targetID.uuidString, currentHardwareSN: hardwareSN
                      )
                  }) else { return nil }
            return auth.userInfo.map { "user:\($0.id)" }
        }
        astraA1BleManager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        astraA1BleManager.$isDeviceInfoReady
            .receive(on: DispatchQueue.main)
            .sink { [weak self] ready in
                guard ready, let self, self.userConfirmedPairingDevice else { return }
                let token = self.pairingAttempt.generation
                Task { await self.bindDeviceIfNeeded(attempt: token) }
            }
            .store(in: &cancellables)

        astraA1BleManager.$connectionState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self, self.userConfirmedPairingDevice else { return }
                let message: String?
                switch state {
                case .failed(let value), .bluetoothUnavailable(let value):
                    message = value
                default:
                    message = nil
                }
                guard let message else { return }
                guard self.astraA1BleManager.connectionState == state else { return }
                if case .failed = state, self.pairingAttempt.phase == .waitingForIdentity {
                    self.retryPairingSearch(message: message)
                    return
                }
                self.cancelPairingAttempt()
                self.isBindingDevice = false
                self.hasStartedBind = false
                self.bindStatusMessage = nil
                self.pairingAlertMessage = message
                self.restoreBoundDeviceConnection()
            }
            .store(in: &cancellables)

        // 用户点列表中的「配对」后，底部弹框继续展示连接进度；只有 BLE 已就绪、
        // iOS 系统配对请求真正进入等待阶段时才收起，避免搜索列表阶段过早消失。
        astraA1BleManager.$statusMessage
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] message in
                guard let self,
                      self.userConfirmedPairingDevice,
                      message.contains("系统弹窗")
                        || message.localizedCaseInsensitiveContains("system alert") else {
                    return
                }
                self.showSearchingSheet = false
            }
            .store(in: &cancellables)
    }

    /// Uses the same real cards as HomeView. A find-device placeholder is never a device.
    private var hasCorrespondingDeviceCard: Bool {
        guard let authSession, authSession.isLoggedIn else { return false }
        return authSession.homeDeviceCards.contains { card in
            !card.isFindDevice && astraA1BleManager.matchesCurrentDevice(
                serialNumber: card.serialNumber, hardwareSN: card.hardwareSN
            )
        }
    }

    private func observeDeviceCards() {
        deviceCardsObservation = authSession?.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                // Deliver after AuthSession's @Published values change. Both BLE-observing
                // detail views and coordinator-observing home views must reevaluate the gate.
                self?.astraA1BleManager.objectWillChange.send()
                self?.objectWillChange.send()
            }
        astraA1BleManager.objectWillChange.send()
        objectWillChange.send()
    }

    func openPairingFlow() {
        guard path.isEmpty else { return }
        path.append(PairingDestination.selectDevice)
    }

    /// 选择设备后 → 去配对页。
    func goToPairDevice() {
        DispatchQueue.main.async {
            self.path.append(PairingDestination.device)
        }
    }

    /// 去配对页「去配对」→ 配对准备页。
    func goToPreparation() {
        DispatchQueue.main.async {
            self.path.append(PairingDestination.preparation)
        }
    }

    /// 记录所选型号信息，直接进入配对准备页。对齐 Android，删除多余「去配对」中间页。
    func selectDevice(_ model: DeviceModelItem, guideItems: [DeviceGuideItem]) {
        cancelPairingAttempt()
        selectedAPIModelName = model.modelName
        selectedDeviceType = model.deviceType
        selectedEqName = model.eqName
        selectedGuideItems = guideItems
        selectedPrepareHTML = model.localizedPrepareHTML
        pairingModel = model.glassDeviceModel
        hasStartedBind = false
        isBindingDevice = false
        bindStatusMessage = nil

        print("[Pairing] selected eq_name=\(model.eqName) model_name=\(model.modelName) guide_count=\(guideItems.count)")

        goToPreparation()
    }

    /// 单型号接口返回后刷新 prepare；只接受当前所选型号，避免快速切换时旧请求串页。
    func refreshSelectedDeviceModel(_ model: DeviceModelItem) {
        guard selectedAPIModelName == model.modelName else { return }
        selectedEqName = model.eqName
        selectedPrepareHTML = model.localizedPrepareHTML
        // The detail endpoint may not yet include the field added to the list.
        if let type = model.deviceType { selectedDeviceType = type }
        pairingModel = GlassDeviceModel(modelName: model.modelName, deviceType: selectedDeviceType)
    }

    /// 配对准备页「开始配对」→ 开始蓝牙扫描/连接。
    func startPairing() {
        cancelPairingAttempt()
        hasStartedBind = false
        isBindingDevice = false
        bindStatusMessage = nil
        userConfirmedPairingDevice = false
        showSearchingSheet = true

        switch pairingModel {
        case .astraA1, .luminaL1, .unknown:
            astraA1BleManager.startPairing(
                preferredDeviceName: selectedAPIModelName, deviceType: selectedDeviceType
            )
        case .none:
            bindStatusMessage = L10n.t("请先选择设备型号", "Select a device model first")
            showSearchingSheet = true
        }
    }

    func pairWithDiscoveredDevice(id: UUID) {
        guard !userConfirmedPairingDevice, !isBindingDevice else { return }
        guard discoveredPairingDevices.contains(where: { $0.id == id }) else {
            pairingAlertMessage = L10n.t("配对状态已失效，请重新搜索设备", "Pairing session expired. Search again.")
            return
        }
        // 该眼镜已在账号里：只提示，不连接、不绑定。
        if isPeripheralAlreadyBound(id) {
            print("[Pairing] tap already-bound device \(id.uuidString), skip connect")
            pairingAlertMessage = L10n.t("设备已绑定", "Already bound")
            return
        }

        switch pairingModel {
        case .astraA1, .luminaL1, .unknown:
            if astraA1BleManager.pairWithDiscoveredDevice(id: id) {
                userConfirmedPairingDevice = true
                startDeviceIdentityTimeout(peripheralID: id)
            } else {
                pairingAlertMessage = L10n.t("配对状态已失效，请重新搜索设备", "Pairing session expired. Search again.")
            }
        case .none:
            break
        }
    }

    /// iOS 上绑定的 `serial_number` 就是外设 UUID，可直接与扫描结果比对。
    private func isPeripheralAlreadyBound(_ id: UUID) -> Bool {
        let uuid = id.uuidString
        let devices = authSession?.userInfo?.device ?? []
        return devices.contains { device in
            let serial = device.serialNumber.trimmingCharacters(in: .whitespacesAndNewlines)
            return !serial.isEmpty && serial.caseInsensitiveCompare(uuid) == .orderedSame
        }
    }

    var discoveredPairingDevices: [DiscoveredBLEDevice] {
        guard let modelName = PairingDeviceNamePolicy.firstNonEmpty([selectedAPIModelName]) else { return [] }
        switch pairingModel {
        case .astraA1, .luminaL1, .unknown:
            // Android's search sheet displays the live scan name. Bound aliases
            // belong to home/settings and must not replace the matched series here.
            return astraA1BleManager.discoveredPairingDevices.filter { discovered in
                PairingDeviceNamePolicy.matchesModel(modelName, deviceName: discovered.displayName)
            }
        case .none:
            return []
        }
    }

    var isPairingSheetConnecting: Bool {
        // Background GATT probes also connect and discover services. Only a user
        // selection or backend binding may replace the search list with progress.
        isBindingDevice || userConfirmedPairingDevice
    }

    var pairingSheetLoadingText: String {
        if isBindingDevice {
            return L10n.t("正在绑定设备...", "Pairing device...")
        }
        if userConfirmedPairingDevice {
            if let bindStatusMessage, isBindFailureOrAlreadyBound(bindStatusMessage) {
                return bindStatusMessage
            }
            switch pairingModel {
            case .astraA1, .luminaL1, .unknown:
                if case .failed(let message) = astraA1BleManager.connectionState {
                    return message
                }
                let status = astraA1BleManager.statusMessage
                if status.contains("系统") || status.contains("system")
                    || status.contains("读取设备信息") || status.contains("Reading device info") {
                    return status
                }
                return L10n.t("正在配对", "Pairing")
            case .none:
                return L10n.t("正在配对", "Pairing")
            }
        }
        if isPairingSheetConnecting {
            return L10n.t("正在配对", "Pairing")
        }
        switch pairingModel {
        case .astraA1, .luminaL1, .unknown:
            if case .bluetoothUnavailable(let message) = astraA1BleManager.connectionState {
                return message
            }
            if astraA1BleManager.pairingScanWaitedForCandidates, discoveredPairingDevices.isEmpty {
                return L10n.t(
                    "暂未找到设备，请确认眼镜已进入配对模式，App 会继续搜索。",
                    "No device found yet. Make sure the glasses are in pairing mode. The app will keep searching."
                )
            }
            return L10n.t("正在搜索设备", "Searching for devices…")
        case .none:
            return L10n.t("正在搜索设备", "Searching for devices…")
        }
    }

    /// 用户主动取消搜索/连接。
    func cancelSearching() {
        cancelPairingAttempt()
        stopActivePairingIfNeeded()
        isBindingDevice = false
        bindStatusMessage = nil
        hasStartedBind = false
        userConfirmedPairingDevice = false
        showSearchingSheet = false
        restoreBoundDeviceConnection()
    }

    func onSearchingSheetPresented() {
        isSearchingSheetPresented = true
        DebugLogStore.logConnect("pairing search sheet presented", detail: "pathDepth=\(path.count)")
    }

    /// sheet 关闭时回调：连接成功则保留 BLE，否则停止扫描。
    func onSearchingSheetDismissed() {
        isSearchingSheetPresented = false
        DebugLogStore.logConnect("pairing search sheet dismissed", detail: "pathDepth=\(path.count) pendingSuccess=\(pendingSuccessfulPairingReturn != nil)")
        if let token = pendingSuccessfulPairingReturn {
            pendingSuccessfulPairingReturn = nil
            finishSuccessfulPairingNavigation(attempt: token)
            return
        }
        // 用户点「配对」后的程序化关闭：BLE 流程继续，不能当成取消。
        if userConfirmedPairingDevice { return }
        cancelPairingAttempt()
        stopActivePairingIfNeeded()
        isBindingDevice = false
        bindStatusMessage = nil
        userConfirmedPairingDevice = false
        restoreBoundDeviceConnection()
    }

    /// 配对未成功就退出时，把原本已连接的眼镜接回来（扫描/取消会断掉它）。
    func restoreBoundDeviceConnection() {
        guard !userConfirmedPairingDevice, !isBindingDevice,
              let authSession, authSession.isLoggedIn, let info = authSession.userInfo else { return }
        let serials = info.device.map(\.serialNumber)
        let ble = astraA1BleManager
        let savedIsBound = ble.savedPeripheralUUIDString.flatMap(UUID.init(uuidString:))
            .map(isPeripheralAlreadyBound) ?? false
        if !hasCorrespondingDeviceCard, (ble.isReady || (ble.savedPeripheralUUIDString != nil && !savedIsBound)) {
            DebugLogStore.logConnect("discard unbound pairing connection", detail: "reason=restore-bound-only ready=\(ble.isReady) savedIsBound=\(savedIsBound) cardCount=\(info.device.count)")
            ble.disconnectAndClearSession()
        }
        guard !serials.isEmpty else { return }
        astraA1BleManager.restoreBoundConnectionAfterPairing(boundSerialNumbers: serials)
    }

    func showNotFoundReason() {
        cancelPairingAttempt()
        stopActivePairingIfNeeded()
        isBindingDevice = false
        bindStatusMessage = nil
        hasStartedBind = false
        userConfirmedPairingDevice = false
        showSearchingSheet = false
        DispatchQueue.main.async {
            self.path.append(PairingDestination.notFoundReason)
        }
    }

    private func stopActivePairingIfNeeded() {
        switch pairingModel {
        case .astraA1, .luminaL1, .unknown:
            // GATT ready is not a completed pairing. Keep only an account device whose
            // real home card matches this connection; discard temporary pairing targets.
            if astraA1BleManager.isDeviceAvailable {
                return
            }
            DebugLogStore.logConnect("discard incomplete pairing connection", detail: "ready=\(astraA1BleManager.isReady) correspondingCard=\(hasCorrespondingDeviceCard)")
            astraA1BleManager.disconnectAndClearSession()
        case .none:
            break
        }
    }

    var searchingStatusMessage: String {
        if let bindStatusMessage {
            return bindStatusMessage
        }
        switch pairingModel {
        case .astraA1, .luminaL1, .unknown:
            return astraA1BleManager.statusMessage
        case .none:
            return L10n.t("查找设备中...", "Looking for devices...")
        }
    }

    var isSearchingInProgress: Bool {
        if isBindingDevice { return true }
        switch pairingModel {
        case .astraA1, .luminaL1, .unknown:
            switch astraA1BleManager.connectionState {
            case .ready:
                // 已连接，等待/正在绑定
                return bindStatusMessage == nil || isBindingDevice
            case .failed, .bluetoothUnavailable, .idle, .disconnected:
                return false
            default:
                return true
            }
        case .none:
            return true
        }
    }

    var didPairingFail: Bool {
        if let bindStatusMessage, !isBindingDevice,
           isBindFailureOrAlreadyBound(bindStatusMessage) {
            return true
        }
        switch pairingModel {
        case .astraA1, .luminaL1, .unknown:
            if case .failed = astraA1BleManager.connectionState { return true }
            if case .bluetoothUnavailable = astraA1BleManager.connectionState { return true }
            return false
        case .none:
            return false
        }
    }

    func pop() {
        DebugLogStore.logConnect("pairing back tapped", detail: "pathDepth=\(path.count) sheetRequested=\(showSearchingSheet) sheetPresented=\(isSearchingSheetPresented)")
        if path.isEmpty {
            // UIKit can retain the completed pairing controller after its SwiftUI
            // path was cleared. Recreate that stack; never disconnect the bound BLE.
            cancelPairingAttempt()
            showSearchingSheet = false
            navigationResetID = UUID()
            DebugLogStore.logConnect("pairing back repaired empty navigation path", detail: "ready=\(astraA1BleManager.isReady)")
            return
        }
        if userConfirmedPairingDevice || showSearchingSheet {
            cancelSearching()
        } else {
            cancelPairingAttempt()
        }
        DispatchQueue.main.async {
            guard !self.path.isEmpty else { return }
            self.path.removeLast()
        }
    }

    func popToRoot() {
        cancelPairingAttempt()
        let count = path.count
        guard count > 0 else { return }
        path.removeLast(count)
    }

    /// 重置账号相关配对界面。普通退登保留设备连接；账号注销才断开并清理。
    func resetForLogout(keepDeviceConnection: Bool) {
        astraA1BleManager.invalidateGen1MediaImportForLogout()
        cancelPairingAttempt()
        showSearchingSheet = false
        isBindingDevice = false
        bindStatusMessage = nil
        hasStartedBind = false
        pairingModel = nil
        selectedAPIModelName = nil
        selectedDeviceType = nil
        selectedEqName = nil
        selectedGuideItems = []
        selectedPrepareHTML = nil
        path.removeAll()
        if !keepDeviceConnection {
            astraA1BleManager.disconnectAndClearSession()
        }
    }

    /// Gen2普通解绑先确认设备恢复成功，再解除账号绑定并清理目标缓存。
    /// - Parameters:
    ///   - serialNumber: 蓝牙标识（`serial_number`）
    ///   - sn: 设备硬件 SN（`sn`）
    func pendingUnpairRecovery(serialNumber: String) -> DeviceUnpairRecovery? {
        guard let accountID = authSession?.userInfo?.id else { return nil }
        return DeviceUnpairRecoveryStore.pending(accountID: accountID, serialNumber: serialNumber, backendOrigin: BackendRouting.rootURL.absoluteString)
    }

    func unpairDevice(serialNumber: String, sn: String, force: Bool = false, fromFactoryReset: Bool = false) async throws {
        guard let authSession, authSession.isLoggedIn, let accountToken = authSession.token,
              !accountToken.isEmpty, let accountID = authSession.userInfo?.id else {
            throw APIError.server(message: L10n.t("用户信息尚未就绪，请稍后重试解绑", "Account information is not ready. Try unpairing again shortly."), code: -1)
        }
        guard !isUnpairRequestInProgress else {
            throw APIError.server(message: L10n.t("正在解绑，请稍候", "Unpairing in progress. Please wait"), code: -1)
        }
        guard !astraA1BleManager.isFirmwareUpgradeFlowBusy,
              !MediaImportManager.shared.isImporting, !AIRecordingImportManager.shared.isImporting else {
            throw APIError.server(message: L10n.t("请等待升级或导入完成后再解绑", "Wait for the update or import to finish before unpairing"), code: -1)
        }
        let backendOrigin = BackendRouting.rootURL.absoluteString
        let targetSerial = serialNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = DeviceUnpairRecoveryStore.pending(accountID: accountID, serialNumber: targetSerial, backendOrigin: backendOrigin)
        let suppliedSN = sn.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetSN = suppliedSN.isEmpty ? previous?.hardwareSN ?? "" : suppliedSN
        guard !targetSerial.isEmpty else { throw APIError.invalidResponse }
        if let previous, !suppliedSN.isEmpty, !previous.hardwareSN.isEmpty,
           previous.hardwareSN.caseInsensitiveCompare(suppliedSN) != .orderedSame {
            throw APIError.server(message: L10n.t("设备 SN 与待完成解绑记录不一致，请刷新设备信息", "The device SN differs from the pending unpair operation. Refresh device information."), code: -1)
        }
        isUnpairRequestInProgress = true
        defer { isUnpairRequestInProgress = false }
        let userID = authSession.phoneNumber
        let targetPeripheralID = UUID(uuidString: targetSerial)?.uuidString
        var isCurrentDevice = astraA1BleManager.matchesCurrentDevice(serialNumber: targetSerial, hardwareSN: targetSN)
        var liveSN: String?
        var bindingChecked = false
        do {
            DebugLogStore.logConnect("unbind: verify fresh binding", detail: "target=\(targetSerial) recovery=\(previous != nil)")
            let stillBound = try await authSession.verifyDeviceBindingForUnpair(serialNumber: targetSerial, sn: targetSN)
            try Task.checkCancellation()
            guard authSession.isLoggedIn, authSession.token == accountToken,
                  authSession.userInfo?.id == accountID, BackendRouting.rootURL.absoluteString == backendOrigin else { throw CancellationError() }
            bindingChecked = true
            if stillBound {
                var recovery = previous ?? DeviceUnpairRecovery(accountID: accountID, serialNumber: targetSerial,
                                         hardwareSN: targetSN, resetConfirmed: false, forceAllowed: force, backendOrigin: backendOrigin)
                isCurrentDevice = astraA1BleManager.matchesCurrentDevice(serialNumber: targetSerial, hardwareSN: targetSN)
                let targetConnected = isCurrentDevice && astraA1BleManager.isDeviceAvailable
                liveSN = isCurrentDevice ? astraA1BleManager.deviceSN?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
                if fromFactoryReset, !recovery.resetConfirmed {
                    guard targetConnected, astraA1BleManager.deviceGeneration == .gen2 else {
                        throw APIError.server(message: L10n.t("请先连接需要恢复出厂设置的二代眼镜", "Connect the second-generation glasses you want to reset first"), code: -1)
                    }
                }
                guard recovery.resetConfirmed || recovery.factoryResetNotRequired == true
                        || recovery.forceAllowed || force || targetConnected else {
                    throw APIError.server(message: L10n.t("请先连接需要解绑的眼镜", "Connect the glasses you want to unpair first"), code: -1)
                }
                if targetConnected, !recovery.resetConfirmed,
                   fromFactoryReset || (!recovery.forceAllowed && recovery.factoryResetNotRequired != true) {
                    guard astraA1BleManager.deviceGeneration != .unknown else {
                        throw APIError.server(message: L10n.t("正在识别设备，请稍后重试解绑", "Identifying the glasses. Try unpairing again shortly"), code: -1)
                    }
                    if astraA1BleManager.deviceGeneration == .gen1G5K61 {
                        // Android skips unsupported factory reset on Gen1. Do not
                        // wait for 0x08 or pretend its media data has been erased.
                        recovery.factoryResetNotRequired = true
                        DebugLogStore.logConnect("unbind: skip unsupported Gen1 factory reset", detail: "target=\(targetSerial) generation=gen1G5K61 resetCommandSent=false resetConfirmed=false next=server_unbind")
                    } else {
                        isWaitingForUnpairFactoryReset = true
                        do { try await astraA1BleManager.resetDeviceBeforeUnpair() }
                        catch { isWaitingForUnpairFactoryReset = false; throw error }
                        isWaitingForUnpairFactoryReset = false
                        recovery.resetConfirmed = true
                        // Preserve the original account's reset acknowledgement even
                        // if sign-in changes before cloud unbinding can finish.
                        DeviceUnpairRecoveryStore.save(recovery)
                    }
                }
                try Task.checkCancellation()
                guard authSession.isLoggedIn, authSession.token == accountToken,
                      authSession.userInfo?.id == accountID, BackendRouting.rootURL.absoluteString == backendOrigin else { throw CancellationError() }
                DeviceUnpairRecoveryStore.save(recovery)
                if let id = UUID(uuidString: targetSerial) {
                    astraA1BleManager.suspendConnectionForPendingUnpair(peripheralID: id)
                }
                DebugLogStore.logConnect("unbind: submitting server request", detail: "target=\(targetSerial) forced=\(force) resetPreviouslyConfirmed=\(recovery.resetConfirmed) resetNotRequired=\(recovery.factoryResetNotRequired == true) automaticPOSTRetry=false")
                try await authSession.unbindDevice(serialNumber: targetSerial, sn: targetSN)
            } else {
                DebugLogStore.logConnect("unbind: absence confirmed by fresh binding snapshot", detail: "target=\(targetSerial) repeatReset=false repeatPOST=false")
                authSession.applyConfirmedDeviceUnbind(serialNumber: targetSerial, sn: targetSN)
            }
        } catch {
            isWaitingForUnpairFactoryReset = false
            if error is CancellationError { throw error }
            if let pending = DeviceUnpairRecoveryStore.pending(accountID: accountID, serialNumber: targetSerial, backendOrigin: backendOrigin) {
                let message = pending.resetConfirmed
                    ? L10n.t("眼镜已确认重置，但账号解绑尚未确认。请重试核对服务器状态，不会重复重置眼镜。", "The glasses confirmed the reset, but account unbinding is not yet confirmed. Retry to check the server; the glasses will not be reset again.")
                    : L10n.t("账号解绑结果尚未确认。请重试核对服务器状态。", "Account unbinding is not yet confirmed. Retry to check the server status.")
                throw APIError.server(message: message + "\n" + error.localizedDescription, code: -1)
            }
            if !bindingChecked {
                throw APIError.server(message: L10n.t("无法核对服务器绑定状态，本次未执行设备重置。", "Could not check server binding. No device reset was performed by this attempt.") + "\n" + error.localizedDescription, code: -1)
            }
            throw error
        }
        guard authSession.isLoggedIn, authSession.token == accountToken,
              authSession.userInfo?.id == accountID, BackendRouting.rootURL.absoluteString == backendOrigin else { throw CancellationError() }
        astraA1BleManager.forgetCachedHardwareSN(forSerialNumber: targetSerial)
        for key in [targetSerial, targetSN, isCurrentDevice ? (liveSN ?? "") : ""].filter({ !$0.isEmpty }) {
            GlassesWifiCredentialStore.remove(deviceKey: key)
        }
        DeviceDisplayNameStore.remove(serialNumber: targetSerial)
        DeviceMediaSettings.clear(userId: userID, deviceKey: targetSerial)
        if !targetSN.isEmpty { DeviceMediaSettings.clear(userId: userID, deviceKey: targetSN) }

        // The user may have switched devices while the server request was in flight.
        if (targetPeripheralID != nil && astraA1BleManager.savedPeripheralUUIDString == targetPeripheralID)
            || astraA1BleManager.matchesCurrentDevice(serialNumber: targetSerial, hardwareSN: targetSN) {
            astraA1BleManager.disconnectAndClearSession()
            let remainingSerials = (authSession.userInfo?.device ?? []).map(\.serialNumber)
            astraA1BleManager.restoreBoundConnectionAfterPairing(
                boundSerialNumbers: remainingSerials
            )
        }

        print("[Pairing] unpair completed serial_number=\(serialNumber) sn=\(sn) current=\(isCurrentDevice)")
        DeviceUnpairRecoveryStore.remove(accountID: accountID, serialNumber: targetSerial, backendOrigin: backendOrigin)
    }

    /// 当前账号绑定的主设备序列号（用于解绑 `serial_number`）。
    var boundDeviceSerialNumber: String? {
        authSession?.userInfo?.device.first?.serialNumber
    }

    /// 当前账号绑定的主设备硬件 SN（用于解绑 `sn`）。
    /// 眼镜断连后实时 SN 会被清空，依次回退到本地缓存与 userinfo 返回值。
    var boundDeviceHardwareSN: String? {
        if let live = astraA1BleManager.deviceSN?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !live.isEmpty {
            return live
        }
        if let cached = astraA1BleManager.cachedHardwareSN(forSerialNumber: boundDeviceSerialNumber) {
            return cached
        }
        guard let stored = authSession?.userInfo?.device.first?.hardwareSN?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !stored.isEmpty else {
            return nil
        }
        return stored
    }

    /// BLE 读到设备信息后：绑定设备 → 刷新用户信息 → 回首页。
    private func bindDeviceIfNeeded(attempt token: Int) async {
        guard pairingAttempt.isCurrent(token) else { return }
        guard pairingModel != nil, userConfirmedPairingDevice, !hasStartedBind else { return }
        // 保留用户选择的销售型号；不能将Gen1或未知型号回退成 G5T71。
        guard let bindModelName = selectedAPIModelName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bindModelName.isEmpty else { return }
        guard let request = astraA1BleManager.bindDeviceSnapshot(appModelName: bindModelName) else { return }
        guard let peripheralID = UUID(uuidString: request.serialNumber),
              pairingAttempt.beginBinding(token: token, peripheralID: peripheralID) else { return }
        cancelDeviceIdentityTimeout()

        hasStartedBind = true
        isBindingDevice = true
        bindStatusMessage = L10n.t("正在绑定设备...", "Pairing device...")
        objectWillChange.send()

        print("[Pairing] bind request model_name=\(request.modelName) device_name=\(request.deviceName) sn=\(request.sn)")

        guard let authSession else {
            cancelPairingAttempt()
            isBindingDevice = false
            stopActivePairingIfNeeded()
            bindStatusMessage = L10n.t("绑定失败：未登录", "Bind failed: Not signed in")
            userConfirmedPairingDevice = false
            pairingAlertMessage = bindStatusMessage
            return
        }

        // 当前账号已绑定同一设备：提示后断开，不重复绑，保留 sheet 让用户看到提示。
        if isDeviceAlreadyBoundToCurrentAccount(request) {
            cancelPairingAttempt()
            isBindingDevice = false
            bindStatusMessage = L10n.t("设备已绑定", "Already bound")
            objectWillChange.send()
            print("[Pairing] device already bound to current account, disconnect without rebind sn=\(request.sn)")
            astraA1BleManager.disconnectAndClearSession()
            userConfirmedPairingDevice = false
            pairingAlertMessage = bindStatusMessage
            return
        }

        do {
            try await authSession.bindDeviceAndRefresh(request)
            guard pairingAttempt.isCurrent(token) else { return }
            isBindingDevice = false
            bindStatusMessage = L10n.t("绑定成功", "Bound successfully")
            objectWillChange.send()

            try? await Task.sleep(nanoseconds: 800_000_000)
            guard pairingAttempt.isCurrent(token) else { return }
            returnHomeAfterSuccessfulPairing(attempt: token)
        } catch {
            guard pairingAttempt.isCurrent(token) else { return }
            cancelPairingAttempt()
            isBindingDevice = false
            let message = error.localizedDescription
            // 已绑定其他账号：提示后断开，不做解绑/重绑。
            if AuthSession.isDeviceAlreadyBoundError(error) {
                bindStatusMessage = message.isEmpty ? L10n.t("设备已绑定", "Already bound") : message
                print("[Pairing] device already bound, disconnect without retry: \(bindStatusMessage ?? "")")
                astraA1BleManager.disconnectAndClearSession()
            } else {
                bindStatusMessage = L10n.t("绑定失败：\(message)", "Bind failed: \(message)")
                print("[Pairing] bind failed: \(message)")
                stopActivePairingIfNeeded()
            }
            userConfirmedPairingDevice = false
            pairingAlertMessage = bindStatusMessage
            objectWillChange.send()
        }
    }

    private func returnHomeAfterSuccessfulPairing(attempt token: Int) {
        guard pairingAttempt.isCurrent(token) else { return }
        // Popping while the search sheet is presented/dismissing can leave UIKit
        // showing a destination whose SwiftUI path is already empty (iOS 26).
        if showSearchingSheet || isSearchingSheetPresented {
            pendingSuccessfulPairingReturn = token
            DebugLogStore.logConnect("pairing success waiting for sheet dismissal", detail: "attempt=\(token) pathDepth=\(path.count)")
            showSearchingSheet = false
            return
        }
        finishSuccessfulPairingNavigation(attempt: token)
    }

    private func finishSuccessfulPairingNavigation(attempt token: Int) {
        guard pairingAttempt.isCurrent(token) else { return }
        if let serial = astraA1BleManager.deviceBluetoothIdentifier,
           authSession?.homeDeviceCards.contains(where: {
               !$0.isFindDevice && $0.serialNumber?.caseInsensitiveCompare(serial) == .orderedSame
           }) == true {
            authSession?.selectedHomeDeviceKey = serial
        }
        userConfirmedPairingDevice = false
        popToRoot()
        // A successful bind is a new home session. Rebuild its navigation stack
        // so no old pairing controller survives with an empty path. BLE is owned
        // by this coordinator and remains connected across the view replacement.
        navigationResetID = UUID()
        DebugLogStore.logConnect("pairing success returned home", detail: "attempt=\(token) pathDepth=\(path.count) ready=\(astraA1BleManager.isReady) navigationReset=\(navigationResetID)")
        checkClassicAudioConnectedAfterPairing()
    }

    /// Bound the BLE setup separately from the full 60-second pairing wait.
    private func startDeviceIdentityTimeout(peripheralID: UUID) {
        cancelDeviceIdentityTimeout()
        pairingSearchNotice = nil
        let token = pairingAttempt.begin(peripheralID: peripheralID)
        deviceIdentityTimeout = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled, let self, self.pairingAttempt.isCurrent(token) else { return }
                if self.astraA1BleManager.isReady {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                }
                guard !Task.isCancelled, self.pairingAttempt.expireIdentityWait(token: token) else { return }
                let state = self.astraA1BleManager.connectionState
                let message: String
                switch state {
                case .ready:
                    message = L10n.t("读取设备信息超时，正在重新搜索。", "Reading device information timed out. Searching again.")
                case .discoveringServices, .enablingNotifications:
                    message = L10n.t("蓝牙通信初始化超时，正在重新搜索。", "Bluetooth setup timed out. Searching again.")
                default:
                    message = L10n.t("连接眼镜超时，正在重新搜索。", "Connecting to the glasses timed out. Searching again.")
                }
                DebugLogStore.logConnect(
                    "pairing setup timeout",
                    detail: "target=\(peripheralID.uuidString) state=\(state) hasCompleteIdentity=\(self.astraA1BleManager.isDeviceInfoReady)"
                )
                self.retryPairingSearch(message: message)
            } catch {
                return
            }
        }
        DebugLogStore.logConnect("pairing identity wait started", detail: "setupTimeout=30s totalTimeout=60s peripheral=\(peripheralID.uuidString) attempt=\(token)")
    }

    private func retryPairingSearch(message: String) {
        stopActivePairingIfNeeded()
        if showSearchingSheet {
            startPairing()
            pairingSearchNotice = message
        } else {
            cancelPairingAttempt()
            isBindingDevice = false
            hasStartedBind = false
            bindStatusMessage = nil
            pairingAlertMessage = message
            restoreBoundDeviceConnection()
        }
    }

    private func cancelDeviceIdentityTimeout() {
        deviceIdentityTimeout?.cancel()
        deviceIdentityTimeout = nil
    }

    private func cancelPairingAttempt(reason: String = #function, file: StaticString = #fileID, line: UInt = #line) {
        pendingSuccessfulPairingReturn = nil
        if pairingAttempt.phase != .idle {
            DebugLogStore.logConnect("pairing attempt invalidated", detail: "source=\(reason) file=\(file) line=\(line) attempt=\(pairingAttempt.generation) phase=\(pairingAttempt.phase) target=\(pairingAttempt.peripheralID?.uuidString ?? "nil") ready=\(astraA1BleManager.isReady) correspondingCard=\(hasCorrespondingDeviceCard)")
        }
        cancelDeviceIdentityTimeout()
        pairingAttempt.cancel()
        pairingSearchNotice = nil
        userConfirmedPairingDevice = false
    }

    /// iOS 无公开 API 主动发起经典蓝牙连接，A2DP/AVRCP 只能由眼镜或系统设置建立。
    /// 绑定后经典蓝牙没起来时，媒体键（上一首/下一首）和音量都不会生效，这里提示用户手动连一次。
    private func checkClassicAudioConnectedAfterPairing() {
        let generation = pairingAttempt.generation
        Task { @MainActor in
            // 经典蓝牙常比 BLE 晚几秒，给足重试窗口再判定。
            try? await Task.sleep(nanoseconds: 9_000_000_000)
            guard pairingAttempt.generation == generation else { return }
            guard astraA1BleManager.isReady, !GlassesAudioRouteController.isOutputOnBluetooth else { return }
            print("[Pairing] classic bluetooth audio not connected after pairing")
            classicAudioTipMessage = L10n.t(
                "眼镜的蓝牙音频未连接，暂时无法用触控板控制音乐播放和音量。请到「设置 > 蓝牙」中连接这副眼镜。",
                "Bluetooth audio is not connected. Touchpad music and volume controls won't work until you connect these glasses in Settings > Bluetooth."
            )
        }
    }

    private func isBindFailureOrAlreadyBound(_ message: String) -> Bool {
        message.contains("失败")
            || message.localizedCaseInsensitiveContains("failed")
            || message.contains("已绑定")
            || message.localizedCaseInsensitiveContains("already bound")
    }
    private func isDeviceAlreadyBoundToCurrentAccount(_ request: BindDeviceRequest) -> Bool {
        let devices = authSession?.userInfo?.device ?? []
        let serial = request.serialNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let sn = request.sn.trimmingCharacters(in: .whitespacesAndNewlines)
        return devices.contains { device in
            let deviceSerial = device.serialNumber.trimmingCharacters(in: .whitespacesAndNewlines)
            let deviceSN = device.hardwareSN?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !serial.isEmpty, !deviceSerial.isEmpty,
               serial.caseInsensitiveCompare(deviceSerial) == .orderedSame {
                return true
            }
            if !sn.isEmpty, !deviceSN.isEmpty,
               sn.caseInsensitiveCompare(deviceSN) == .orderedSame {
                return true
            }
            return false
        }
    }
}
