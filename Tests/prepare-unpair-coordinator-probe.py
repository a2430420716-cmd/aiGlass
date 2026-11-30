"""Exercise the production unpair coordinator with simulated transport and account IO."""
from pathlib import Path
import sys

repo = Path(__file__).resolve().parents[1]
source = (repo / 'AIGlass/PairingFlow.swift').read_text(encoding='utf-8')
protocol = (repo / 'AIGlass/Bluetooth/Gen1/Gen1Protocol.swift').read_text(encoding='utf-8')


def block(text, marker):
    start = text.index(marker)
    cursor = text.index('{', start) + 1
    depth = 1
    while depth:
        if text[cursor] == '{':
            depth += 1
        elif text[cursor] == '}':
            depth -= 1
        cursor += 1
    return text[start:cursor]


probe = '''import Foundation

enum L10n { static func t(_ chinese: String, _ english: String) -> String { chinese } }
enum APIError: Error { case invalidResponse; case server(message: String, code: Int) }
enum UnpairProbeError: Error { case network, resetFailed }
enum BackendRouting { static let rootURL = URL(string: "https://unpair-fixture.invalid/")! }
enum DebugLogStore { static func logConnect(_ event: String, detail: String) {} }
struct UnpairProbeDevice { let serialNumber: String }
struct UnpairProbeUser { let id: Int; var device: [UnpairProbeDevice] }

@MainActor
final class UnpairProbeAuth {
    var isLoggedIn = true
    var token: String? = "local-fixture-token"
    var userInfo: UnpairProbeUser?
    let phoneNumber: String? = "local-fixture-account"
    var stillBound = true
    var verificationError: Error?
    var unbindError: Error?
    var verifyCount = 0
    var submitted: [(String, String)] = []
    var events: [String] = []
    init(accountID: Int, target: String) {
        userInfo = UnpairProbeUser(id: accountID, device: [UnpairProbeDevice(serialNumber: target)])
    }
    func verifyDeviceBindingForUnpair(serialNumber: String, sn: String) async throws -> Bool {
        verifyCount += 1
        events.append("verify")
        if let verificationError { throw verificationError }
        return stillBound
    }
    func unbindDevice(serialNumber: String, sn: String) async throws {
        submitted.append((serialNumber, sn))
        events.append("post")
        if let unbindError { throw unbindError }
        applyConfirmedDeviceUnbind(serialNumber: serialNumber, sn: sn)
    }
    func applyConfirmedDeviceUnbind(serialNumber: String, sn: String) {
        userInfo?.device.removeAll { $0.serialNumber == serialNumber }
    }
}

@MainActor
final class UnpairProbeBLE {
    var isFirmwareUpgradeFlowBusy = false
    var isDeviceAvailable = true
    var deviceGeneration: DeviceGeneration
    var deviceSN: String? = "fixture-SN"
    var savedPeripheralUUIDString: String?
    var currentTarget: String?
    var resetError: Error?
    var resetCount = 0
    var suspended: [UUID] = []
    var disconnectCount = 0
    init(generation: DeviceGeneration, target: String) {
        deviceGeneration = generation
        savedPeripheralUUIDString = target
        currentTarget = target
    }
    func matchesCurrentDevice(serialNumber: String, hardwareSN: String) -> Bool {
        serialNumber == currentTarget
    }
    func resetDeviceBeforeUnpair() async throws {
        resetCount += 1
        if let resetError { throw resetError }
    }
    func suspendConnectionForPendingUnpair(peripheralID: UUID) {
        suspended.append(peripheralID)
        if peripheralID.uuidString == currentTarget {
            isDeviceAvailable = false
            deviceGeneration = .unknown
        }
    }
    func forgetCachedHardwareSN(forSerialNumber: String) {}
    func disconnectAndClearSession() { disconnectCount += 1; currentTarget = nil }
    func restoreBoundConnectionAfterPairing(boundSerialNumbers: [String]) {}
}

@MainActor
final class MediaImportManager {
    static let shared = MediaImportManager()
    var isImporting = false
}
@MainActor
final class AIRecordingImportManager {
    static let shared = AIRecordingImportManager()
    var isImporting = false
}
enum GlassesWifiCredentialStore { static func remove(deviceKey: String) {} }
enum DeviceDisplayNameStore { static func remove(serialNumber: String) {} }
enum DeviceMediaSettings { static func clear(userId: String?, deviceKey: String) {} }

@MainActor
final class UnpairCoordinatorProbe {
    let authSession: UnpairProbeAuth?
    let astraA1BleManager: UnpairProbeBLE
    var isUnpairRequestInProgress = false
    var isWaitingForUnpairFactoryReset = false
    init(auth: UnpairProbeAuth, ble: UnpairProbeBLE) {
        authSession = auth
        astraA1BleManager = ble
    }
'''
probe += block(source, '    func unpairDevice(') + '\n}\n'
Path(sys.argv[1]).write_text('import Foundation\n' + block(protocol, 'enum DeviceGeneration:') + '\n' + probe,
                            encoding='utf-8')
