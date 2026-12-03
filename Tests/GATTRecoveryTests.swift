import Foundation

@main
enum GATTRecoveryTests {
    private static var assertionCount = 0

    private static func check(
        _ condition: @autoclosure () -> Bool,
        _ message: String,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        precondition(condition(), message, file: file, line: line)
        assertionCount += 1
    }

    static func main() {
        testConnectionTargetOwnership()
        testCachedPeripheralRediscoveryAfterTimeout()
        testStandbyReconnectKeepsNativeRequestPastTwentySeconds()
        testHomeReconnectBoundsReachabilityAndRescans()
        testReachableBoundTransportStillHasGATTTimeouts()
        testExplicitRetryCanUseCachedDeviceWithoutAdvertising()
        testSlowDiscoveryDoesNotConsumeNotificationBudget()
        testStaleWatchdogsCannotTerminateCurrentConnection()
        testRetryNeedsFailureAndConsumesAuthorization()
        testPollingDoesNotPostponeRetry()
        testRetryBackoffAndReset()
        testBoundReconnectScanAndFailureCooldowns()
        testBoundReconnectStopsAfterThreeRetries()
        print("GATT recovery: \(assertionCount) assertions passed")
    }

    private static func testConnectionTargetOwnership() {
        let a = UUID()
        let b = UUID()
        check(!BLEConnectionTargetPolicy.acceptsCallback(from: a, pairingActive: true,
                pairingTarget: nil, boundTarget: a),
              "Searching for B rejects A's delayed disconnect even while A remains saved")
        check(!BLEConnectionTargetPolicy.acceptsCallback(from: a, pairingActive: true,
                pairingTarget: b, boundTarget: a),
              "Connecting B rejects callbacks from previously bound A")
        check(BLEConnectionTargetPolicy.acceptsCallback(from: b, pairingActive: true,
                pairingTarget: b, boundTarget: a),
              "Explicit pairing B owns the connection before its binding is saved")
        check(BLEConnectionTargetPolicy.acceptsCallback(from: b, pairingActive: false,
                pairingTarget: nil, boundTarget: b),
              "The selected bound target can connect and report genuine disconnects")
        check(!BLEConnectionTargetPolicy.acceptsCallback(from: a, pairingActive: false,
                pairingTarget: nil, boundTarget: b),
              "An old device cannot overwrite a live B session after switching cards")
        check(!BLEConnectionTargetPolicy.acceptsCallback(from: a, pairingActive: false,
                pairingTarget: nil, boundTarget: nil),
              "Logout or unbinding rejects late callbacks without an authorized target")
    }

    private static func testCachedPeripheralRediscoveryAfterTimeout() {
        var policy = BoundBLEReconnectPolicy()
        check(!policy.requiresRediscovery, "A fresh binding can initially reuse its cached peripheral")
        policy.noteConnectionFailure(now: 20)
        check(policy.requiresRediscovery, "A real connection failure requires fresh advertising evidence for automatic retries")
        check(!policy.canRetry(now: 49), "Rediscovery still respects the automatic cooldown")
        check(policy.claimScan(now: 50), "Timeout recovery can scan even if a stale cache still exists")
        policy.didRediscoverTarget()
        check(!policy.requiresRediscovery && policy.failedAttempts == 1,
              "Rediscovery permits connecting without erasing the failure budget")
        policy.noteConnectionFailure(now: 70)
        policy.noteConnectionFailure(now: 100)
        check(policy.isExhausted && !policy.claimScan(now: 200),
              "Rediscovery never bypasses the three-attempt limit")
        policy.beginUserRetry()
        check(!policy.requiresRediscovery && policy.canRetry(now: 101) && policy.failedAttempts == 0,
              "An explicit retry may reconnect the cached UUID without requiring advertisements")
        check(policy.claimScan(now: 101), "An explicit retry can still scan immediately if the cache is missing")
        policy.reset()
        check(!policy.requiresRediscovery, "A successful connection clears stale-cache recovery state")
    }

