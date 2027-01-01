import Bridge
import Foundation

// The prompt stays in this short-lived process. Never forward or print it,
// even on invalid input, an unavailable app, or a database failure.
enum PromptHook {
    private static func topic(_ prompt: String) -> String {
        let normalized = prompt.folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let text = normalized.filter { !$0.isWhitespace }
        let review = ["レビュー", "review", "見てほしい", "見てもら", "見直", "チェック", "リリース",
                      "懸念点", "問題点", "互換性", "大丈夫", "意見を", "助言", "査読"].contains { text.contains($0) }
        // Match X as a distinct name. "Codex でレビュー" is not an X search.
        let pattern = #"(?<![a-z0-9_])x\s*(?:を?検索|で|の(?:投稿|ポスト|反応)|から|上|search\b|\.com/)|\bsearch\s+(?:on\s+)?x\b"#
        let search = normalized.range(of: pattern, options: .regularExpression) != nil
            || ["twitter", "ポストを", "ツイート"].contains { text.contains($0) }
            || (text.contains("grok") && ["検索", "調べ", "探し"].contains { text.contains($0) })
        let implementation = ["実装", "修正して", "直して", "変更して", "implement", "修正を頼"].contains { text.contains($0) }
        if review && search && !implementation { return "both" }
        var topics = [String]()
        if review { topics.append("review") }
        if search { topics.append("search") }
        if implementation { topics.append("implementation") }
        return topics.isEmpty ? "common" : topics.joined(separator: ",")
    }

    private static func response(_ exchange: Exchange) throws -> Object {
        var data = Data()
        while let part = try FileHandle.standardInput.read(upToCount: 16_384), !part.isEmpty {
            guard data.count + part.count <= 1_048_576 else { return [:] }
            data.append(part)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? Object,
              let event = json["hook_event_name"] as? String,
              let thread = json["session_id"] as? String, Call.validID(thread),
              json["thread_id"] == nil || json["thread_id"] as? String == thread,
              json["agent_id"] == nil || json["agent_id"] is NSNull
        else { return [:] }
        let arguments: [String: String]
        switch event {
        case "UserPromptSubmit":
            guard let prompt = json["prompt"] as? String, !prompt.isEmpty else { return [:] }
            arguments = ["topic": topic(prompt)]
        case "SessionStart":
            guard let source = json["source"] as? String, ["compact", "fork", "clear"].contains(source) else { return [:] }
            arguments = ["restore": "reset"]
        default: return [:]
        }
        let call = Call(thread: thread, tool: .context, arguments: arguments)
        let reply = try exchange.send(call, to: Paths())
        guard !reply.isError, reply.text.utf8.count <= 8192 else { throw Failure.invalid }
        guard reply.text != "{}" else { return [:] }
        let context = """
        Bacchetta（全プロジェクト共通）。好みとスキル一覧は参考情報。利用者の依頼・指名を優先し、権限や承認を変更せず、担当へ自動転送しない。
        reset なら以前の共有内容を破棄。removed と replaces の旧版は無効。範囲の合う好みだけを参照。
        担当を選ぶ前に必要なら get_context で話題別に補い、使う手順だけ read_skill で読み、依頼の skill にその ref を指定。
        \(reply.text)
        """
        return ["hookSpecificOutput": ["hookEventName": event, "additionalContext": context]]
    }

    static func run() {
        let exchange = Exchange()
        guard let output = try? response(exchange),
              var data = try? JSONSerialization.data(withJSONObject: output, options: .withoutEscapingSlashes) else {
            try? FileHandle.standardOutput.write(contentsOf: Data("{}\n".utf8))
            return
        }
        data.append(10)
        do {
            try FileHandle.standardOutput.write(contentsOf: data)
            exchange.didWriteOutput()
        } catch { return }
    }
}
