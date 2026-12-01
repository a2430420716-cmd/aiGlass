import Foundation

@main
@MainActor
enum UnpairCoordinatorTests {
    static var checks = 0
    static let accountID = 7_193_011
    static let origin = BackendRouting.rootURL.absoluteString
    static var targets: [String] = []

    static func check(_ value: Bool, _ message: String) {
        checks += 1
        precondition(value, message)
    }

    static func fixture(_ generation: DeviceGeneration) -> (UnpairCoordinatorProbe, UnpairProbeAuth, UnpairProbeBLE, String) {
        let target = UUID().uuidString
        targets.append(target)
        let auth = UnpairProbeAuth(accountID: accountID, target: target)
        let ble = UnpairProbeBLE(generation: generation, target: target)
        return (UnpairCoordinatorProbe(auth: auth, ble: ble), auth, ble, target)
    }

    static func pending(_ target: String) -> DeviceUnpairRecovery? {
        DeviceUnpairRecoveryStore.pending(accountID: accountID, serialNumber: target, backendOrigin: origin)
    }

    static func main() async throws {
        defer {
            for target in targets {
                DeviceUnpairRecoveryStore.remove(accountID: accountID, serialNumber: target, backendOrigin: origin)
            }
        }

        let (gen1, auth1, ble1, target1) = fixture(.gen1G5K61)
        try await gen1.unpairDevice(serialNumber: target1, sn: "fixture-SN")
        check(ble1.resetCount == 0, "Gen1 must not send unsupported reset or wait 30 seconds")
        check(auth1.events == ["verify", "post"], "Gen1 validates the binding before one unbind request")
        check(auth1.submitted.first?.0 == target1 && auth1.submitted.first?.1 == "fixture-SN", "Unbind uses the requested UUID and SN")
        check(auth1.userInfo?.device.isEmpty == true && pending(target1) == nil, "Successful Gen1 unbinding removes the card and pending record")
        check(!gen1.isWaitingForUnpairFactoryReset && !gen1.isUnpairRequestInProgress, "Gen1 never leaves reset progress displayed")

        let (retry, authRetry, bleRetry, retryTarget) = fixture(.gen1G5K61)
        authRetry.unbindError = UnpairProbeError.network
        do {
            try await retry.unpairDevice(serialNumber: retryTarget, sn: "fixture-SN")
            preconditionFailure("Network failure must remain visible")
        } catch {}
        check(authRetry.submitted.count == 1, "A failed unbind POST is not automatically repeated")
        check(bleRetry.resetCount == 0 && pending(retryTarget)?.factoryResetNotRequired == true,
              "Gen1's reset exemption persists before the uncertain POST")
        check(pending(retryTarget)?.resetConfirmed == false && pending(retryTarget)?.forceAllowed == false,
              "Gen1 does not claim data erasure or fabricate force-unbind consent")
        check(authRetry.userInfo?.device.count == 1, "A failed request preserves the saved binding")
        authRetry.unbindError = nil
        // Recreate coordinator after disconnect. The stored exemption permits continuation.
        let resumed = UnpairCoordinatorProbe(auth: authRetry, ble: bleRetry)
        try await resumed.unpairDevice(serialNumber: retryTarget, sn: "fixture-SN")
        check(authRetry.verifyCount == 2 && authRetry.submitted.count == 2, "Explicit retry verifies binding and submits once")
        check(bleRetry.resetCount == 0 && pending(retryTarget) == nil, "Offline Gen1 retry never falls back into a reset wait")

        let (reconcile, authGone, bleGone, goneTarget) = fixture(.gen1G5K61)
        authGone.unbindError = UnpairProbeError.network
        do { try await reconcile.unpairDevice(serialNumber: goneTarget, sn: "fixture-SN") } catch {}
        authGone.stillBound = false
        try await reconcile.unpairDevice(serialNumber: goneTarget, sn: "fixture-SN")
        check(authGone.submitted.count == 1 && bleGone.resetCount == 0,
              "Confirmed server absence finishes without repeating POST or reset")

        let (gen2, auth2, ble2, target2) = fixture(.gen2)
        try await gen2.unpairDevice(serialNumber: target2, sn: "fixture-SN")
        check(ble2.resetCount == 1 && auth2.submitted.count == 1, "Gen2 still requires successful factory reset before unbinding")

        let (reject, authReject, bleReject, rejectTarget) = fixture(.gen2)
        bleReject.resetError = UnpairProbeError.resetFailed
        do {
            try await reject.unpairDevice(serialNumber: rejectTarget, sn: "fixture-SN", fromFactoryReset: true)
            preconditionFailure("The factory reset entry must report a device reset failure")
        } catch {}
        check(bleReject.resetCount == 1 && authReject.submitted.isEmpty,
              "Gen2 reset failure must not submit account unbinding")
        check(!reject.isWaitingForUnpairFactoryReset && pending(rejectTarget) == nil, "Gen2 failure clears the progress overlay")

        let (gen2Retry, auth2Retry, ble2Retry, target2Retry) = fixture(.gen2)
        auth2Retry.unbindError = UnpairProbeError.network
        do {
            try await gen2Retry.unpairDevice(serialNumber: target2Retry, sn: "fixture-SN", fromFactoryReset: true)
            preconditionFailure("Unbind failure after factory reset must remain visible")
        } catch {}
        check(ble2Retry.resetCount == 1 && auth2Retry.submitted.count == 1,
              "The factory reset entry automatically submits account unbinding after the reset")
        check(pending(target2Retry)?.resetConfirmed == true && pending(target2Retry)?.factoryResetNotRequired != true,
              "Gen2 keeps its real reset acknowledgement separate from Gen1 exemption")
        auth2Retry.unbindError = nil
        try await gen2Retry.unpairDevice(serialNumber: target2Retry, sn: "fixture-SN")
        check(ble2Retry.resetCount == 1 && auth2Retry.submitted.count == 2,
              "Gen2 cloud retry still skips its previously acknowledged reset")

        let (resetGen1, authResetGen1, bleResetGen1, resetGen1Target) = fixture(.gen1G5K61)
        do {
            try await resetGen1.unpairDevice(serialNumber: resetGen1Target, sn: "fixture-SN", fromFactoryReset: true)
            preconditionFailure("The factory reset entry must reject a Gen1 connection")
        } catch {}
        check(bleResetGen1.resetCount == 0 && authResetGen1.submitted.isEmpty,
              "The factory reset entry cannot fall back to account-only unbinding")

        let (unknown, authUnknown, bleUnknown, unknownTarget) = fixture(.unknown)
        do { try await unknown.unpairDevice(serialNumber: unknownTarget, sn: "fixture-SN") } catch {}
        check(bleUnknown.resetCount == 0 && authUnknown.submitted.isEmpty, "Unknown generation does not silently inherit the Gen1 exemption")

        let (preflight, authBad, bleBad, badTarget) = fixture(.gen1G5K61)
        authBad.verificationError = UnpairProbeError.network
        do { try await preflight.unpairDevice(serialNumber: badTarget, sn: "fixture-SN") } catch {}
        check(bleBad.resetCount == 0 && authBad.submitted.isEmpty, "A failed binding preflight changes neither device nor account")

        let (forced, authForced, bleForced, forcedTarget) = fixture(.unknown)
        bleForced.isDeviceAvailable = false
        try await forced.unpairDevice(serialNumber: forcedTarget, sn: "fixture-SN", force: true)
        check(bleForced.resetCount == 0 && authForced.submitted.count == 1, "Explicit offline force removal retains its existing server-only route")
        print("Unpair coordinator: \(checks) assertions passed")
    }
}
