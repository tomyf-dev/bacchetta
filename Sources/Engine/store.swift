import Bridge
import CryptoKit
import Foundation

private struct Page: Encodable {
    let items: [Summary]
    let next: String?
}

private struct Receipt: Encodable {
    let id: String
    let receipt: String
}

package struct Entry: Identifiable, Sendable {
    package let task: Summary
    package let chat: String
    package var id: String { task.id }
}

// A single connection, protected by lock across the entire read/modify/write cycle.
// No callbacks into the menu or the transport while holding the lock.
package final class Store: @unchecked Sendable {
    private let lock = NSLock()
    private let db: Database

    private var availability: (Registration, Date, String)?
    package let home: String
    package init(_ paths: Paths) throws {
        home = paths.directory
        try paths.prepare()
        db = try Database(paths.database)
        try db.transaction {
            let interrupted = try db.query("SELECT thread, state FROM tasks WHERE json_extract(state,'$.review.attempt') IS NOT NULL") {
                (try $0.text(0), try $0.decode(Job.self, 1))
            }
            for (owner, var job) in interrupted {
                job.review?.interrupt("前回の処理が中断されました。成否不明の指示は再送しません。")
                job.status = .held
                job.unread = true
                try save(job, owner: owner)
            }
        }
    }

    package func respond(_ call: Call) -> Reply {
        do {
            guard Call.validID(call.thread) else { throw Failure.identity }
            let hasFiles = call.arguments["files"] != nil || call.arguments["diff"] != nil
            var materials = [Material]()
            var source: Registration?
            if hasFiles {
                // Read only after checking ownership and replay. Revalidate both at commit.
                if let reply = try lock.withLock({ () throws -> Reply? in
                    guard call.tool == .append || (call.tool == .create && call.arguments["agent"] == "claude"),
                          let key = call.arguments["key"], Call.validID(key) else { throw Failure.invalid }
                    if let previous = try replay(call, key) { return previous }
                    source = try registered()
                    if call.tool == .append {
                        let job = try target(call, keys: Set(call.arguments.keys).intersection(["id", "text", "key", "files", "diff"]))
                        guard let pinned = job.review?.registration, pinned.sameAccount(source), pinned.root == source?.root
                        else { throw Failure.invalid }
                    }
                    return nil
                }) { return reply }
                materials = try Material.capture(call.arguments, root: source?.root, home: home)
            }
            return try lock.withLock {
                switch call.tool {
                case .agents:
                    guard call.arguments.isEmpty else { throw Failure.invalid }
                    guard let account = try registered() else { return try Reply(["agents": [[String: String]]()]) }
                    var status = "利用可否は未確認。メニュー承認時に確認します。"
                    if let (checked, date, state) = availability, checked == account,
                       Date().timeIntervalSince(date) < 300 { status = state }
                    return try Reply(["agents": [["agent": "claude", "name": "Claude Code",
                        "model": account.model.rawValue, "effort": account.effort.isEmpty ? "非対応" : account.effort,
                        "availability": status]]])
                case .list: return try list(call)
                case .detail:
                    let job = try target(call, keys: ["id"])
                    if let review = job.review { return try Reply(ReviewReply(job, review)) }
                    return try Reply(job)
                default:
                    return try db.transaction {
                        if hasFiles, source != (try registered()) { throw Failure.invalid }
                        return try mutate(call, materials)
                    }
                }
            }
        } catch let error as Failure {
            return Reply(error: error)
        } catch {
            return Reply(error: .storage)
        }
    }

    private func list(_ call: Call) throws -> Reply {
        let cursor = call.arguments["before"]
        guard call.arguments.keys.allSatisfy({ $0 == "before" }) else { throw Failure.invalid }
        if let cursor {
            guard cursor.utf8.count == 36, UUID(uuidString: cursor) != nil else { throw Failure.invalid }
            _ = try lookup(cursor, thread: call.thread)
        }
        let batch = try db.query("""
            SELECT summary FROM tasks WHERE thread = ?
            AND (? IS NULL OR rowid < (SELECT rowid FROM tasks WHERE id = ? AND thread = ?))
            ORDER BY rowid DESC LIMIT 51
            """, [call.thread, cursor, cursor, call.thread]) { try $0.decode(Summary.self) }
        let items = Array(batch.prefix(50))
        return try Reply(Page(items: items, next: batch.count > 50 ? items.last?.id : nil))
    }

    private func lookup(_ id: String, thread: String) throws -> Job {
        guard let job = try db.query("SELECT state FROM tasks WHERE thread = ? AND id = ?", [thread, id],
                                     map: { try $0.decode(Job.self) }).first
        else { throw Failure.missing }
        return job
    }

    private func target(_ call: Call, keys: Set<String>) throws -> Job {
        guard Set(call.arguments.keys) == keys, let id = call.arguments["id"],
              id.utf8.count == 36, UUID(uuidString: id) != nil else { throw Failure.invalid }
        return try lookup(id, thread: call.thread)
    }

    private func replay(_ call: Call, _ key: String) throws -> Reply? {
        guard let previous = try db.query("SELECT request, reply FROM receipts WHERE thread = ? AND key = ?",
                                          [call.thread, key], map: {
                                              (try $0.text(0), try $0.decode(Reply.self, 1))
                                          }).first else { return nil }
        let request = try Reply(call).text
        guard previous.0.utf8.elementsEqual(request.utf8) || previous.0 == fingerprint(request) else {
            throw Failure("同じ依頼キーが異なる内容で使用済みです。")
        }
        return previous.1
    }

    // Keep replay protection without keeping a second copy of cancelled pending input.
    private func fingerprint(_ request: String) -> String {
        Data(SHA256.hash(data: Data(request.utf8))).base64EncodedString()
    }

    private func mutate(_ call: Call, _ materials: [Material]) throws -> Reply {
        let args = call.arguments
        let isMessage = call.tool == .create || call.tool == .append
        let request = try Reply(call).text
        let key = args["key"]
        if isMessage {
            guard let key, Call.validID(key), let text = args["text"],
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !text.utf8.contains(0), text.utf8.count <= 8192 else { throw Failure.invalid }
            if let previous = try replay(call, key) { return previous }
        }

        var job: Job
        let receipt: String
        switch call.tool {
        case .create where args["agent"] == "claude":
            guard args.keys.allSatisfy({ ["agent", "key", "text", "files", "diff"].contains($0) }),
                  let text = args["text"] else { throw Failure.invalid }
            guard let account = try registered() else { throw Failure("メニューで Claude Code を登録してください。") }
            job = try Job(registration: account, text: text, materials: materials)
            receipt = "未送信。メニューで内容を確認し送信してください。"
        case .create:
            guard args.keys.allSatisfy({ ["agent", "key", "text", "seconds"].contains($0) }),
                  args["agent"] == "mock", let text = args["text"],
                  let seconds = Int(args["seconds"] ?? "30"), (0...3600).contains(seconds)
            else { throw Failure.invalid }
            job = Job(text: text, seconds: seconds, now: Date().timeIntervalSince1970)
            receipt = "受付済み（模擬担当へ未送信）"
        case .append:
            let extras = Set(args.keys).intersection(["files", "diff"])
            job = try target(call, keys: extras.union(["id", "key", "text"]))
            guard extras.isEmpty || job.review != nil else { throw Failure.invalid }
            guard let text = args["text"] else { throw Failure.invalid }
            try job.append(text)
            if job.review != nil {
                try job.review?.add(text, materials)
                if job.status == .completed || job.status == .question { job.status = .approval }
                receipt = "送信待ち。メニューで追記を確認してください。"
            } else {
                receipt = job.status == .queued ? "送信待ち" : "模擬担当が受付済み"
            }
        case .read:
            job = try target(call, keys: ["id"])
            guard job.status == .completed || job.review != nil else { throw Failure("未完了です。") }
            job.unread = false
            receipt = "既読"
        case .finish:
            job = try target(call, keys: ["id"])
            guard job.review == nil, job.status == .running else { throw Failure("作業中の模擬タスクだけを完了できます。") }
            job.complete()
            receipt = "模擬完了"
        default: throw Failure.invalid
        }

        try save(job, owner: call.thread, insert: call.tool == .create)
        let reply = try Reply(Receipt(id: job.id, receipt: receipt))
        if let key {
            try db.execute("INSERT INTO receipts VALUES (?, ?, ?, ?)",
                           [call.thread, key, job.review == nil ? request : fingerprint(request), try Reply(reply).text])
        }
        return reply
    }

    private func save(_ job: Job, owner: String, insert: Bool = false) throws {
        let values = [job.wake, try Reply(Summary(job)).text, try Reply(job).text, job.id, owner]
        let query = insert
            ? "INSERT INTO tasks (wake, summary, state, id, thread) VALUES (?, ?, ?, ?, ?)"
            : "UPDATE tasks SET wake = ?, summary = ?, state = ? WHERE id = ? AND thread = ?"
        try db.execute(query, values)
    }

    package func nextWake() throws -> TimeInterval? {
        try lock.withLock {
            try db.query("SELECT wake FROM tasks WHERE wake IS NOT NULL ORDER BY wake LIMIT 1") {
                guard let date = try Double($0.text(0)), date.isFinite else { throw Failure.storage }
                return date
            }.first
        }
    }

    // Queued jobs wake immediately. A manual mock stays active until explicitly completed.
    // An overdue timer after a restart runs once, with the persisted session and messages.
    @discardableResult
    package func advance(now: TimeInterval = Date().timeIntervalSince1970) throws -> Bool {
        try lock.withLock {
            let due = try db.query("SELECT thread, state FROM tasks WHERE wake <= ? LIMIT 64", [String(now)]) {
                (try $0.text(0), try $0.decode(Job.self, 1))
            }
            if due.isEmpty { return false }
            try db.transaction {
                for (owner, var job) in due {
                    job.advance(now: now)
                    try save(job, owner: owner)
                }
            }
            return true
        }
    }

    // Local menu only. Never expose these cross-chat views through the socket.
    package func entries() throws -> [Entry] {
        try lock.withLock {
            try db.query("""
                SELECT summary, (SELECT MIN(rowid) FROM tasks t WHERE t.thread = tasks.thread)
                FROM tasks ORDER BY rowid DESC
                """) { Entry(task: try $0.decode(Summary.self), chat: try $0.text(1)) }
        }
    }

    private func registered() throws -> Registration? {
        try db.query("SELECT value FROM settings WHERE key = 'claude'") { try $0.decode(Registration.self) }.first
    }

    package func account() throws -> Registration? { try lock.withLock { try registered() } }

    func recordAvailability(_ account: Registration, _ usage: Usage?) {
        lock.withLock {
            let status: String
            if let usage {
                do {
                    try usage.requireNormal(account.model)
                    status = "通常枠を確認済み。メニュー承認時に再確認します。"
                } catch { status = (error as? Failure)?.message ?? "保留" }
            } else {
                status = "利用可否を確認できません。ログイン・設定・利用枠をメニューで確認してください。"
            }
            availability = (account, Date(), status)
        }
    }

    package func configure(_ value: Registration?) throws {
        try value?.validate()
        try lock.withLock {
            if let value {
                if let old = try registered(), !old.sameAccount(value) { throw Failure.invalid }
                try db.execute("INSERT OR REPLACE INTO settings VALUES ('claude', ?)", [try Reply(value).text])
            } else {
                try db.execute("DELETE FROM settings WHERE key = 'claude'")
            }
        }
    }

    package func job(_ id: String) throws -> Job {
        try lock.withLock {
            guard let job = try db.query("SELECT state FROM tasks WHERE id = ?", [id],
                                         map: { try $0.decode(Job.self) }).first else { throw Failure.missing }
            return job
        }
    }

    @discardableResult
    func update<T>(_ id: String, _ change: (inout Job, inout Review, Registration?) throws -> T) throws -> T {
        try lock.withLock {
            try db.transaction {
                guard let row = try db.query("SELECT thread, state FROM tasks WHERE id = ?", [id], map: {
                    (try $0.text(0), try $0.decode(Job.self, 1))
                }).first, var review = row.1.review else { throw Failure.missing }
                var job = row.1
                let value = try change(&job, &review, registered())
                job.review = review
                try save(job, owner: row.0)
                return value
            }
        }
    }

    package func local(tool: Tool, id: String, text: String? = nil) throws -> Reply {
        let owner = try lock.withLock {
            try db.query("SELECT thread FROM tasks WHERE id = ?", [id]) { try $0.text(0) }.first
        }
        guard let owner, [.detail, .append, .read, .finish].contains(tool) else { throw Failure.missing }
        var args = ["id": id]
        if let text {
            args["text"] = text
            args["key"] = "menu-" + UUID().uuidString
        }
        let reply = respond(Call(thread: owner, tool: tool, arguments: args))
        guard !reply.isError else { throw Failure(reply.text) }
        return reply
    }
}