    private static func testStandbyReconnectKeepsNativeRequestPastTwentySeconds() {
        let id = UUID(uuidString: "0CDEAF69-D394-EB62-362E-321CB97750B0")!
        var watchdog = GATTWatchdogPolicy()
        // Nov 4 trace: A2DP is active, retrieveConnectedPeripherals is empty, and
        // there is no didConnect. The native request is still waiting for BLE.
        for second in [0.0, 1.5, 12, 19.99, 20, 21.145, 30, 60, 180] {
            let token = watchdog.armBoundReconnect(
                peripheralID: id, phase: .connecting, hasTransportEvidence: false,
                now: second, timeout: 20
            )
            check(token == nil && watchdog.active == nil,
                  "A cached UUID or A2DP route must not arm a GATT failure deadline")
        }
        let claim = watchdog.armBoundReconnect(
            peripheralID: id, phase: .connecting, hasTransportEvidence: true,
            now: 185, timeout: 20
        )!
        check(claim.deadline == 205, "A late BLE connection receives a fresh GATT claim budget")
        check(!watchdog.accepts(claim, peripheralID: id, phase: .connecting, now: 200),
              "The earlier standby wait cannot shorten the claim deadline")
        watchdog.cancel()
        check(!watchdog.accepts(claim, peripheralID: id, phase: .connecting, now: 210),
              "Disconnect, unbinding or switching devices revokes the claim timer")
    }

    private static func testReachableBoundTransportStillHasGATTTimeouts() {
        let id = UUID()
        var watchdog = GATTWatchdogPolicy()
        let claim = watchdog.armBoundReconnect(
            peripheralID: id, phase: .connecting, hasTransportEvidence: true,
            now: 0, timeout: 20
        )!
        check(watchdog.accepts(claim, peripheralID: id, phase: .connecting, now: 20),
              "Confirmed BLE transport that cannot complete a claim must still time out")
        let discovery = watchdog.armBoundReconnect(
            peripheralID: id, phase: .discoveringServices, hasTransportEvidence: false,
            now: 12, timeout: 15
        )!
        check(discovery.deadline == 27,
              "Service discovery remains bounded independently of later system query results")
        let notifications = watchdog.armBoundReconnect(
            peripheralID: id, phase: .enablingNotifications, hasTransportEvidence: false,
            now: 25, timeout: 15
        )!
        check(!watchdog.accepts(discovery, peripheralID: id, phase: .enablingNotifications, now: 27),
              "Discovery's old deadline cannot interrupt notification subscription")
        check(watchdog.accepts(notifications, peripheralID: id, phase: .enablingNotifications, now: 40),
              "Notification subscription retains its full timeout protection")
        // A newly selected, unreachable bound device must not inherit an old timer.
        let other = UUID()
        check(watchdog.armBoundReconnect(peripheralID: other, phase: .connecting,
                  hasTransportEvidence: false, now: 26, timeout: 20) == nil,
              "A different offline target starts by waiting for reachability")
        check(!watchdog.accepts(notifications, peripheralID: id, phase: .enablingNotifications, now: 40),
              "An old device's watchdog cannot act after the target changes")
    }

    private static func testHomeReconnectBoundsReachabilityAndRescans() {
        let id = UUID()
        var watchdog = GATTWatchdogPolicy()
        let homeWait = watchdog.armBoundReconnect(
            peripheralID: id, phase: .connecting, hasTransportEvidence: false,
            limitReachabilityWait: true, now: 0, timeout: 15
        )!
        check(!watchdog.accepts(homeWait, peripheralID: id, phase: .connecting, now: 14.9),
              "Give CoreBluetooth time to connect the requested home device")
        check(watchdog.accepts(homeWait, peripheralID: id, phase: .connecting, now: 15),
              "A home request with no BLE callback cannot wait indefinitely")

        var retry = BoundBLEReconnectPolicy()
        retry.beginUserRetry(fromHome: true)
        retry.noteConnectionFailure(now: 15)
        check(retry.requiresRediscovery && !retry.claimScan(now: 16),
              "Wait briefly for the timed-out native request to release")
        check(retry.claimScan(now: 17), "A home retry can begin targeted rediscovery after two seconds")
        retry.noteConnectionFailure(now: 32)
        check(retry.claimScan(now: 34), "A full empty scan leaves time for one more attempt")
        retry.noteConnectionFailure(now: 49)
        check(retry.isExhausted && !retry.claimScan(now: 90), "Repeated failures leave the card available for user retry")
        retry.reset()
        check(!retry.isHomeRetry, "A successful or reset session restores passive reconnect behavior")
    }

