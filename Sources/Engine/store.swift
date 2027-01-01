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

private struct PairReceipt: Encodable {
    struct Task: Encodable {
        let agent: Reviewer
        let id: String
    }
    let tasks: [Task]
    let receipt = "同じ資料で2件を受け付けました。未送信です。メニューで担当ごとに確認してください。"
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
    private let sharing = NSCondition()
    private var awaitingOutput = Set<String>()
    private let db: Database

    private var availability: [Reviewer: (Registration, Date, String)] = [:]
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
                let wasTesting = job.review?.latestWork?.testState == .running
                job.review?.interrupt("前回の処理が中断されました。成否不明の指示は再送しません。")
                job.status = wasTesting ? .completed : .held
                job.unread = true
                try save(job, owner: owner)
            }
        }
    }

    private var library: Library { Library(db: db) }

    package func libraryItems() throws -> [LibraryItem] {
        try lock.withLock { try library.items() }
    }

    package func save(_ content: Content, replacing item: LibraryItem? = nil) throws {
        try lock.withLock { try db.transaction { try library.save(content, replacing: item) } }
    }

    package func delete(_ item: LibraryItem) throws {
        try lock.withLock { try db.transaction { try library.delete(item) } }
    }

    // Only serialize deliveries to the same chat. A stalled hook must not tie
    // up another chat, the store lock or a SQLite transaction.
    package func share(_ call: Call, deliver: (Reply) throws -> Void) throws {
        guard Call.validID(call.thread), call.tool.sharesContext else {
            try deliver(Reply(error: .invalid))
            return
        }
        sharing.lock()
        while awaitingOutput.contains(call.thread) { sharing.wait() }
        awaitingOutput.insert(call.thread)
        sharing.unlock()
        defer {
            sharing.lock()
            awaitingOutput.remove(call.thread)
            sharing.broadcast()
            sharing.unlock()
        }
        let offer: Library.Offer
        do {
            offer = try lock.withLock {
                try db.transaction {
                    try call.tool == .context ? library.context(call) : library.open(call)
                }
            }
        } catch {
            try deliver(Reply(error: error as? Failure ?? .storage))
            return
        }
        try deliver(offer.reply)
        try lock.withLock { try db.transaction(offer.confirm) }
    }

    package func respond(_ call: Call) -> Reply {
        do {
            guard Call.validID(call.thread) else { throw Failure.identity }
            if call.tool.sharesContext {
                var reply = Reply(error: .unknown)
                try share(call) { reply = $0 }
                return reply
            }
            let hasFiles = call.tool == .implement || call.arguments["files"] != nil || call.arguments["diff"] != nil
            var materials = [Material]()
            var order: WorkOrder?
            var sources = [Registration]()
            if hasFiles {
                // Freeze one copy outside the lock, then recheck both registrations at commit.
                if let reply = try lock.withLock({ () throws -> Reply? in
                    guard let key = call.arguments["key"], Call.validID(key) else { throw Failure.invalid }
                    if let previous = try replay(call, key) { return previous }
                    sources = try recipients(call)
                    guard let root = sources.first?.root, sources.allSatisfy({ $0.root == root }) else {
                        throw Failure("指定資料を渡す担当に同じ資料フォルダを設定してください。")
                    }
                    return nil
                }) { return reply }
                if call.tool == .implement, let root = sources.first?.root {
                    (order, materials) = try WorkOrder.capture(call.arguments, root: root, home: home)
                } else {
                    materials = try Material.capture(call.arguments, root: sources.first?.root, home: home)
                }
            }
            return try lock.withLock {
                switch call.tool {
                case .agents:
                    guard call.arguments.isEmpty else { throw Failure.invalid }
                    let agents = try Reviewer.allCases.compactMap { reviewer -> [String: String]? in
                        guard let account = try registered(reviewer) else { return nil }
                        var status = "利用可否は未確認。メニュー承認時に確認します。"
                        if let (checked, date, state) = availability[reviewer], checked == account,
                           Date().timeIntervalSince(date) < 300 { status = state }
                        return ["agent": reviewer.rawValue, "name": reviewer.title,
                                "model": account.model.rawValue, "effort": account.effort.isEmpty ? "非対応" : account.effort,
                                "availability": status]
                    }
                    return try Reply(["agents": agents])
                case .list: return try list(call)
                case .detail:
                    var job = try target(call, keys: ["id"])
                    if let review = job.review { return try Reply(ReviewReply(job, review)) }
                    job.readVersion = job.currentReadVersion
                    return try Reply(job)
                default:
                    return try db.transaction {
                        if hasFiles {
                            if let key = call.arguments["key"], let prior = try replay(call, key) { return prior }
                            guard sources == (try recipients(call)) else { throw Failure.invalid }
                        }
                        return try mutate(call, materials, order: order)
                    }
                }
            }
        } catch let error as Failure {
            return Reply(error: error)
        } catch {
            return Reply(error: .storage)
        }
    }

    private func recipients(_ call: Call) throws -> [Registration] {
        let args = call.arguments
        let reviewers: [Reviewer]
        switch call.tool {
        case .search:
            guard Set(args.keys).subtracting(["skill"]) == ["key", "query"] else { throw Failure.invalid }
            reviewers = [.grok]
        case .pair:
            guard args.keys.allSatisfy({ ["key", "text", "files", "diff", "agents", "skill"].contains($0) }) else { throw Failure.invalid }
            switch args["agents"] ?? "claude,agy" {
            case "claude,agy": reviewers = [.claude, .agy]
            case "claude,codex": reviewers = [.claude, .codex]
            case "agy,codex": reviewers = [.agy, .codex]
            default: throw Failure.invalid
            }
        case .implement:
            guard args.keys.allSatisfy({ ["agent", "key", "text", "criteria", "targets", "files", "test", "skill"].contains($0) }),
                  let reviewer = Reviewer(rawValue: args["agent"] ?? ""), reviewer != .grok
            else { throw Failure.invalid }
            reviewers = [reviewer]
        case .create:
            guard args.keys.allSatisfy({ ["agent", "key", "text", "files", "diff", "skill"].contains($0) }),
                  let reviewer = Reviewer(rawValue: args["agent"] ?? ""), reviewer != .grok else { throw Failure.invalid }
            reviewers = [reviewer]
        case .append:
            let extras = Set(args.keys).intersection(["files", "diff", "skill"])
            let job = try target(call, keys: extras.union(["id", "key", "text"]))
            guard job.review?.order == nil, let pinned = job.review?.registration, pinned.reviewer != .grok,
                  let current = try registered(pinned.reviewer), pinned.sameAccount(current), pinned.root == current.root
            else { throw Failure.invalid }
            return [current]
        default: throw Failure.invalid
        }
        return try reviewers.map { reviewer in
            guard let account = try registered(reviewer) else {
                throw Failure("メニューで \(reviewer.title) を登録してください。")
            }
            return account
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

    private func mutate(_ call: Call, _ materials: [Material], order: WorkOrder?) throws -> Reply {
        let args = call.arguments
        let isMessage = [.create, .pair, .search, .implement, .append].contains(call.tool)
        let request = try Reply(call).text
        let key = args["key"]
        if isMessage {
            guard let key, Call.validID(key), let text = args[call.tool == .search ? "query" : "text"],
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !text.utf8.contains(0), text.utf8.count <= 8192 else { throw Failure.invalid }
            if let previous = try replay(call, key) { return previous }
            try Material.validateText(text)
        }

        var job: Job
        let receipt: String
        switch call.tool {
        case .pair:
            guard let key, let text = args["text"] else { throw Failure.invalid }
            let accounts = try recipients(call)
            var jobs = try accounts.map { try Job(registration: $0, text: text, materials: materials) }
            let skill = try library.selected(call, number: 1)
            let ids = jobs.map(\.id)
            for i in jobs.indices {
                jobs[i].record(skill)
                jobs[i].review?.peerID = ids[1 - i]
                try save(jobs[i], owner: call.thread, insert: true)
            }
            let reply = try Reply(PairReceipt(tasks: zip(accounts, ids).map { .init(agent: $0.reviewer, id: $1) }))
            try db.execute("INSERT INTO receipts VALUES (?, ?, ?, ?)",
                           [call.thread, key, fingerprint(request), try Reply(reply).text])
            return reply
        case .search:
            guard let query = args["query"], let account = try recipients(call).first, materials.isEmpty
            else { throw Failure.invalid }
            job = try Job(registration: account, text: query, materials: [])
            receipt = "未送信。メニューで検索条件と通常枠の使用を確認してください。"
        case .implement:
            guard let order, let text = args["text"], let account = try recipients(call).first else { throw Failure.invalid }
            job = try Job(registration: account, text: text, materials: materials, order: order)
            receipt = "未送信。メニューで実装依頼と変更範囲を確認してください。元への反映は別途確認が必要です。"
        case .apply:
            guard let key, Call.validID(key) else { throw Failure.invalid }
            if let previous = try replay(call, key) { return previous }
            job = try target(call, keys: ["id", "revision", "key"])
            guard job.status == .completed, var review = job.review, review.readyToApply,
                  let i = review.turns.indices.last, let result = review.turns[i].work,
                  result.revision.uuidString == args["revision"],
                  let account = try registered(review.registration.reviewer),
                  review.registration.sameAccount(account), review.registration.root == account.root
            else { throw Failure("この版を反映できません。元のチャットで最新の差分と登録を確認してください。") }
            review.turns[i].work?.requested = true
            job.review = review
            job.unread = true
            receipt = "元のファイルには未反映です。メニューで対象と差分を確認して確定してください。"
        case .create where args["agent"] != "mock":
            guard let text = args["text"], let account = try recipients(call).first else { throw Failure.invalid }
            job = try Job(registration: account, text: text, materials: materials)
            receipt = "未送信。メニューで内容を確認し送信してください。"
        case .create:
            guard args.keys.allSatisfy({ ["agent", "key", "text", "seconds", "skill"].contains($0) }),
                  args["agent"] == "mock", let text = args["text"],
                  let seconds = Int(args["seconds"] ?? "30"), (0...3600).contains(seconds)
            else { throw Failure.invalid }
            job = Job(text: text, seconds: seconds, now: Date().timeIntervalSince1970)
            receipt = "受付済み（模擬担当へ未送信）"
        case .append:
            let extras = Set(args.keys).intersection(["files", "diff", "skill"])
            job = try target(call, keys: extras.union(["id", "key", "text"]))
            guard extras.subtracting(["skill"]).isEmpty || job.review != nil else { throw Failure.invalid }
            guard let text = args["text"] else { throw Failure.invalid }
            if let review = job.review {
                let original = review.registration
                guard let current = try registered(original.reviewer), original.sameAccount(current),
                      review.order == nil || current.root == original.root,
                      job.sessionID == nil || review.sessionConfirmed || review.active else {
                    throw Failure("元の登録または会話を確認できないため追記できません。新たに依頼してください。")
                }
            }
            if let review = job.review, review.order != nil {
                guard extras.subtracting(["skill"]).isEmpty, review.latestWork?.testState != .running else { throw Failure.invalid }
                job.review?.clearRequest()
            }
            try job.append(text)
            if job.review != nil {
                try job.review?.add(text, materials)
                if job.status == .completed || job.status == .question { job.status = .approval }
                receipt = "送信待ち。メニューで追記を確認してください。"
            } else {
                receipt = job.status == .queued ? "送信待ち" : "模擬担当が受付済み"
            }
        case .read:
            job = try target(call, keys: ["id", "readVersion"])
            guard args["readVersion"] == job.currentReadVersion else {
                throw Failure("新しい結果があります。最新の内容を確認してから既読にしてください。")
            }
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

        if isMessage { job.record(try library.selected(call, number: job.messages.count)) }
        try save(job, owner: call.thread, insert: [.create, .search, .implement].contains(call.tool))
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

    private func registered(_ reviewer: Reviewer) throws -> Registration? {
        let account = try db.query("SELECT value FROM settings WHERE key = ?", [reviewer.rawValue]) {
            try $0.decode(Registration.self)
        }.first
        if let account, account.reviewer != reviewer { throw Failure.storage }
        return account
    }

    package func account(_ reviewer: Reviewer = .claude) throws -> Registration? {
        try lock.withLock { try registered(reviewer) }
    }

    func recordAvailability(_ account: Registration, _ usage: Usage?) {
        lock.withLock {
            let status: String
            if let usage {
                do {
                    try usage.requireNormal(account.model)
                    status = account.reviewer == .grok ? "週次枠あり。自動チャージの手動確認が必要です。" : "通常枠を確認済み。メニュー承認時に再確認します。"
                } catch { status = (error as? Failure)?.message ?? "保留" }
            } else {
                status = "利用可否を確認できません。ログイン・設定・利用枠をメニューで確認してください。"
            }
            availability[account.reviewer] = (account, Date(), status)
        }
    }

    package func configure(_ value: Registration?, for reviewer: Reviewer = .claude) throws {
        try value?.validate()
        try lock.withLock {
            let old = try registered(reviewer)
            if let value {
                guard value.reviewer == reviewer, old?.sameAccount(value) != false else { throw Failure.invalid }
                for other in Reviewer.allCases where other != reviewer {
                    guard try registered(other)?.id != value.id else { throw Failure.invalid }
                }
                try db.execute("INSERT OR REPLACE INTO settings VALUES (?, ?)", [reviewer.rawValue, try Reply(value).text])
            } else {
                try db.execute("DELETE FROM settings WHERE key = ?", [reviewer.rawValue])
            }
            availability[reviewer] = nil
        }
    }

    package func job(_ id: String) throws -> Job {
        try withJob(id) { $0 }
    }

    func withJob<T>(_ id: String, _ read: (Job) throws -> T) throws -> T {
        try lock.withLock {
            guard let job = try db.query("SELECT state FROM tasks WHERE id = ?", [id],
                                         map: { try $0.decode(Job.self) }).first else { throw Failure.missing }
            return try read(job)
        }
    }

    @discardableResult
    func update<T>(_ id: String, validating pending: UUID? = nil, _ change: (inout Job, inout Review, Registration?) throws -> T) throws -> T {
        try lock.withLock { try updateLocked(id, validating: pending, change) }
    }

    private func updateLocked<T>(_ id: String, validating pending: UUID? = nil,
                                 _ change: (inout Job, inout Review, Registration?) throws -> T) throws -> T {
        try db.transaction {
            guard let row = try db.query("SELECT thread, state FROM tasks WHERE id = ?", [id], map: {
                (try $0.text(0), try $0.decode(Job.self, 1))
            }).first, var review = row.1.review else { throw Failure.missing }
            var job = row.1
            if let pending {
                guard let turn = review.pending, turn.id == pending else { throw Channel.mismatch }
                if let use = job.skills?.first(where: { $0.number == turn.number }) {
                    try library.checkPending(use)
                }
            }
            let reviewer = review.registration.reviewer
            guard job.agent == reviewer.title else { throw Failure.storage }
            let value = try change(&job, &review, registered(reviewer))
            if let session = job.sessionID, session != row.1.sessionID {
                guard row.1.sessionID == nil,
                      try db.query("SELECT id FROM tasks WHERE json_extract(state, '$.sessionID') = ? COLLATE NOCASE LIMIT 1",
                                   [session], map: { try $0.text(0) }).isEmpty else { throw Channel.mismatch }
            }
            job.review = review
            try save(job, owner: row.0)
            return value
        }
    }

    typealias ReviewChange = (inout Job, inout Review, Registration?) throws -> Void

    // Only for applying a work copy. Each write commits on its own, but the lock is held
    // from the first mark through the file exchange to the final result.
    func withApplyTransactions(_ id: String, _ body: (_ write: (ReviewChange) throws -> Void) throws -> Void) throws {
        try lock.withLock {
            try db.execute("PRAGMA fullfsync = ON")
            defer { try? db.execute("PRAGMA fullfsync = OFF") }
            try body { change in try updateLocked(id, change) }
        }
    }

    package func local(tool: Tool, id: String, text: String? = nil, readVersion: String? = nil) throws -> Reply {
        let owner = try lock.withLock {
            try db.query("SELECT thread FROM tasks WHERE id = ?", [id]) { try $0.text(0) }.first
        }
        guard let owner, [.detail, .append, .read, .finish].contains(tool) else { throw Failure.missing }
        var args = ["id": id]
        if tool == .read { args["readVersion"] = readVersion }
        if let text {
            args["text"] = text
            args["key"] = "menu-" + UUID().uuidString
        }
        let reply = respond(Call(thread: owner, tool: tool, arguments: args))
        guard !reply.isError else { throw Failure(reply.text) }
        return reply
    }
}
