import Bridge
import Foundation

/// Trust a tool's backend completion, never a result count embedded in assistant text.
struct XSearchEvidence {
    private var call: String?
    private var finished = false
    private var failed = false
    private var count: Int?
    private var inconsistent = false
    private var queryMatched = false

    mutating func receive(_ update: Object, for query: XQuery) throws {
        guard let id = update["toolCallId"] as? String, !id.isEmpty else { throw Self.denied }
        let status = update["status"] as? String
        if update["sessionUpdate"] as? String == "tool_call" {
            guard let input = update["rawInput"] as? Object, input["variant"] as? String == "XSearch",
                  flag(input["backend"], is: true), update["kind"] as? String == "search",
                  status == "in_progress" || status == "pending" else { throw Self.denied }
            if call != nil { inconsistent = true }
            call = id
            return
        }
        guard update["sessionUpdate"] as? String == "tool_call_update",
              call == id, !finished, !failed else { inconsistent = true; return }
        if status == "failed" { failed = true; return }
        if status == "in_progress" || status == "pending" { return }
        guard status == "completed", let raw = update["rawOutput"] as? Object,
              raw["name"] as? String == "x_keyword_search", raw["id"] as? String == id
        else { inconsistent = true; return }
        if let error = raw["error"], !(error is NSNull) { failed = true; return }
        finished = true
        let input: Object?
        if let rawText = raw["input"] as? String, rawText.utf8.count <= 4096 {
            input = try? JSONSerialization.jsonObject(with: Data(rawText.utf8)) as? Object
        } else { input = raw["input"] as? Object }
        if let input, let actual = input["query"] as? String {
            queryMatched = actual.utf8.elementsEqual(query.text.utf8)
                && (input["mode"] as? String)?.lowercased() == "latest"
                && (input["limit"] as? String == String(XQuery.limit) || input["limit"] as? Int == XQuery.limit)
                && Set(input.keys).isSubset(of: ["query", "mode", "limit"])
        }
        // 1.0.122 normally omits this field. An absent value is never zero.
        if let n = raw["result_count"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
           n.doubleValue >= 0, n.doubleValue == Double(n.intValue) { count = n.intValue }
    }

    static let denied = Failure("X検索以外の操作を拒否しました。")

    func resolve(_ body: String, query: XQuery,
                 lookup: (XReference) throws -> XPost) -> XResult {
        if failed && !inconsistent {
            return XResult(status: .failed, posts: [], detail: "XSearch の失敗が通知されました。")
        }
        guard !inconsistent, finished else {
            return XResult(status: .unconfirmed, posts: [], detail: "同じ呼び出しの開始と正常完了を照合できません。")
        }
        guard queryMatched else {
            return XResult(status: .unconfirmed, posts: [], detail: "実行した検索条件と承認内容が一致するか確認できません。")
        }
        let candidates = XReference.parse(body)
        if count == 0 {
            guard candidates.isEmpty, !body.lowercased().contains("/status/") else {
                return XResult(status: .unconfirmed, posts: [], detail: "検索件数と回答が矛盾しています。")
            }
            return XResult(status: .empty, posts: [], detail: "検索ツールが0件と報告しました。")
        }
        var posts: [XPost] = []
        var outside = 0, unknown = 0
        for candidate in candidates {
            guard let post = try? lookup(candidate), post.url == candidate.url else { unknown += 1; continue }
            guard query.includes(post) else { outside += 1; continue }
            let summary = query.preview(post)
            guard summary.excerpt.utf8.count <= 2048 else { unknown += 1; continue }
            posts.append(summary)
        }
        let detail = candidates.isEmpty ? "照合できる投稿URLがありません。0件とは確定できません。"
            : "確認 \(posts.count) 件、条件外 \(outside) 件、照合不可 \(unknown) 件。検索全体の件数は不明です。"
        return XResult(status: posts.isEmpty ? .noVerifiedPosts : .verified, posts: posts, detail: detail)
    }
}
