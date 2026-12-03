import Foundation

@main
@MainActor
enum AIChatSessionTests {
    private static var assertions = 0
    private static let session = AIChatSession.shared

    private static func check(_ condition: Bool, _ message: String) {
        assertions += 1
        precondition(condition, message)
    }

    private static func response(_ json: String) throws -> ImageChatResult {
        try JSONDecoder().decode(ImageChatResult.self, from: Data(json.utf8))
    }

    private static var textRows: [String] {
        session.messages.compactMap { item in
            switch item.kind {
            case .userText(let text): return "user:\(text)"
            case .aiText(let text): return "ai:\(text)"
            default: return nil
            }
        }
    }

    static func main() async throws {
        // Actual November 28 response shape: input_text is the user's question.
        let weather = try response(#"{"command_type":0,"speech_type":1,"input_text":"今天上海的天气怎么样","text":"今天上海为多云天气，气温约9°C到16°C。"}"#)
        session.clear()
        session.appendVoiceChatResponse(weather)
        check(textRows == ["user:今天上海的天气怎么样", "ai:今天上海为多云天气，气温约9°C到16°C。"],
              "A successful live turn must show the recognized question before the AI reply")
        check(session.messages.count == 3, "One turn has one timestamp and two text bubbles")

        session.appendVoiceChatResponse(weather)
        check(textRows.count == 4, "Two genuine repeated questions must remain two turns")

        session.clear()
        session.appendVoiceChatResponse(try response(#"{"input_text":"Bye. Bye.","text":"再见。祝你后续一切顺利。"}"#))
        check(textRows == ["user:Bye. Bye.", "ai:再见。祝你后续一切顺利。"],
              "Ordinary English conversation is not a device command")

        session.clear()
        session.appendVoiceChatResponse(try response(#"{"input_text":"开始拍照","text":"开始拍照"}"#))
        session.appendVoiceChatResponse(try response(#"{"input_text":"Hi MOCO, volume down!","text":""}"#))
        check(session.messages.isEmpty, "Execution commands must create neither bubbles nor orphan timestamps")
        session.appendVoiceChatResponse(try response(#"{"input_text":"怎么开始拍照","text":"请按拍照键。"}"#))
        check(textRows == ["user:怎么开始拍照", "ai:请按拍照键。"],
              "A normal question mentioning a command must remain visible")

        session.clear()
        session.appendVoiceChatResponse(try response(#"{"input_text":"开始录像","text":"设备已开始录像。"}"#))
        check(textRows == ["ai:设备已开始录像。"], "Filter commands without deleting a normal AI answer")

        session.clear()
        session.appendVoiceChatResponse(try response(#"{"text":"只有回复"}"#))
        check(textRows == ["ai:只有回复"], "Missing recognition must not invent a user question")
        session.clear()
        session.appendVoiceChatResponse(try response(#"{"input_text":"  用户提问  ","text":"  "}"#))
        check(textRows == ["user:用户提问"], "Keep the recognized question even when the answer is empty")
        session.clear()
        session.appendVoiceChatResponse(try response(#"{"input_text":null,"asr_text":"备用识别字段","text":"回答"}"#))
        check(textRows == ["user:备用识别字段", "ai:回答"], "Existing ASR aliases remain supported")
        session.clear()
        session.appendVoiceChatResponse(try response(#"{"input_text":"  ","text":"\n"}"#))
        check(session.messages.isEmpty, "Empty responses leave no empty rows")

        // Historical user text was already present in getVisitLog. Keep its role mapping.
        ArkChatService.nextHistoryPage = try JSONDecoder().decode(VisitLogPage.self, from: Data(#"{"current_page":1,"last_page":1,"data":[{"type":2,"con_type":1,"content":"上海多云","create_time":"2026-11-28 11:06:27"},{"type":1,"con_type":1,"content":"今天上海的天气怎么样","create_time":"2026-11-28 11:06:20"},{"type":1,"con_type":1,"content":"开始拍照","create_time":"2026-11-28 11:04:05"}]}"#.utf8))
        await session.refreshHistoryOnEnter(token: "local-fixture-only")
        check(textRows == ["user:今天上海的天气怎么样", "ai:上海多云"],
              "History keeps user/AI roles, chronological order and command filtering")
        try await testHistoryReconciliation()
        try await testImageHistoryReconciliation()
        print("AI chat session: \(assertions) assertions passed")
    }

    private static func setHistory(_ rows: [[String: Any]], page: Int = 1, lastPage: Int = 1) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "current_page": page, "last_page": lastPage, "data": rows
        ])
        ArkChatService.nextHistoryPage = try JSONDecoder().decode(VisitLogPage.self, from: data)
    }

    private static func row(_ id: Int, type: Int, text: String, date: Date) -> [String: Any] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return ["id": id, "type": type, "con_type": 1,
                "content": text, "create_time": formatter.string(from: date)]
    }

    private static var imageCount: Int {
        session.messages.filter { item in
            switch item.kind {
            case .userImage, .userRemoteImage: return true
            default: return false
            }
        }.count
    }

    private static func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<1000 {
            if condition() { return }
            await Task.yield()
        }
        preconditionFailure("The fixture did not reach the expected state")
    }

    private static func testImageHistoryReconciliation() async throws {
        let token = "local-image-fixture-only"
        let answer = "这是一个杯子。"
        let reply = try response(#"{"text":"这是一个杯子。"}"#)

        func startImage() {
            session.beginImageRecognitionCapture()
            session.completeImageRecognition(jpeg: Data([0xff, 0xd8, 0xff, 0xd9]), token: token)
        }

        func historyPair(imageID: Int, at date: Date) -> [[String: Any]] {
            var image = row(imageID, type: 1, text: "", date: date)
            image["con_type"] = 2
            image["url"] = "https://example.invalid/\(imageID).jpg"
            return [row(imageID + 1, type: 2, text: answer, date: date), image]
        }

        func finishImage() {
            let continuation = ArkChatService.imageReply
            ArkChatService.imageReply = nil
            continuation?.resume(returning: reply)
        }

        session.clear()
        try setHistory([])
        await session.refreshHistoryOnEnter(token: token)
        startImage()
        await waitUntil { ArkChatService.imageReply != nil }
        let firstPair = historyPair(imageID: 7217, at: Date())
        try setHistory(firstPair)
        var refreshStarted = false
        let historyRefresh = Task {
            refreshStarted = true
            await session.refreshHistoryOnEnter(token: token)
        }
        await waitUntil { refreshStarted }
        check(imageCount == 1 && !textRows.contains("ai:\(answer)"),
              "History ready during the upload must keep just the local image and pending reply")
        finishImage()
        await historyRefresh.value
        check(imageCount == 1 && textRows == ["ai:\(answer)"],
              "A history refresh overlapping the upload must display one image and one answer")

        startImage()
        await waitUntil { ArkChatService.imageReply != nil }
        let secondPair = historyPair(imageID: 7219, at: Date())
        finishImage()
        await waitUntil { textRows == ["ai:\(answer)", "ai:\(answer)"] }
        await session.refreshHistoryOnEnter(token: token)
        check(imageCount == 2 && textRows == ["ai:\(answer)", "ai:\(answer)"],
              "Old history IDs must not consume a second image that gets the same answer")
        try setHistory(secondPair + firstPair)
        await session.refreshHistoryOnEnter(token: token)
        check(imageCount == 2 && textRows == ["ai:\(answer)", "ai:\(answer)"],
              "Each of two genuine captures must reconcile with its own history pair")
        check(session.messages.filter { if case .userRemoteImage = $0.kind { return true }; return false }.count == 2,
              "Local images must be replaced when both server pairs are available")
    }

    private static func testHistoryReconciliation() async throws {
        let token = "local-merge-fixture-only"
        let question = "今天上海天气怎么样?"
        let answer = "2026年11月28日，上海天气晴朗，气温约8°C至16°C，空气质量良好。"
        let reply = try response(String(data: JSONSerialization.data(withJSONObject: [
            "input_text": question, "text": answer
        ]), encoding: .utf8)!)
        let firstStart = Date().addingTimeInterval(-40)
        let secondStart = Date().addingTimeInterval(-20)
        let firstRows = [
            row(5137, type: 2, text: answer, date: firstStart.addingTimeInterval(10)),
            row(5136, type: 1, text: question, date: firstStart.addingTimeInterval(4))
        ]
        let secondRows = [
            row(5140, type: 2, text: answer, date: secondStart.addingTimeInterval(10)),
            row(5139, type: 1, text: question, date: secondStart.addingTimeInterval(4))
        ]

        session.clear()
        try setHistory([])
        await session.refreshHistoryOnEnter(token: token)
        session.appendVoiceChatResponse(reply, requestStartedAt: firstStart)
        try setHistory(firstRows)
        await session.refreshHistoryOnEnter(token: token)
        check(textRows == ["user:\(question)", "ai:\(answer)"],
              "Refreshing a recorded live turn must not append its answer again")
        check(session.messages.count == 3, "Reconciled live timestamps must not remain as empty rows")
        let ids = session.messages.filter { if case .timestamp = $0.kind { return false }; return true }.map(\.id)
        await session.refreshHistoryOnEnter(token: token)
        let refreshedIDs = session.messages.filter { if case .timestamp = $0.kind { return false }; return true }.map(\.id)
        check(ids == refreshedIDs && textRows.count == 2, "Server record IDs stay stable across refreshes")

        // Same words may be spoken twice. Only the first has reached history yet.
        session.appendVoiceChatResponse(reply, requestStartedAt: secondStart)
        check(textRows.count == 4, "An older matching row must not consume a genuinely new turn")
        await session.refreshHistoryOnEnter(token: token)
        check(textRows.count == 4, "Repeated refresh cannot reuse a previously reconciled server record")
        try setHistory(secondRows + firstRows)
        await session.refreshHistoryOnEnter(token: token)
        check(textRows == ["user:\(question)", "ai:\(answer)", "user:\(question)", "ai:\(answer)"],
              "Two equal questions with distinct record IDs must stay two turns")

        // History can return while the upload's response is still travelling.
        session.clear()
        try setHistory(firstRows)
        await session.refreshHistoryOnEnter(token: token)
        session.appendVoiceChatResponse(reply, requestStartedAt: firstStart)
        check(textRows.count == 2, "A late live response already present in history must not append again")

        // A text-only live reply reproduces the old build-188 display path.
        session.clear()
        try setHistory([])
        await session.refreshHistoryOnEnter(token: token)
        session.appendVoiceChatResponse(try response(String(data: JSONSerialization.data(withJSONObject: [
            "text": answer
        ]), encoding: .utf8)!), requestStartedAt: firstStart)
        session.beginImageRecognitionCapture()
        try setHistory(firstRows)
        await session.refreshHistoryOnEnter(token: token)
        check(textRows == ["user:\(question)", "ai:\(answer)"],
              "Historical question and live answer reconcile without duplicating the AI bubble")
        check(session.messages.contains { if case .userLoading = $0.kind { return true }; return false },
              "Refreshing history must preserve an in-flight image recognition")

        // Matching words outside the current upload window belong to an older turn.
        session.clear()
        try setHistory(firstRows)
        await session.refreshHistoryOnEnter(token: token)
        session.appendVoiceChatResponse(reply, requestStartedAt: Date())
        check(textRows.count == 4, "Text equality alone cannot remove a later genuine repetition")

        session.clear()
        try setHistory([
            row(7002, type: 2, text: answer, date: Date()),
            row(7001, type: 1, text: question, date: Date())
        ])
        await session.refreshHistoryOnEnter(token: token)
        session.appendVoiceChatResponse(reply, requestStartedAt: Date())
        check(textRows.count == 4, "A row already seen before this upload cannot consume an immediate repetition")

        session.clear()
        try setHistory(secondRows, lastPage: 2)
        await session.refreshHistoryOnEnter(token: token)
        try setHistory(secondRows + firstRows, page: 2, lastPage: 2)
        await session.loadMoreHistory(token: token)
        check(textRows.count == 4, "Overlapping history pages must not repeat the same server IDs")

        session.clear()
        try setHistory([firstRows[0], firstRows[0], firstRows[1]])
        await session.refreshHistoryOnEnter(token: token)
        check(textRows.count == 2, "A repeated server ID within a page remains one message")

        session.clear()
        var invalidDate = firstRows[0]
        invalidDate["create_time"] = "not-a-date"
        try setHistory([invalidDate])
        await session.refreshHistoryOnEnter(token: token)
        session.appendVoiceChatResponse(try response(String(data: JSONSerialization.data(withJSONObject: [
            "text": answer
        ]), encoding: .utf8)!), requestStartedAt: firstStart)
        check(textRows.count == 2, "Malformed server dates cannot authorize removing a live reply")

        session.clear()
        try setHistory(firstRows)
        await session.refreshHistoryOnEnter(token: "another-fixture-account")
        session.appendVoiceChatResponse(reply, requestStartedAt: firstStart)
        check(textRows.count == 2, "Clearing or switching accounts clears old reconciliation claims")
    }
}
