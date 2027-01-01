import Bridge
import Foundation

// A generation identifies one running process, a turn ID identifies one approved payload.
// Both are checked again after each blocking preflight. No generation survives restart.
package final class Runner: @unchecked Sendable {
    private let store: Store
    private let claude: any ReviewClient
    private let antigravity: any ReviewClient
    private let grok: any ReviewClient
    private let codex: any ReviewClient
    private let lookup: @Sendable (XReference) throws -> XPost
    private func client(_ account: Registration) -> any ReviewClient {
        switch account.reviewer {
        case .claude: claude
        case .agy: antigravity
        case .grok: grok
        case .codex: codex
        }
    }
    private let lock = NSLock()
    private var checks = [UUID: Child]()
    private var channels = [UUID: Channel]()
    private var reports = [UUID: Usage]()
    private let changed: @Sendable () -> Void
    package static let continuation = "この会話で中断した確認を続けてください。"

    package convenience init(store: Store, changed: @escaping @Sendable () -> Void) {
        self.init(store: store, client: ClaudeCLI(home: store.home), changed: changed)
    }

    init(store: Store, client: any ReviewClient, agy: (any ReviewClient)? = nil,
         grok: (any ReviewClient)? = nil, codex: (any ReviewClient)? = nil,
         lookup: @escaping @Sendable (XReference) throws -> XPost = { try $0.fetch() },
         changed: @escaping @Sendable () -> Void) {
        self.store = store
        claude = client
        antigravity = agy ?? AntigravityCLI(home: store.home)
        self.grok = grok ?? GrokCLI(home: store.home)
        self.codex = codex ?? CodexCLI(home: store.home)
        self.lookup = lookup
        self.changed = changed
    }

    package func report(_ id: UUID) -> Usage? { lock.withLock { reports[id] } }

    @discardableResult
    package func refresh(_ registration: Registration) throws -> Usage {
        let usage: Usage
        do {
            usage = try client(registration).usage(registration)
            store.recordAvailability(registration, usage)
        } catch {
            store.recordAvailability(registration, nil)
            lock.withLock { reports[registration.id] = nil }
            throw error
        }
        lock.withLock {
            if reports[registration.id]?.checked ?? .distantPast < usage.checked { reports[registration.id] = usage }
        }
        return usage
    }

    package func approve(_ snapshot: Job, message: String? = nil, topUpOff: Bool = false) throws {
        guard let shown = snapshot.review else { throw Failure.invalid }
        let id = snapshot.id
        let token = shown.attempt ?? UUID()
        let first = !shown.active
        let turn = try store.update(id, validating: shown.pending?.id) { job, review, account -> Turn in
            guard ![.cancelled, .checking, .verifying].contains(job.status), !review.busy, shown.attempt == review.attempt,
                  shown.registration == review.registration, shown.instruction == review.instruction,
                  shown.pending?.prompt == review.pending?.prompt,
                  shown.pending?.id == review.pending?.id, review.inFlight.count < 2,
                  review.sessionConfirmed || job.sessionID == nil else { throw Channel.mismatch }
            guard review.registration.sameAccount(account) else { throw Channel.mismatch }
            if review.order != nil {
                guard first, review.inFlight.isEmpty, account?.root == review.registration.root,
                      shown.latestWork == review.latestWork, shown.turns.last?.id == review.turns.last?.id,
                      review.latestWork?.applied != true, review.latestWork?.warning == nil
                else { throw Failure("実装は同じ登録先・範囲で、前の回答が確定した後に送信してください。") }
                review.clearRequest()
            }
            if review.isSearch {
                guard topUpOff, message == nil, first, review.inFlight.isEmpty, review.pending != nil else {
                    throw Failure("前の検索の終了後に検索条件と自動チャージの設定を確認してください。")
                }
            }
            if let message {
                guard shown.turns.last?.id == review.turns.last?.id, review.pending == nil, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      message.utf8.count <= 8192 else { throw Failure.invalid }
                try job.append(message)
                try review.add(message, [])
            }
            guard let turn = review.pending else { throw Failure.invalid }
            // Also check snapshots accepted by older versions before any external call.
            try Material.validateText(turn.prompt)
            if first { job.status = .checking }
            review.attempt = token
            review.checking = turn.id
            review.reason = nil
            return turn
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            prepare(id, token, turn, first: first)
        }
    }

    package func stop(_ snapshot: Job, cancel: Bool) throws {
        let token = try store.update(snapshot.id) { job, review, _ -> UUID? in
            guard job.status != .cancelled, review.attempt == snapshot.review?.attempt,
                  review.latestWork?.applied != true, review.latestWork?.warning == nil,
                  review.order == nil || review.turns.last?.id == snapshot.review?.turns.last?.id
            else { throw Failure.invalid }
            let token = review.attempt
            let wasTesting = review.latestWork?.testState == .running
            review.interrupt(cancel ? "取消済み。未送信の内容を破棄しました。" : "停止しました。成否不明の指示は再送しません。",
                             cancel: cancel)
            job.status = cancel ? .cancelled : (wasTesting ? .completed : .paused)
            if cancel { job.messages = review.turns.map(\.text) }
            return token
        }
        if let token { lock.withLock { checks.removeValue(forKey: token) }?.stop() }
        if let token, let channel = lock.withLock({ channels.removeValue(forKey: token) }) {
            if let codex = channel.codex {
                DispatchQueue.global(qos: .userInitiated).async { codex.interrupt() }
            } else { channel.child.stop() }
        }
    }

    private func close(_ token: UUID) {
        lock.withLock { channels.removeValue(forKey: token) }?.child.stop()
    }

    private func prepare(_ id: String, _ token: UUID, _ turn: Turn, first: Bool) {
        var committed = false
        do {
            let snapshot = try store.job(id)
            guard let review = snapshot.review, review.attempt == token, review.checking == turn.id else { return }
            let account = review.registration
            let usage = try refresh(account)
            changed()
            try usage.requireNormal(account.model)
            let session = snapshot.sessionID ?? UUID().uuidString.lowercased()
            let channel: Channel
            if first {
                channel = try client(account).connect(review, id: id, session: session, resume: snapshot.sessionID != nil)
                lock.withLock { channels[token] = channel }
            } else {
                guard let active = lock.withLock({ channels[token] }), active.session == session else { return }
                if let codex = active.codex, !codex.canSteer {
                    throw Failure("Codex のターンを確認できません。受付または完了後に再度確認してください。")
                }
                channel = active
            }
            let assignsID = channel.acp != nil || channel.codex != nil
            guard let actual = channel.session, UUID(uuidString: actual) != nil,
                  channel.acp?.peer == ([.agy, .grok].contains(account.reviewer) ? account.reviewer : nil),
                  (channel.codex != nil) == (account.reviewer == .codex),
                  channel.codex == nil || channel.codex?.thread == actual,
                  actual == session || (assignsID && snapshot.sessionID == nil) else { throw Channel.mismatch }
            // Commit before writing. A crash here must never trigger an automatic resend.
            try store.update(id, validating: turn.id) { job, r, current in
                guard r.attempt == token, r.checking == turn.id, r.pending?.id == turn.id,
                      let index = r.turns.firstIndex(where: { $0.id == turn.id }),
                      r.turns[index].prompt.utf8.elementsEqual(turn.prompt.utf8),
                      r.registration == account, account.sameAccount(current),
                      r.order == nil || account.root == current?.root,
                      job.sessionID == snapshot.sessionID, channel.registration == account,
                      first || job.status == .running else { throw Channel.mismatch }
                job.sessionID = actual
                if assignsID { r.sessionConfirmed = true }
                job.status = .running
                r.checking = nil
                r.turns[index].delivery = .sent
            }
            committed = true
            try channel.send(turn)
            changed()
            guard first else { return }
            if let codex = channel.codex {
                try listenCodex(id, token, codex)
            } else if let acp = channel.acp, account.reviewer == .grok {
                try listenX(id, token, turn, channel, acp, session: actual)
            } else if let acp = channel.acp {
                try listenACP(id, token, channel, acp, session: actual)
            } else {
                try listen(id, token, channel)
            }
            if review.order != nil { try buildCopy(id, token: token) }
            if account.reviewer != .grok { channel.child.finish() }
        } catch {
            // stop() already persisted the terminal state. Its cancelled
            // process must not initiate another write as it exits.
            if let latest = try? store.job(id), latest.review?.attempt != token {
                close(token)
                return
            }
            let message = (error as? Failure)?.message ?? "CLI の応答を確認できません。"
            let keep = (try? store.update(id) { job, review, _ -> Bool in
                guard review.attempt == token else { return false }
                job.unread = true
                let reason = review.registration.redacted(message, home: store.home, task: id)
                if !first && !committed {
                    if review.checking == turn.id {
                        review.reason = "追記は未送信です。" + reason
                        review.checking = nil
                    }
                    return true
                }
                review.interrupt((committed ? "送信後に中断しました。" : "未送信です。") + reason)
                job.status = .held
                return false
            }) ?? false
            if keep { changed(); return }
        }
        if first || committed { close(token) }
        changed()
    }

    private func listen(_ id: String, _ token: UUID, _ channel: Channel) throws {
        var deadline = ContinuousClock.now + .seconds(600)
        var initialized = false
        var assistantModelConfirmed = false
        var results = Set<String>()
        while true {
            let event = try channel.child.event(until: deadline)
            try channel.checkSession(event)
            switch event["type"] as? String {
            case "system" where event["subtype"] as? String == "init":
                try channel.verify(event)
                initialized = true
            case "rate_limit_event":
                do {
                    try lock.withLock { try Usage.applyRateLimit(event, to: &reports[channel.registration.id]) }
                } catch {
                    store.recordAvailability(channel.registration, nil)
                    throw error
                }
                changed()
            case "control_request": throw Channel.mismatch
            case "user":
                guard initialized, flag(event["isReplay"], is: true),
                      let uuid = event["uuid"] as? String, let turn = UUID(uuidString: uuid) else { throw Channel.mismatch }
                try store.update(id) { _, r, _ in
                    guard r.attempt == token, let index = r.inFlight.first(where: { r.turns[$0].id == turn }),
                          r.turns[index].delivery == .sent else { throw Channel.mismatch }
                    r.sessionConfirmed = true
                    r.turns[index].delivery = .accepted
                }
                changed()
            case "assistant":
                if let message = event["message"] as? Object, let model = message["model"] as? String {
                    guard model == channel.registration.model.rawValue else { throw Channel.mismatch }
                    assistantModelConfirmed = true
                }
            case "result":
                if let uuid = event["uuid"] as? String, !results.insert(uuid).inserted { continue }
                guard initialized, event["subtype"] as? String == "success", flag(event["is_error"], is: false),
                      let raw = event["result"] as? String, !raw.isEmpty, raw.utf8.count <= 65_536
                else { throw Failure("確定した回答を取得できません。") }
                if let usage = event["modelUsage"] {
                    guard let models = usage as? Object,
                          models.keys.allSatisfy({ $0 == channel.registration.model.rawValue })
                    else { throw Channel.mismatch }
                }
                guard assistantModelConfirmed else { throw Channel.mismatch }
                let done = try store.update(id) { job, r, _ -> Bool in
                    guard r.attempt == token, let i = r.inFlight.first, r.turns[i].delivery == .accepted
                    else { throw Channel.mismatch }
                    try record(raw, at: i, job: &job, review: &r)
                    return complete(&job, &r)
                }
                changed()
                if done { return }
                initialized = false
                assistantModelConfirmed = false
                deadline = .now + .seconds(600)
            default: continue // Partial output and lifecycle notifications never finalize a turn.
            }
        }
    }

    private func record(_ raw: String, at index: Int, job: inout Job, review: inout Review) throws {
        let answer = review.registration.redacted(raw, home: store.home, task: job.id)
        if review.order != nil {
            guard answer.utf8.elementsEqual(raw.utf8) else { throw ChangeSet.invalid }
            if answer.hasPrefix("質問：") {
                try Material.validateShareable(answer)
            } else {
                // Validate decoded fields and the reconstructed files. An escaped newline
                // before a decorator must not turn into an email address in the JSON text.
                _ = try ChangeSet(answer, review: review, home: store.home, id: job.id)
            }
        } else { try Material.validateText(answer) }
        guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, answer.utf8.count <= 65_536,
              review.turns.reduce(0, { $0 + ($1.answer?.utf8.count ?? 0) }) + answer.utf8.count <= 262_144
        else { throw Channel.mismatch }
        review.turns[index].answer = answer
        let marker = "反映：#\(review.turns[index].number)"
        review.turns[index].delivery = answer.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(marker)
            ? .reflected : .answered
        job.unread = true
        if review.order == nil || answer.hasPrefix("質問：") { job.result = answer }
    }

    private func complete(_ job: inout Job, _ review: inout Review) -> Bool {
        guard review.inFlight.isEmpty else { return false }
        if review.order != nil, let last = review.turns.last(where: { $0.answer != nil }),
           last.work == nil, last.answer?.hasPrefix("質問：") != true {
            job.status = .verifying
            return true
        }
        review.attempt = nil
        review.checking = nil
        job.status = review.turns.last(where: { $0.answer != nil })?.answer?.hasPrefix("質問：") == true ? .question : .completed
        if review.pending != nil {
            review.reason = (review.reason ?? "") + "未送信の追記があります。内容を確認して再開してください。"
        }
        return true
    }

    private func buildCopy(_ id: String, token: UUID) throws {
        let snapshot = try store.job(id)
        guard snapshot.review?.attempt == token, snapshot.status == .verifying else { return }
        changed()
        let copy = try WorkCopy(snapshot, home: store.home)
        let result = try copy.build()
        do {
            try store.update(id) { job, review, _ in
                guard job.status == .verifying, review.attempt == token,
                      let i = review.turns.lastIndex(where: { $0.answer != nil }),
                      review.turns[i].id == result.revision else { throw Channel.mismatch }
                review.turns[i].work = result
                job.result = result.summary
                job.unread = true
                guard complete(&job, &review) else { throw Channel.mismatch }
            }
        } catch {
            try? FileManager.default.removeItem(atPath: copy.folder)
            throw error
        }
    }

    package func runTest(_ shown: Job) throws {
        let id = shown.id
        let token = UUID()
        let copy = try store.update(id) { job, review, account -> WorkCopy in
            let copy = try review.verifiedCopy(shown, job: job, account: account, home: store.home)
            guard copy.order.test != nil, let i = review.turns.indices.last else { throw Failure.invalid }
            review.clearRequest()
            review.turns[i].work?.testState = .running
            review.turns[i].work?.testDetail = "隔離した作業コピーで実行中"
            review.attempt = token
            job.status = .verifying
            return copy
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let (state, detail) = copy.check { launch in
                // Serialize launch and registration with stop(), including cancellation during setup.
                try store.withJob(id) { job in
                    guard job.review?.attempt == token, job.review?.latestWork?.testState == .running
                    else { throw Channel.mismatch }
                    let child = try launch()
                    lock.withLock { checks[token] = child }
                    return child
                }
            }
            lock.withLock { checks.removeValue(forKey: token) }?.stop()
            try? store.update(id) { job, r, _ in
                guard r.attempt == token, let i = r.turns.indices.last, r.turns[i].id == copy.revision
                else { throw Channel.mismatch }
                r.turns[i].work?.testState = state
                r.turns[i].work?.testDetail = detail
                r.attempt = nil
                job.status = .completed
                job.unread = true
            }
            changed()
        }
    }

    private func listenCodex(_ id: String, _ token: UUID, _ session: CodexSession) throws {
        let result = try session.answer { key in
            try store.update(id) { job, review, _ in
                guard review.attempt == token, job.sessionID == session.thread,
                      let i = review.inFlight.first(where: { review.turns[$0].id == key }),
                      review.turns[i].delivery == .sent else { throw Channel.mismatch }
                review.turns[i].delivery = .accepted
            }
            changed()
        }
        try store.update(id) { job, review, _ in
            guard review.attempt == token, job.sessionID == session.thread,
                  let last = review.inFlight.last(where: { result.accepted.contains(review.turns[$0].id) })
            else { throw Channel.mismatch }
            for i in review.inFlight {
                let key = review.turns[i].id
                if i == last {
                    try record(result.body, at: i, job: &job, review: &review)
                } else if result.accepted.contains(key) {
                    review.turns[i].delivery = .combined
                } else if result.sent.contains(key) {
                    review.turns[i].delivery = .unknown
                    review.reason = "追記の受付は未確認です。自動で再送しません。"
                } else {
                    // The answer won the race with the second preflight.
                    review.turns[i].delivery = .pending
                }
            }
            guard complete(&job, &review) else { throw Channel.mismatch }
        }
    }

    private func listenX(_ id: String, _ token: UUID, _ turn: Turn, _ channel: Channel,
                         _ acp: ACP, session: String) throws {
        func current(_ job: Job, _ r: Review) throws -> Int {
            guard job.sessionID == session, r.attempt == token, r.inFlight.count == 1,
                  let index = r.inFlight.first, r.turns[index].id == turn.id else { throw Channel.mismatch }
            return index
        }
        let answer = try acp.xAnswer(turn, session: session, account: channel.registration) {
            try store.update(id) { job, r, _ in
                let i = try current(job, r)
                r.turns[i].delivery = .accepted
            }
            changed()
        }
        try store.update(id) { job, r, _ in
            _ = try current(job, r)
            job.status = .verifying
        }
        changed()
        channel.child.finish()
        let checked = answer.evidence.resolve(answer.body, query: answer.query) { reference in
            guard try store.job(id).review?.attempt == token else { throw Channel.mismatch }
            return try lookup(reference)
        }
        // Compare against the original text, not the redaction marker.
        let posts = checked.posts.map { post in
            let excerpt = channel.registration.redacted(post.excerpt, home: store.home, task: id)
            return XPost(url: post.url, author: post.author, timestamp: post.timestamp, excerpt: excerpt)
        }
        let result = XResult(status: checked.status, posts: posts, detail: checked.detail)
        try store.update(id) { job, r, _ in
            let i = try current(job, r)
            r.turns[i].search = result
            try record(result.summary, at: i, job: &job, review: &r)
            r.turns[i].delivery = .processed
            guard complete(&job, &r) else { throw Channel.mismatch }
        }
    }

    private func listenACP(_ id: String, _ token: UUID, _ channel: Channel, _ acp: ACP, session: String) throws {
        var deadline = ContinuousClock.now + .seconds(600)
        var body = ""
        var ready: Review?
        while ready == nil || body.isEmpty {
            let event = try channel.child.event(until: deadline)
            if let update = try acp.notification(event, session: session) {
                switch update["sessionUpdate"] as? String {
                case "agent_message_chunk":
                    let text = try ACP.text(update)
                    guard body.utf8.count + text.utf8.count <= 131_072 else { throw ACP.unconfirmed }
                    body += text
                case "config_option_update":
                    guard let options = update["configOptions"] as? [Object] else { throw ACP.unavailable }
                    try ACP.verifyOptions(options, channel.registration)
                default: break
                }
                continue
            }
            guard let number = event["id"] as? Int, (101...132).contains(number),
                  let result = event["result"] as? Object, event["error"] == nil,
                  result["stopReason"] as? String == "end_turn" else { throw ACP.unconfirmed }
            ready = try store.update(id) { job, r, _ -> Review? in
                guard r.attempt == token, job.sessionID == session,
                      let i = r.inFlight.first(where: { r.turns[$0].number == number - 100 }),
                      r.turns[i].delivery == .sent else { throw Channel.mismatch }
                r.turns[i].delivery = .accepted
                guard r.inFlight.allSatisfy({ r.turns[$0].delivery == .accepted }) else { return nil }
                // Close the approval window before reloading the transcript.
                // A racing, not-yet-sent follow-up stays pending for the user.
                job.status = .verifying
                r.checking = nil
                return r
            }
            changed()
            if ready != nil { deadline = .now + .seconds(20) }
        }
        guard let ready else { throw ACP.unconfirmed }
        let answers = try acp.answers(ready, session: session, body: body)
        try store.update(id) { job, review, _ in
            guard review.attempt == token, job.sessionID == session, review.inFlight == ready.inFlight
            else { throw Channel.mismatch }
            for index in review.inFlight {
                guard let text = answers[review.turns[index].number] else { throw ACP.unconfirmed }
                if text.isEmpty {
                    // One answer for several prompts. Do not duplicate the text
                    // or assert which instructions changed the final answer.
                    review.turns[index].delivery = .combined
                } else {
                    try record(text, at: index, job: &job, review: &review)
                }
            }
            guard complete(&job, &review) else { throw ACP.unconfirmed }
        }
    }
}
