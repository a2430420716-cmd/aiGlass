import Combine
import Foundation
import UIKit

/// AI 对话消息（可含 BLE 识图回传的 JPEG）。
struct AIChatItem: Identifiable, Equatable {
    enum AIVoiceSource: Equatable {
        case remoteURL(String)
        case localFile(String)
    }

    enum VoiceRecognition: Equatable {
        case recognizing
        case recognized(String)
        case failed(String)
    }

    enum Kind: Equatable {
        case timestamp(String)
        case userText(String)
        case userImage(Data)
        case userRemoteImage(url: String, text: String?)
        case aiRemoteImage(url: String, text: String?)
        case userVideo(url: String, text: String?)
        case aiVideo(url: String, text: String?)
        /// 用户语音气泡：可点播放；下方显示识别中 / 识别文案。
        case userVoice(filePath: String, durationSeconds: Int, recognition: VoiceRecognition)
        /// AI 返回语音气泡：自动播放，也可点击停止或重播；`text` 为同一回复的文案。
        case aiVoice(source: AIVoiceSource, durationSeconds: Int?, text: String?)
        case userLoading(String)
        case aiText(String)
        case error(String)
    }

    let id: UUID
    let kind: Kind
    let date: Date

    init(id: UUID = UUID(), kind: Kind, date: Date = Date()) {
        self.id = id
        self.kind = kind
        self.date = date
    }
}

@MainActor
final class AIChatSession: ObservableObject {
    static let shared = AIChatSession()

    private struct LiveImageTurn {
        let imageID: UUID
        let startedAt: Date
        let dates: ClosedRange<Date>
        let answer: String
    }

    @Published private(set) var messages: [AIChatItem] = []
    @Published private(set) var isLoadingHistory = false
    @Published private(set) var canLoadMoreHistory = false

