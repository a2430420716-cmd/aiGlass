import Foundation

enum L10n {
    static var usesEnglish = false
    static func t(_ chinese: String, _ english: String) -> String { usesEnglish ? english : chinese }
}

@main
enum HomeVideoCaptureTests {
    static var assertions = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        assertions += 1
    }

    static func response(_ payload: [UInt8]) -> AstraA1BleProtocol.DeviceActionResponse? {
        AstraA1BleProtocol.parseActionResponse(
            AstraA1BleProtocol.buildPacket(command: "actionrsp0", payload: Data(payload))
        )
    }

    static func main() {
        testUnconfirmedStartDuringCall()
        testIncomingCallStopsAppRecording()
        testVideoStartConflictMessages()
        // Actual October 9 firmware reply: STOP_VIDEO / undocumented result 6 / recording.
        let rejected = response([3, 6, 2])!
        check(rejected.action == .stopVideo, "preserve action for undocumented rejection")
        check(rejected.rawResult == 6 && rejected.result == .failed, "unknown result is a rejection, not a dropped packet")
        check(rejected.currentStatus == .videoRecording, "rejected stop still carries device recording state")
        for code: UInt8 in [0, 1, 2, 3, 4, 5, 6, 255] {
            let value = response([3, code, 2])!
            check(value.rawResult == code, "preserve raw result \(code)")
            check((value.result == .accepted) == (code == 0), "only zero is accepted")
        }
        check(response([3, 6]) == nil, "truncated response rejected")
        check(response([255, 0, 0]) == nil, "unknown action not misclassified")

        var state = HomeVideoCaptureState()
        // Automatic completion has no STOP command/ACK. The glasses report
        // recording -> standby when their configured duration elapses.
        state.startSent(at: 100)
        check(!state.receive(.videoRecording, at: 103), "Device confirmation starts recording, not completion")
        check(!state.receive(.videoRecording, at: 403), "Five elapsed minutes alone cannot complete recording")
        check(state.hasConfirmedRecording && !state.isStopPending,
              "Elapsed time must not create a local STOP request")
        check(!state.receive(.videoRecording, at: 703), "Long recording continues until a real standby report")
        check(state.receive(.standby, at: 704), "Device automatic standby completes without STOP or END command")
        check(!state.receive(.standby, at: 705), "Repeated idle cannot duplicate automatic completion")
        state.reset()
        _ = state.receive(.videoRecording, at: 800)
        check(state.receive(.standby, at: 1100), "Hardware-button recording also completes on device standby")
        state.reset()
        state.startSent(at: 100)
        check(state.stopDelayRemaining(at: 101.486) > 1.5, "logged early stop is blocked")
        check(!state.receive(.videoRecording, at: 101.132), "start ACK is not completion")
        check(!state.receive(.videoRecording, at: 102.5), "duplicate recording report is not completion")
        check(state.stopDelayRemaining(at: 103) > 1.1, "three seconds after write is too early when device starts later")
        check(state.stopDelayRemaining(at: 104.132) == 0, "repeated reports do not restart confirmed minimum duration")
        state.stopSent()
        check(!state.receive(.videoRecording, at: 104.2) && state.isStopPending,
              "recording report keeps pending stop locked")
        state.stopRejectedOrUnconfirmed()
        check(!state.receive(rejected.currentStatus, at: 104.3, allowsCompletion: false),
              "logged rejection never marks recording done")
        check(!state.isStopPending && state.hasConfirmedRecording, "rejected stop allows retry while recording")
        state.stopSent()
        check(!state.receive(.videoRecording, at: 108), "accepted stop with recording status still waits")
        check(state.receive(.standby, at: 108.1), "standby confirms successful retry")
        check(!state.receive(.standby, at: 108.2), "duplicate standby does not repeat success")

        state.startSent(at: 200)
        _ = state.receive(.videoRecording, at: 201)
        state.stopSent()
        state.stopRejectedOrUnconfirmed()
        check(state.hasConfirmedRecording && !state.isStopPending, "timeout unlocks retry without success")
        check(!state.receive(.videoRecording, at: 207), "still-recording query cannot trigger success")
        check(state.receive(.standby, at: 210), "late standby after timeout confirms actual completion")

        state.startSent(at: 300)
        state.stopSent()
        check(!state.receive(.standby, at: 304, allowsCompletion: false), "rejected stop plus idle is not reported as success")
        check(!state.receive(.standby, at: 305), "rejected idle clears stale operation")
        state.startSent(at: 400)
        check(!state.receive(.standby, at: 400.1), "start write without recording confirmation is not a completed video")
        check(!state.receive(.videoRecording, at: 500), "hardware recording starts tracked session")
        check(state.stopDelayRemaining(at: 501) == 2, "hardware recording also has minimum duration")
        state.stopSent()
        state.reset()
        check(!state.isStopPending && !state.hasConfirmedRecording && state.startedAt == nil,
              "disconnect reset cancels prior recording state")
        check(!state.receive(.standby, at: 510), "new connection does not finish old recording")

        // October 13 trace: start write 06.978, device ACK 08.181, first stop 10.013.
        state.startSent(at: 6.978)
        _ = state.receive(.videoRecording, at: 8.181)
        _ = state.receive(.videoRecording, at: 8.224)
        check(state.stopDelayRemaining(at: 10.013) > 1.1, "field-log stop rejected locally before reaching firmware")
        check(state.stopDelayRemaining(at: 11.180) > 0, "just before three device seconds stays blocked")
        check(state.stopDelayRemaining(at: 11.181) == 0, "stop permitted after three device seconds")
        _ = state.receive(.videoRecording, at: 11.5)
        check(state.stopDelayRemaining(at: 11.5) == 0, "later periodic status does not block stop again")
        print("Home video capture: \(assertions) assertions passed")
    }

    static func testVideoStartConflictMessages() {
        typealias Status = AstraA1BleProtocol.DeviceRuntimeStatus
        check(Status.standby.videoStartConflictMessage() == nil, "Idle allows starting video")
        check(Status.unknown.videoStartConflictMessage() == nil, "An unknown status cannot identify a conflict")
        check(Status.unknown.videoStartConflictMessage(isCallActive: true) == "设备通话中，录像功能暂不可用，请稍后再试",
              "An active system call identifies the conflict without a device status report")

        let conflicts: [(Status, String)] = [
            (.photoTaking, "正在拍照"), (.videoRecording, "正在录像"),
            (.voiceRecording, "正在录音"), (.fileImporting, "正在导入文件"),
            (.aiVisionOperating, "正在识图"), (.firmwareUpgrading, "正在升级"),
            (.networkOperating, "正在进行网络操作"), (.shuttingDown, "尚未就绪")
        ]
        for (status, activity) in conflicts {
            check(status.videoStartConflictMessage() == "设备\(activity)，录像功能暂不可用，请稍后再试",
                  "Identify the reported \(status.name) conflict in the recording message")
        }

        L10n.usesEnglish = true
        defer { L10n.usesEnglish = false }
        check(Status.standby.videoStartConflictMessage(isCallActive: true) == "Recording is unavailable during a call . Please try again later",
              "Use the specified English call message")
        check(Status.fileImporting.videoStartConflictMessage() == "The device is importing files. Recording is temporarily unavailable. Please try again later.",
              "Use an English activity in the recording message")
    }

    static func testIncomingCallStopsAppRecording() {
        var state = HomeVideoCaptureState()
        check(!state.requestStopForIncomingCall(), "Incoming call with no capture sends nothing")
        _ = state.receive(.videoRecording, at: 100)
        check(!state.requestStopForIncomingCall(), "A glasses-initiated recording is outside the app capture")
        state.reset()

        state.startSent(at: 105)
        check(state.requestStopForIncomingCall(), "Ringing during START latches the stop request")
        check(!state.beginIncomingCallStopAttempt(), "Wait for recording evidence before sending STOP")
        _ = state.receive(.standby, at: 105.1)
        check(state.incomingCallStopAttempts == 0 && state.isStartPending, "An early idle report keeps the stop request")
        _ = state.receive(.videoRecording, at: 106)
        check(state.stopDelayRemaining(at: 106) > 0 && state.beginIncomingCallStopAttempt(),
              "A call can stop a confirmed capture before the manual three-second minimum")
        state.stopSent()
        check(!state.requestStopForIncomingCall() && !state.beginIncomingCallStopAttempt(),
              "Repeated CallKit updates cannot duplicate an in-flight stop")

        state.stopRejectedOrUnconfirmed()
        check(state.beginIncomingCallStopAttempt(), "A failed call-triggered stop can retry once")
        state.stopSent()
        state.stopRejectedOrUnconfirmed()
        check(!state.beginIncomingCallStopAttempt(), "Repeated failures cannot keep sending STOP")
        check(state.receive(.standby, at: 110), "Only the glasses' standby confirms recording completion")
        check(state.incomingCallStopAttempts == nil && !state.canAttemptIncomingCallStop,
              "Completion clears the call's stop request")

        state.startSent(at: 115)
        _ = state.receive(.videoRecording, at: 116)
        check(state.requestStopForIncomingCall() && state.beginIncomingCallStopAttempt(),
              "Ringing during confirmed recording can immediately send STOP")
        state.reset()
        state.startSent(at: 120)
        _ = state.receive(.videoRecording, at: 121)
        check(!state.canAttemptIncomingCallStop, "A new connection cannot inherit a prior call's stop")

        state.startSent(at: 125)
        check(state.requestStopForIncomingCall() && state.expireUnconfirmedStart(), "Rejected START can still time out")
        check(state.incomingCallStopAttempts == nil, "An expired START clears its call-triggered stop")
    }

    static func testUnconfirmedStartDuringCall() {
        var state = HomeVideoCaptureState()
        // November 3 trace: START at 17:40:14.926 received no START reply and no
        // recording status; the old UI nevertheless offered STOP at 17:40:21.799.
        state.startSent(at: 14.926)
        check(state.isStartPending && !state.hasConfirmedRecording && !state.isStopPending,
              "A queued start is pending confirmation, never an active recording")
        check(!state.receive(.unknown, at: 18.926) && state.isStartPending,
              "A status query without a valid device reply cannot confirm recording")
        check(!state.receive(.standby, at: 19) && state.isStartPending,
              "An earlier standby query cannot confirm success or prematurely discard START")
        check(state.expireUnconfirmedStart(), "Eight-second start timeout releases a silently rejected request")
        check(!state.isStartPending && !state.hasConfirmedRecording && !state.isStopPending && state.startedAt == nil,
              "Timeout restores the start button without inventing STOP or completion")
        check(!state.receive(.shuttingDown, at: 41.070), "Later unrelated device state is not capture success")
        check(!state.receive(.standby, at: 44.061), "Later standby must not complete a rejected start")

        state.startSent(at: 50)
        check(!state.receive(.voiceRecording, at: 50.1) && !state.isStartPending,
              "A busy device report clears an unconfirmed start")
        check(!state.receive(.standby, at: 51), "Busy then standby does not fabricate a recording")

        state.startSent(at: 60)
        check(!state.receive(.videoRecording, at: 67.9), "A late valid confirmation starts a real recording")
        check(!state.isStartPending && state.hasConfirmedRecording,
              "Only device recording evidence unlocks the stop action")
        check(!state.expireUnconfirmedStart() && state.hasConfirmedRecording,
              "A stale start timeout cannot clear a confirmed recording")
        check(state.receive(.standby, at: 80), "Confirmed recording still completes normally")

        state.startSent(at: 90)
        state.reset()
        check(!state.isStartPending && !state.expireUnconfirmedStart(), "Disconnect invalidates the pending request")
        check(!state.receive(.standby, at: 91), "Reconnection cannot complete the prior start request")

        state.startSent(at: 100)
        check(state.expireUnconfirmedStart(), "Unconfirmed start can expire before a very late device reply")
        check(!state.receive(.videoRecording, at: 110) && state.hasConfirmedRecording,
              "Late genuine recording evidence is still accepted without automatically resending START")
        check(state.receive(.standby, at: 120), "A late confirmed recording can complete once")
    }
}