    private static func testExplicitRetryCanUseCachedDeviceWithoutAdvertising() {
        var policy = BoundBLEReconnectPolicy()
        policy.noteConnectionFailure(now: 20)
        check(policy.requiresRediscovery && !policy.canRetry(now: 21),
              "Real automatic failure keeps rediscovery and cooldown protections")
        // Nov 4 trace: pull-to-refresh at 36s and card taps later kept scanning
        // without issuing connect. User retries must be able to reuse the bound UUID.
        policy.beginUserRetry()
        check(policy.canRetry(now: 36) && !policy.requiresRediscovery,
              "Manual retry need not wait for advertisements from sleeping glasses")
        check(policy.failedAttempts == 0, "A deliberate retry reopens the automatic budget")
        policy.noteConnectionFailure(now: 56)
        check(policy.requiresRediscovery && !policy.canRetry(now: 85),
              "An actual failure after manual retry restores normal automatic protections")
        check(policy.canRetry(now: 86), "Automatic retry still respects its original cooldown deadline")
    }

    private static func testBoundReconnectScanAndFailureCooldowns() {
        var policy = BoundBLEReconnectPolicy()
        check(policy.canRetry(now: 0), "A bound device can reconnect without waiting for system BLE evidence")
        check(policy.claimScan(now: 0), "Missing peripheral cache permits the first identity scan")
        for second in 1..<30 {
            check(!policy.claimScan(now: TimeInterval(second)), "Repeated home refreshes must not start another scan or move its deadline")
            check(policy.canRetry(now: TimeInterval(second)), "Scan cooldown must not block a subsequently retrieved cached peripheral")
        }
        check(policy.claimScan(now: 30), "A missing device can be scanned again after the cooldown")
        policy.noteConnectionFailure(now: 35)
        for second in 36..<65 {
            check(!policy.canRetry(now: TimeInterval(second)), "Actual connection failure waits 30 seconds")
            check(!policy.claimScan(now: TimeInterval(second)), "Scan fallback must not bypass connection failure cooldown")
        }
        check(policy.canRetry(now: 65), "Polling does not postpone the next connection attempt")
        check(policy.claimScan(now: 65), "Scan can resume when both deadlines have passed")
        policy.noteConnectionFailure(now: 66)
        policy.reset()
        check(policy.canRetry(now: 66), "Successful GATT setup clears the failure deadline")
        check(policy.claimScan(now: 66), "Successful GATT setup also clears old scan throttling")
    }

    private static func testBoundReconnectStopsAfterThreeRetries() {
        var policy = BoundBLEReconnectPolicy()
        check(policy.canRetry(now: 0), "Initial connection is allowed")
        for retry in 1...2 {
            let failedAt = TimeInterval((retry - 1) * 30)
            policy.noteConnectionFailure(now: failedAt)
            check(!policy.isExhausted, "Failure before retry \(retry) must leave that retry available")
            check(!policy.canRetry(now: failedAt + 29), "Each retry still respects cooldown")
            check(policy.canRetry(now: failedAt + 30), "Automatic retry \(retry) is allowed")
        }
        policy.noteConnectionFailure(now: 60)
        check(policy.isExhausted, "Failure of the third total attempt stops this cycle")
        check(policy.failedAttempts == 3, "Budget is three total automatic attempts")
        for second in 120...300 {
            check(!policy.canRetry(now: TimeInterval(second)), "Polling or foreground refresh must not reopen exhausted retries")
            check(!policy.claimScan(now: TimeInterval(second)), "Scanning cannot bypass exhausted retries")
        }
        policy.noteConnectionFailure(now: 400)
        check(policy.failedAttempts == 3, "Extra callbacks cannot grow or reset exhausted counter")
        check(!policy.resumeOnSystemConnection(targetMatches: false), "Another device's event cannot reopen retries")
        check(policy.isExhausted, "Unrelated Bluetooth events retain the stopped state")
        check(policy.resumeOnSystemConnection(targetMatches: true), "A new bound-target system event reopens retries")
        check(!policy.resumeOnSystemConnection(targetMatches: true), "Repeated events during an active cycle cannot reset failures")
        policy.noteConnectionFailure(now: 401)
        check(!policy.resumeOnSystemConnection(targetMatches: true), "A system event cannot erase failures within an active cycle")
        check(policy.failedAttempts == 1, "Active-cycle failure budget is preserved")
        policy.reset()
        check(policy.failedAttempts == 0 && !policy.isExhausted, "Success or explicit manual retry starts a new cycle")
        check(policy.canRetry(now: 400), "New cycle can connect immediately")
    }

