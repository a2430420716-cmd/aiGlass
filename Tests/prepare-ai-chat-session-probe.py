"""Build a native session regression harness without UIKit, audio IO or HTTP IO."""
from pathlib import Path
import sys

repo = Path(__file__).resolve().parents[1]
out = Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=True)
session = (repo / 'AIGlass/AIChatSession.swift').read_text(encoding='utf-8')
# UIKit is imported but unused by this model. All production session methods stay intact.
(out / 'AIChatSession.swift').write_text(session.replace('import UIKit\n', ''), encoding='utf-8')
service = (repo / 'AIGlass/Network/ArkChatService.swift').read_text(encoding='utf-8')
models = service[:service.index('enum ArkChatService {')]
helpers = service[service.index('private extension KeyedDecodingContainer {'):]


def block(marker):
    start = service.index(marker)
    cursor = service.index('{', start) + 1
    depth = 1
    while depth:
        if service[cursor] == '{':
            depth += 1
        elif service[cursor] == '}':
            depth -= 1
        cursor += 1
    return service[start:cursor]


stubs = '''
enum L10n {
    static func t(_ chinese: String, _ english: String) -> String { chinese }
}
enum BackendRouting {
    static let rootURL = URL(string: "https://example.invalid/")!
}
@MainActor
final class AIVoiceChatManager {
    static let shared = AIVoiceChatManager()
    func playSpeechResponse(_ result: ImageChatResult) {}
}
@MainActor
enum ArkChatService {
    static var nextHistoryPage: VisitLogPage?
    static var imageReply: CheckedContinuation<ImageChatResult, Error>?
    static func imageChat(jpeg: Data, token: String) async throws -> ImageChatResult {
        try await withCheckedThrowingContinuation { imageReply = $0 }
    }
    static func visitLog(page: Int, token: String) async throws -> VisitLogPage {
        guard let nextHistoryPage else { fatalError("Configure the history fixture first") }
        return nextHistoryPage
    }
'''
stubs += block('    static func normalizeMediaURL(') + '\n'
stubs += block('    private static func percentEncodedMediaURL(') + '\n}\n'
(out / 'ChatFixtures.swift').write_text(models + stubs + helpers, encoding='utf-8')
