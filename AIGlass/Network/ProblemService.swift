import Foundation

struct ProblemItem: Decodable, Identifiable, Equatable {
    let id: Int
    let title: String
    let content: String
    let isEn: Int

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case content
        case isEn = "is_en"
    }
}

struct ProblemClassItem: Identifiable, Equatable {
    let id: Int
    let className: String?
    let enClassName: String?

    // These IDs match the Android feedback API defaults.
    static let defaults: [Self] = [
        .init(id: 1, className: "设备硬件", enClassName: "Hardware"),
        .init(id: 2, className: "连接", enClassName: "Connectivity"),
        .init(id: 3, className: "音频", enClassName: "Audio"),
        .init(id: 4, className: "AI语音", enClassName: "AI voice"),
        .init(id: 5, className: "多媒体和分享", enClassName: "Media & sharing"),
        .init(id: 6, className: "其他", enClassName: "Other")
    ]

    var localizedName: String {
        let fallback = Self.defaults.first { $0.id == id }
        if L10n.usesEnglish {
            return enClassName ?? fallback?.enClassName ?? className ?? ""
        }
        return className ?? fallback?.className ?? enClassName ?? ""
    }
}

extension ProblemClassItem: Decodable {
    private enum CodingKeys: String, CodingKey {
        case id, name, title, content
        case classID = "class_id"
        case problemClassID = "problem_class_id"
        case className = "class_name"
        case enClassName = "en_class_name"
        case problemClass = "problem_class"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = [CodingKeys.id, .classID, .problemClassID].lazy.compactMap { key -> Int? in
            if let value = try? container.decode(Int.self, forKey: key), value > 0 { return value }
            if let text = try? container.decode(String.self, forKey: key),
               let value = Int(text), value > 0 { return value }
            return nil
        }.first ?? 0

        func firstName(_ keys: [CodingKeys]) -> String? {
            keys.lazy.compactMap { key in
                (try? container.decode(String.self, forKey: key))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }.first { !$0.isEmpty }
        }

        className = firstName([.className, .name, .title, .problemClass, .content])
        enClassName = firstName([.enClassName])
    }
}

private struct ProblemListPage: Decodable {
    let data: [ProblemItem]
}

private struct ProblemClassPage: Decodable {
    let data: [ProblemClassItem]
}

enum ProblemService {
    static func fetchProblemList(token: String) async throws -> [ProblemItem] {
        let data = try await APIClient.postRaw(
            path: "problem/get_problem_list",
            body: [:],
            authorization: token
        )

        if let raw = String(data: data, encoding: .utf8) {
            print("[get_problem_list] \(raw)")
        } else {
            print("[get_problem_list] <non-utf8 response>")
        }

        let decoder = JSONDecoder()
        guard let status = try? decoder.decode(APIStatus.self, from: data) else {
            throw APIError.decoding
        }
        guard status.code == 0 else {
            throw APIError.server(
                message: status.msg?.isEmpty == false ? status.msg! : L10n.t("请求失败", "Request failed"),
                code: status.code
            )
        }

        guard let response = try? decoder.decode(APIResponse<ProblemListPage>.self, from: data),
              let page = response.result else {
            throw APIError.decoding
        }
        return page.data
    }

    static func fetchProblemClass(token: String) async throws -> [ProblemClassItem] {
        let data = try await APIClient.postRaw(
            path: "problem/get_problem_class",
            body: [:],
            authorization: token
        )

        if let raw = String(data: data, encoding: .utf8) {
            print("[get_problem_class] \(raw)")
        } else {
            print("[get_problem_class] <non-utf8 response>")
        }

        let decoder = JSONDecoder()
        guard let status = try? decoder.decode(APIStatus.self, from: data) else {
            throw APIError.decoding
        }
        guard status.code == 0 else {
            throw APIError.server(
                message: status.msg?.isEmpty == false ? status.msg! : L10n.t("请求失败", "Request failed"),
                code: status.code
            )
        }

        let list = (try? decoder.decode(APIResponse<[ProblemClassItem]>.self, from: data))?.result
        let page = list == nil ? (try? decoder.decode(APIResponse<ProblemClassPage>.self, from: data))?.result : nil
        guard let items = list ?? page?.data else { throw APIError.decoding }

        var seenIDs = Set<Int>()
        return items.filter { $0.id > 0 && !$0.localizedName.isEmpty && seenIDs.insert($0.id).inserted }
    }

    static func submitProblem(
        classID: Int?,
        content: String,
        information: String,
        files: [String],
        token: String
    ) async throws {
        var body: [String: Any] = [
            "content": content,
            "information": information,
            "files": files
        ]
        if let classID { body["class_id"] = classID }

        let data = try await APIClient.postRaw(
            path: "problem/sub_problem",
            body: body,
            authorization: token
        )

        if let raw = String(data: data, encoding: .utf8) {
            print("[sub_problem] \(raw)")
        } else {
            print("[sub_problem] <non-utf8 response>")
        }

        let decoder = JSONDecoder()
        guard let status = try? decoder.decode(APIStatus.self, from: data) else {
            throw APIError.decoding
        }
        guard status.code == 0 else {
            throw APIError.server(
                message: status.msg?.isEmpty == false ? status.msg! : L10n.t("提交失败", "Submit failed"),
                code: status.code
            )
        }
    }
}