    private static func testSlowDiscoveryDoesNotConsumeNotificationBudget() {
        let peripheralID = UUID()
        var policy = GATTWatchdogPolicy()
        check(policy.active == nil, "No watchdog exists before a connection starts")
        let connecting = policy.arm(peripheralID: peripheralID, phase: .connecting, now: 0, timeout: 15)
        let discovering = policy.arm(peripheralID: peripheralID, phase: .discoveringServices, now: 0, timeout: 15)
        // The reported failure: discovery finished at 13 seconds, but notifications
        // were failed at 15 seconds by a timer armed for the previous phase.
        let notifications = policy.arm(peripheralID: peripheralID, phase: .enablingNotifications, now: 13, timeout: 15)
        check(notifications.deadline == 28, "Notifications receive their own full 15-second budget")
        check(!policy.accepts(connecting, peripheralID: peripheralID, phase: .enablingNotifications, now: 15), "Old connect timer must not fail notification setup")
        check(!policy.accepts(discovering, peripheralID: peripheralID, phase: .enablingNotifications, now: 15), "Old discovery timer must not fail notification setup")
        check(!policy.accepts(discovering, peripheralID: peripheralID, phase: .discoveringServices, now: 15), "Even an old callback's captured phase cannot make its timer current")
        check(!policy.accepts(notifications, peripheralID: peripheralID, phase: .enablingNotifications, now: 15), "Notification setup remains live after two seconds")
        check(!policy.accepts(notifications, peripheralID: peripheralID, phase: .enablingNotifications, now: 27.999), "Current watchdog cannot fire early")
        check(policy.accepts(notifications, peripheralID: peripheralID, phase: .enablingNotifications, now: 28), "Current watchdog fires at its own deadline")
        check(policy.accepts(notifications, peripheralID: peripheralID, phase: .enablingNotifications, now: 29), "Delayed current watchdog still expires")
        policy.cancel()
        check(!policy.accepts(notifications, peripheralID: peripheralID, phase: .enablingNotifications, now: 29), "Successful setup cancels the watchdog")
    }

    private static func testStaleWatchdogsCannotTerminateCurrentConnection() {
        let firstID = UUID()
        let secondID = UUID()
        var policy = GATTWatchdogPolicy()
        let first = policy.arm(peripheralID: firstID, phase: .connecting, now: 10, timeout: 15)
        let replacement = policy.arm(peripheralID: firstID, phase: .connecting, now: 10, timeout: 15)
        check(first != replacement, "Rearming an identical phase and deadline creates a fresh token")
        check(!policy.accepts(first, peripheralID: firstID, phase: .connecting, now: 25), "Replaced timer cannot terminate the same phase")
        check(policy.accepts(replacement, peripheralID: firstID, phase: .connecting, now: 25), "Replacement timer remains valid")
        check(!policy.accepts(replacement, peripheralID: secondID, phase: .connecting, now: 25), "Timer requires current peripheral identity")
        check(!policy.accepts(replacement, peripheralID: firstID, phase: .discoveringServices, now: 25), "Timer requires current phase")
        let second = policy.arm(peripheralID: secondID, phase: .connecting, now: 20, timeout: 15)
        check(!policy.accepts(replacement, peripheralID: firstID, phase: .connecting, now: 40), "Switching devices invalidates the previous timer")
        check(policy.active == second, "Active watchdog belongs to the new device")
        check(policy.accepts(second, peripheralID: secondID, phase: .connecting, now: 35), "New device has a working watchdog")
        policy.cancel()
        check(policy.active == nil, "Cancel clears active watchdog")
        check(!policy.accepts(second, peripheralID: secondID, phase: .connecting, now: 100), "Cancelled timer cannot affect a disconnected device")
        let restarted = policy.arm(peripheralID: secondID, phase: .connecting, now: 20, timeout: 15)
        check(restarted != second, "Cancel and restart cannot reuse an old token")
        check(!policy.accepts(second, peripheralID: secondID, phase: .connecting, now: 100), "Old timer stays invalid after restart")
        check(policy.accepts(restarted, peripheralID: secondID, phase: .connecting, now: 100), "Restarted timer can expire normally")
    }

