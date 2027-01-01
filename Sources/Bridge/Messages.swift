import Foundation

package enum Tool: String, Codable, CaseIterable, Sendable {
    case agents = "list_agents"
    case context = "get_context"
    case skill = "read_skill"
    case create = "create_task"
    case implement = "request_implementation"
    case apply = "request_apply"
    case pair = "request_reviews"
    case search = "search_x"
    case list = "list_tasks"
    case detail = "get_task"
    case append = "append_task"
    case read = "mark_read"
    case finish = "finish_mock"

    package var sharesContext: Bool { self == .context || self == .skill }
    package static let topics = ["common", "review", "search", "implementation", "both",
                                 "review,implementation", "search,implementation", "review,search,implementation"]
}

package struct Call: Codable, Sendable {
    package let thread: String
    package let tool: Tool
    package let arguments: [String: String]

    package init(thread: String, tool: Tool, arguments: [String: String]) {
        self.thread = thread
        self.tool = tool
        self.arguments = arguments
    }

    package static func validID(_ value: String) -> Bool {
        (1...160).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || [45, 46, 58, 95].contains($0)
        }
    }
}

package struct Failure: Error, Codable, Sendable {
    package let message: String
    package init(_ message: String) { self.message = message }

    package static let permissions = Failure("保存先または通信端点が安全ではありません。所有者と権限を確認してください。")
    package static let offline = Failure("本体に接続できません。Bacchetta の起動と保存先を確認してください。")
    package static let unknown = Failure("成否不明です。自動再送せず、一覧と会話を確認してください。")
    package static let invalid = Failure("引数が不正です。対象を特定できない場合は送らず、一覧を確認してください。")
    package static let identity = Failure("呼び出し元のチャットを確認できません。")
    package static let missing = Failure("このチャットで対象を確認できません。")
    package static let storage = Failure("履歴を読み書きできません。保存先と空き容量を確認してください。")
}

package struct Reply: Codable, Sendable {
    package let text: String
    package let isError: Bool

    package init(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        text = String(decoding: try encoder.encode(value), as: UTF8.self)
        isError = false
    }

    package init(error: Failure) {
        text = error.message
        isError = true
    }
}
