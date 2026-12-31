import Bridge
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

    package init(_ paths: Paths) throws {
        try paths.prepare()
        db = try Database(paths.database)
    }

    package func respond(_ call: Call) -> Reply {
        do {
            guard Call.validID(call.thread) else { throw Failure.identity }
            return try lock.withLock {
                switch call.tool {
                case .list: return try list(call)
                case .detail:
                    let job = try target(call, keys: ["id"])
                    return try Reply(job)
                default:
                    return try db.transaction { try mutate(call) }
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

    private func mutate(_ call: Call) throws -> Reply {
        let args = call.arguments
        let isMessage = call.tool == .create || call.tool == .append
        let request = try Reply(call).text
        let key = args["key"]
        if isMessage {
            guard let key, Call.validID(key), let text = args["text"],
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !text.utf8.contains(0), text.utf8.count <= 8192 else { throw Failure.invalid }
            if let previous = try db.query("SELECT request, reply FROM receipts WHERE thread = ? AND key = ?",
                                           [call.thread, key], map: {
                                               (try $0.text(0), try $0.decode(Reply.self, 1))
                                           }).first {
                guard previous.0.utf8.elementsEqual(request.utf8) else {
                    throw Failure("同じ依頼キーが異なる内容で使用済みです。")
                }
                return previous.1
            }
        }

        var job: Job
        let receipt: String
        switch call.tool {
        case .create:
            guard args.keys.allSatisfy({ ["agent", "key", "text", "seconds"].contains($0) }),
                  args["agent"] == "mock", let text = args["text"],
                  let seconds = Int(args["seconds"] ?? "30"), (0...3600).contains(seconds)
            else { throw Failure.invalid }
            job = Job(text: text, seconds: seconds, now: Date().timeIntervalSince1970)
            receipt = "受付済み（模擬担当へ未送信）"
        case .append:
            job = try target(call, keys: ["id", "key", "text"])
            guard let text = args["text"] else { throw Failure.invalid }
            try job.append(text)
            receipt = job.status == .queued ? "送信待ち" : "模擬担当が受付済み"
        case .read:
            job = try target(call, keys: ["id"])
            guard job.status == .completed else { throw Failure("未完了です。") }
            job.unread = false
            receipt = "既読"
        case .finish:
            job = try target(call, keys: ["id"])
            guard job.status == .running else { throw Failure("作業中の模擬タスクだけを完了できます。") }
            job.complete()
            receipt = "模擬完了"
        default: throw Failure.invalid
        }

        try save(job, owner: call.thread, insert: call.tool == .create)
        let reply = try Reply(Receipt(id: job.id, receipt: receipt))
        if let key {
            try db.execute("INSERT INTO receipts VALUES (?, ?, ?, ?)",
                           [call.thread, key, request, try Reply(reply).text])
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