    private static func testRetryNeedsFailureAndConsumesAuthorization() {
        var gate = GATTRecoveryRetryGate()
        check(gate.attempts == 0, "A new recovery gate has no retry attempts")
        check(!gate.claimRetry(now: 1_000_000), "Time passing alone cannot authorize a retry")
        gate.noteFailure(now: 100)
        check(gate.attempts == 0, "Recording the first failure does not count as a retry")
        check(!gate.claimRetry(now: 129.999), "First retry waits 30 seconds")
        check(gate.claimRetry(now: 130), "Failure permits a retry at the cooldown deadline")
        check(gate.attempts == 1, "Only a successful claim increments retry attempts")
        check(!gate.claimRetry(now: 130), "Concurrent foreground checks cannot claim the same retry twice")
        check(!gate.claimRetry(now: 1_000_000), "A consumed retry needs a new failure before another attempt")
        check(gate.attempts == 1, "Rejected retry claims do not affect backoff")
    }

    private static func testPollingDoesNotPostponeRetry() {
        var gate = GATTRecoveryRetryGate()
        gate.noteFailure(now: 0)
        for second in 1..<30 {
            gate.noteFailure(now: TimeInterval(second))
            check(!gate.claimRetry(now: TimeInterval(second)), "Polling before the cooldown ends must not claim a retry")
        }
        check(gate.claimRetry(now: 30), "Repeated failure observations do not push the deadline forward")
        gate.noteFailure(now: 40)
        gate.noteFailure(now: 99)
        check(!gate.claimRetry(now: 99), "Second failure uses a 60-second cooldown")
        check(gate.claimRetry(now: 100), "Repeated observations preserve the second cooldown deadline")
    }

    private static func testRetryBackoffAndReset() {
        var gate = GATTRecoveryRetryGate()
        var now: TimeInterval = 100
        for (index, cooldown) in [30.0, 60, 120, 240, 300, 300, 300].enumerated() {
            gate.noteFailure(now: now)
            check(gate.attempts == index, "Failures preserve the number of actual attempts")
            check(!gate.claimRetry(now: now + cooldown - 0.001), "Backoff cannot end early")
            check(gate.claimRetry(now: now + cooldown), "Backoff follows 30/60/120/240/300 seconds and caps at 300")
            check(gate.attempts == index + 1, "Every authorized retry counts once")
            now += cooldown + 10
        }
        gate.noteFailure(now: now)
        gate.reset()
        check(gate.attempts == 0, "Successful connection or explicit reset clears attempt history")
        check(!gate.claimRetry(now: now + 1_000), "Reset revokes any pending retry authorization")
        gate.noteFailure(now: now + 1_000)
        check(!gate.claimRetry(now: now + 1_029), "Next failure after reset begins with a 30-second cooldown")
        check(gate.claimRetry(now: now + 1_030), "Reset does not retain the old 300-second backoff")
        check(gate.attempts == 1, "Attempt numbering restarts after reset")
        gate.reset()
        check(!gate.claimRetry(now: now + 2_000), "Reset after a consumed retry also requires a new failure")
    }
}