    private var loadingMessageID: UUID?
    private var historyMessageIDs = Set<UUID>()
    private var localHistoryIDs: [Int: UUID] = [:]
    private var historyFirstSeenAt: [UUID: Date] = [:]
    private var matchableHistoryIDs = Set<UUID>()
    private var reconciledHistoryIDs = Set<UUID>()
    private var liveVoiceWindows: [UUID: (start: Date, dates: ClosedRange<Date>)] = [:]
    private var imageUploads: [UUID: Task<Void, Never>] = [:]
    private var imageUploadRevision = 0
    private var liveImageTurns: [UUID: LiveImageTurn] = [:]
    private var currentHistoryPage = 0
    private var lastHistoryPage = 1
    private var loadedToken: String?
    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "ahh:mm"
        return formatter
    }()

    private init() {}

    /// 对齐 Android AiFragment：首次进入及每次重新进入 AI Tab 都刷新第 1 页。
    func refreshHistoryOnEnter(token: String?) async {
        guard let token, !token.isEmpty else { return }
        if loadedToken != token {
            messages.removeAll()
            historyMessageIDs.removeAll()
            resetHistoryReconciliation()
            loadingMessageID = nil
            currentHistoryPage = 0
            lastHistoryPage = 1
        }
        loadedToken = token
        await loadHistoryPage(1, token: token, refresh: true)
    }

    func loadMoreHistory(token: String?) async {
        guard let token, !token.isEmpty,
              !isLoadingHistory,
              currentHistoryPage > 0,
              currentHistoryPage < lastHistoryPage else { return }
        await loadHistoryPage(currentHistoryPage + 1, token: token, refresh: false)
    }

    /// 开始识图：插时间戳 + loading。
    func beginImageRecognitionCapture() {
        appendTimestampIfNeeded()
        removeLoadingIfNeeded()
        let loading = AIChatItem(kind: .userLoading(L10n.t("正在识图，等待眼镜回传图片…", "Recognizing image, waiting for glasses…")))
        loadingMessageID = loading.id
        messages.append(loading)
    }

    func updateLoadingProgress(received: Int, total: Int) {
        guard let id = loadingMessageID,
              let index = messages.firstIndex(where: { $0.id == id }) else { return }
        let text: String
        if total > 0 {
            let percent = min(100, max(0, Int((Double(received) / Double(total) * 100).rounded())))
            text = L10n.t("正在接收图片 \(percent)%…", "Receiving image \(percent)%…")
        } else {
            text = L10n.t("正在识图，等待眼镜回传图片…", "Recognizing image, waiting for glasses…")
        }
        messages[index] = AIChatItem(id: id, kind: .userLoading(text), date: messages[index].date)
    }

    func completeImageRecognition(jpeg: Data, token: String?) {
        let imageID = replaceLoading(with: .userImage(jpeg))
        let pending = AIChatItem(kind: .aiText(L10n.t("识别中…", "Recognizing…")))
        messages.append(pending)
        guard let token, !token.isEmpty else {
            print("[image_chat] missing token")
            replaceAIMessage(id: pending.id, with: .error(L10n.t("未登录，无法识别", "Not signed in, cannot recognize")))
            return
        }

        if loadedToken == nil { loadedToken = token }
        imageUploadRevision += 1
        imageUploads[pending.id] = Task {
            await requestImageChat(
                jpeg: jpeg, token: token, imageID: imageID, pendingID: pending.id, startedAt: pending.date
            )
        }
    }

    private func requestImageChat(jpeg: Data, token: String, imageID: UUID, pendingID: UUID, startedAt: Date) async {
        defer { imageUploads[pendingID] = nil }
        guard !Task.isCancelled else { return }
        do {
            let result = try await ArkChatService.imageChat(jpeg: jpeg, token: token)
            guard !Task.isCancelled else { return }
            AIVoiceChatManager.shared.playSpeechResponse(result)
            let text = result.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if AIChatRecordFilter.isExecutionCommand(text) {
                messages.removeAll { $0.id == pendingID }
            } else if text.isEmpty {
                replaceAIMessage(id: pendingID, with: .error(L10n.t("识别结果为空", "Empty recognition result")))
            } else {
                let finishedAt = Date()
                liveImageTurns[pendingID] = LiveImageTurn(
                    imageID: imageID,
                    startedAt: startedAt,
                    dates: min(startedAt, finishedAt).addingTimeInterval(-5)...max(startedAt, finishedAt).addingTimeInterval(5),
                    answer: text
                )
                replaceAIMessage(id: pendingID, with: .aiText(text))
            }
        } catch {
            guard !Task.isCancelled else { return }
            print("[image_chat] error \(error)")
            replaceAIMessage(
                id: pendingID,
                with: .error(error.localizedDescription.isEmpty ? L10n.t("识别失败", "Recognition failed") : error.localizedDescription)
            )
        }
    }

    private func replaceAIMessage(id: UUID, with kind: AIChatItem.Kind) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else {
            messages.append(AIChatItem(kind: kind))
            return
        }
        messages[index] = AIChatItem(id: id, kind: kind, date: messages[index].date)
    }

    func failImageRecognition(_ message: String) {
        replaceLoading(with: .error(message))
    }

    /// 发出用户语音气泡，下方先显示「正在识别...」。
    @discardableResult
    func beginUserVoiceMessage(filePath: String, durationSeconds: Int) -> UUID {
        appendTimestampIfNeeded()
        let item = AIChatItem(
            kind: .userVoice(
                filePath: filePath,
                durationSeconds: max(1, durationSeconds),
                recognition: .recognizing
            )
        )
        messages.append(item)
        return item.id
    }

    func updateUserVoiceRecognition(id: UUID, recognition: AIChatItem.VoiceRecognition) {
        guard let index = messages.firstIndex(where: { $0.id == id }),
              case .userVoice(let path, let duration, _) = messages[index].kind else { return }
        messages[index] = AIChatItem(
            id: id,
            kind: .userVoice(filePath: path, durationSeconds: duration, recognition: recognition),
            date: messages[index].date
        )
    }

    /// Keep the recognized question and its reply together in the live timeline.
    /// Missing ASR stays absent; execution commands use the same filter as history.
    func appendVoiceChatResponse(_ response: ImageChatResult, requestStartedAt: Date = Date()) {
        let question = response.asr?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let answer = response.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var kinds: [AIChatItem.Kind] = []
        if !question.isEmpty, !AIChatRecordFilter.isExecutionCommand(question) {
            kinds.append(.userText(question))
        }
        if !answer.isEmpty, !AIChatRecordFilter.isExecutionCommand(answer) {
            kinds.append(.aiText(answer))
        }
        guard !kinds.isEmpty else { return }
        let receivedAt = Date()
        // Server creation precedes receipt. Restrict matching to this upload,
        // allowing a small clock difference; repeated questions stay separate.
        let window = min(requestStartedAt, receivedAt).addingTimeInterval(-5)...receivedAt.addingTimeInterval(5)
        let items = kinds.map { AIChatItem(kind: $0, date: receivedAt) }
        for item in items { liveVoiceWindows[item.id] = (requestStartedAt, window) }
        let pendingItems = unreconciledLiveMessages(items, history: messages.filter { historyMessageIDs.contains($0.id) })
        guard !pendingItems.isEmpty else { return }
        appendTimestampIfNeeded()
        messages.append(contentsOf: pendingItems)
    }

    func appendAIText(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !AIChatRecordFilter.isExecutionCommand(value) else { return }
        appendTimestampIfNeeded()
        messages.append(AIChatItem(kind: .aiText(value)))
    }

    @discardableResult
    func appendAIVoice(
        source: AIChatItem.AIVoiceSource,
        durationSeconds: Int?,
        text: String? = nil
    ) -> UUID {
        appendTimestampIfNeeded()
        let value = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = AIChatItem(
            kind: .aiVoice(
                source: source,
                durationSeconds: durationSeconds.map { max(1, $0) },
                text: (value?.isEmpty ?? true) ? nil : value
            )
        )
        messages.append(item)
        return item.id
    }

    func clear() {
        messages.removeAll()
        loadingMessageID = nil
        historyMessageIDs.removeAll()
        resetHistoryReconciliation()
        currentHistoryPage = 0
        lastHistoryPage = 1
        loadedToken = nil
        canLoadMoreHistory = false
    }

    // MARK: - Private

    private func loadHistoryPage(_ page: Int, token: String, refresh: Bool) async {
        do {
            // Wait for the local image result before displaying a history snapshot that may contain it.
            while !Task.isCancelled, loadedToken == token {
                if let upload = imageUploads.values.first {
                    await upload.value
                    continue
                }
                guard !isLoadingHistory else { return }
                isLoadingHistory = true
                defer { isLoadingHistory = false }

                let revision = imageUploadRevision
                let result = try await ArkChatService.visitLog(page: page, token: token)
                guard !Task.isCancelled, loadedToken == token else { return }
                // An upload that started during the fetch can leave a partial pair in this snapshot.
                guard revision == imageUploadRevision else { continue }
                applyHistoryPage(result, refresh: refresh)
                return
            }
        } catch {
            print("[visit_log] load failed page=\(page): \(error.localizedDescription)")
        }
    }

    private func applyHistoryPage(_ result: VisitLogPage, refresh: Bool) {
        currentHistoryPage = max(1, result.currentPage)
        lastHistoryPage = max(currentHistoryPage, result.lastPage)
        canLoadMoreHistory = result.hasMore || currentHistoryPage < lastHistoryPage

        // 接口每页为新→旧；界面按旧→新显示。
        let pageMessages = makeHistoryMessages(from: result.items.reversed())
        let replacedImageIDs = reconciledImageMessageIDs(in: result.items, messages: pageMessages)
        if refresh {
            let liveMessages = messages.filter {
                !historyMessageIDs.contains($0.id) && !replacedImageIDs.contains($0.id)
            }
            let pendingMessages = unreconciledLiveMessages(liveMessages, history: pageMessages)
            historyMessageIDs = Set(pageMessages.map(\.id))
            messages = pageMessages + pendingMessages
        } else {
            let existingIDs = Set(messages.map(\.id))
            let newMessages = usefulTimestamps(pageMessages.filter { !existingIDs.contains($0.id) })
            historyMessageIDs.formUnion(pageMessages.map(\.id))
            let remaining = replacedImageIDs.isEmpty
                ? messages
                : usefulTimestamps(messages.filter { !replacedImageIDs.contains($0.id) })
            messages = newMessages + remaining
        }
        print(
            "[visit_log] applied page=\(currentHistoryPage)/\(lastHistoryPage) "
                + "items=\(pageMessages.count) more=\(canLoadMoreHistory)"
        )
    }

    private func reconciledImageMessageIDs(in records: [VisitLogItem], messages: [AIChatItem]) -> Set<UUID> {
        guard !liveImageTurns.isEmpty else { return [] }

        let visible = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        // The image endpoint does not return record IDs. Require a complete,
        // adjacent image/reply pair within the lifetime of a single upload.
        let pairs = zip(records, records.dropFirst()).compactMap { reply, image -> (AIChatItem, AIChatItem)? in
            guard reply.type == 2, reply.contentType == 1, image.type == 1, image.contentType == 2,
                  let replyRecordID = reply.id, let imageRecordID = image.id,
                  let replyID = localHistoryIDs[replyRecordID], let imageID = localHistoryIDs[imageRecordID],
                  matchableHistoryIDs.contains(replyID), matchableHistoryIDs.contains(imageID),
                  let replyMessage = visible[replyID], let imageMessage = visible[imageID],
                  replyMessage.date >= imageMessage.date else { return nil }
            return (imageMessage, replyMessage)
        }

        var replaced = Set<UUID>()
        for (pendingID, turn) in liveImageTurns.sorted(by: { $0.value.startedAt < $1.value.startedAt }) {
            let candidates = pairs.filter { image, reply in
                !reconciledHistoryIDs.contains(image.id) && !reconciledHistoryIDs.contains(reply.id)
                    && turn.dates.contains(image.date) && turn.dates.contains(reply.date)
                    && historyFirstSeenAt[image.id].map { $0 >= turn.startedAt } == true
                    && historyFirstSeenAt[reply.id].map { $0 >= turn.startedAt } == true
                    && reply.kind == .aiText(turn.answer)
            }
            guard candidates.count == 1, let (image, reply) = candidates.first else { continue }
            reconciledHistoryIDs.insert(image.id)
            reconciledHistoryIDs.insert(reply.id)
            replaced.insert(turn.imageID)
            replaced.insert(pendingID)
            liveImageTurns[pendingID] = nil
        }
        return replaced
    }

    /// Match each new server row at most once. Text equality alone must never
    /// collapse two genuine turns or remove pending image/voice work.
    private func unreconciledLiveMessages(_ live: [AIChatItem], history: [AIChatItem]) -> [AIChatItem] {
        var available = history.filter {
            matchableHistoryIDs.contains($0.id) && !reconciledHistoryIDs.contains($0.id)
        }
        let remaining = live.filter { item in
            guard let window = liveVoiceWindows[item.id],
                  let index = available.firstIndex(where: {
                      $0.kind == item.kind && window.dates.contains($0.date)
                          && (historyFirstSeenAt[$0.id].map { $0 >= window.start } ?? false)
                  }) else { return true }
            reconciledHistoryIDs.insert(available.remove(at: index).id)
            liveVoiceWindows[item.id] = nil
            return false
        }
        return usefulTimestamps(remaining)
    }

    private func usefulTimestamps(_ items: [AIChatItem]) -> [AIChatItem] {
        var result: [AIChatItem] = []
        var timestamp: AIChatItem?
        for item in items {
            if case .timestamp = item.kind {
                timestamp = item
            } else {
                if let timestamp { result.append(timestamp) }
                timestamp = nil
                result.append(item)
            }
        }
        return result
    }

    private func resetHistoryReconciliation() {
        localHistoryIDs.removeAll()
        historyFirstSeenAt.removeAll()
        matchableHistoryIDs.removeAll()
        reconciledHistoryIDs.removeAll()
        liveVoiceWindows.removeAll()
        imageUploads.values.forEach { $0.cancel() }
        imageUploads.removeAll()
        liveImageTurns.removeAll()
    }

    private func makeHistoryMessages<S: Sequence>(from items: S) -> [AIChatItem]
    where S.Element == VisitLogItem {
        var result: [AIChatItem] = []
        var previousDate: Date?
        var seenRecordIDs = Set<Int>()
        for item in items {
            if let id = item.id, !seenRecordIDs.insert(id).inserted { continue }
            // Android 同样忽略 con_type=3（语音）。
            guard item.contentType != 3,
                  let message = makeHistoryMessage(from: item) else { continue }
            if previousDate == nil
                || message.date.timeIntervalSince(previousDate!) > 5 * 60 {
                result.append(
                    AIChatItem(
                        kind: .timestamp(historyTimeFormatter.string(from: message.date)),
                        date: message.date
                    )
                )
            }
            result.append(message)
            previousDate = message.date
        }
        return result
    }

    private func makeHistoryMessage(from item: VisitLogItem) -> AIChatItem? {
        let isUser = item.type == 1
        let text = item.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let optionalText: String? = text.isEmpty ? nil : text
        let parsedDate = parseHistoryDate(item.createTime)
        let date = parsedDate ?? Date()
        let kind: AIChatItem.Kind
        switch item.contentType {
        case 2:
            let mediaURL = historyMediaURL(primary: item.url, fallback: text)
            print(
                "[visit_log][image] build isUser=\(isUser) "
                    + "primary=\(item.url.isEmpty ? "<empty>" : item.url) "
                    + "fallback=\(text.prefix(160)) "
                    + "final=\(mediaURL.isEmpty ? "<empty>" : mediaURL)"
            )
            guard !mediaURL.isEmpty else {
                print("[visit_log][image] missing URL, skip item")
                return nil
            }
            let imageText = mediaURL == ArkChatService.normalizeMediaURL(text) ? nil : optionalText
            kind = isUser
                ? .userRemoteImage(url: mediaURL, text: imageText)
                : .aiRemoteImage(url: mediaURL, text: imageText)
        case 4:
            let mediaURL = historyMediaURL(primary: item.url, fallback: text)
            print(
                "[visit_log][video] build isUser=\(isUser) "
                    + "primary=\(item.url.isEmpty ? "<empty>" : item.url) "
                    + "final=\(mediaURL.isEmpty ? "<empty>" : mediaURL)"
            )
            guard !mediaURL.isEmpty else { return nil }
            let videoText = mediaURL == ArkChatService.normalizeMediaURL(text) ? nil : optionalText
            kind = isUser
                ? .userVideo(url: mediaURL, text: videoText)
                : .aiVideo(url: mediaURL, text: videoText)
        default:
            guard !text.isEmpty, !AIChatRecordFilter.isExecutionCommand(text) else { return nil }
            kind = isUser ? .userText(text) : .aiText(text)
        }
        let id: UUID
        if let recordID = item.id {
            id = localHistoryIDs[recordID] ?? UUID()
            localHistoryIDs[recordID] = id
            if historyFirstSeenAt[id] == nil { historyFirstSeenAt[id] = Date() }
            if parsedDate != nil { matchableHistoryIDs.insert(id) }
            else { matchableHistoryIDs.remove(id) }
        } else {
            id = UUID()
        }
        return AIChatItem(id: id, kind: kind, date: date)
    }

    private func historyMediaURL(primary: String, fallback: String) -> String {
        if !primary.isEmpty { return primary }
        let value = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = value.lowercased()
        let looksLikeMedia = lower.hasPrefix("http://")
            || lower.hasPrefix("https://")
            || lower.hasPrefix("/")
            || lower.contains(".jpg")
            || lower.contains(".jpeg")
            || lower.contains(".png")
            || lower.contains(".webp")
            || lower.contains(".heic")
            || lower.contains(".mp4")
            || lower.contains(".mov")
        return looksLikeMedia ? ArkChatService.normalizeMediaURL(value) : ""
    }

    private func parseHistoryDate(_ raw: String) -> Date? {
        for formatter in historyDateFormatters {
            if let date = formatter.date(from: raw) {
                return date
            }
        }
        if let seconds = TimeInterval(raw) {
            return Date(timeIntervalSince1970: seconds > 10_000_000_000 ? seconds / 1000 : seconds)
        }
        return nil
    }

    private var historyDateFormatters: [DateFormatter] {
        ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy/MM/dd HH:mm:ss"].map { format in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.timeZone = .current
            formatter.dateFormat = format
            return formatter
        }
    }

    private var historyTimeFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }

    private func appendTimestampIfNeeded() {
        let stamp = timeFormatter.string(from: Date())
        if let last = messages.last, case .timestamp(let value) = last.kind, value == stamp {
            return
        }
        messages.append(AIChatItem(kind: .timestamp(stamp)))
    }

    private func removeLoadingIfNeeded() {
        guard let id = loadingMessageID else { return }
        messages.removeAll { $0.id == id }
        loadingMessageID = nil
    }

    @discardableResult
    private func replaceLoading(with kind: AIChatItem.Kind) -> UUID {
        defer { loadingMessageID = nil }
        if let id = loadingMessageID,
           let index = messages.firstIndex(where: { $0.id == id }) {
            messages[index] = AIChatItem(id: id, kind: kind, date: messages[index].date)
            return id
        }
        let item = AIChatItem(kind: kind)
        messages.append(item)
        return item.id
    }
}
