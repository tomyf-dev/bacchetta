import Bridge
import Foundation

// A generation identifies one running process, a turn ID identifies one approved payload.
// Both are checked again after each blocking preflight. No generation survives restart.
package final class Runner: @unchecked Sendable {
    private let store: Store
    private let client: any ReviewClient
    private let lock = NSLock()
    private var channels = [UUID: Channel]()
    private var reports = [UUID: Usage]()
    private let changed: @Sendable () -> Void
    package static let continuation = "この会話で中断した確認を続けてください。"

    package convenience init(store: Store, changed: @escaping @Sendable () -> Void) {
        self.init(store: store, client: ClaudeCLI(home: store.home), changed: changed)
    }

    init(store: Store, client: any ReviewClient, changed: @escaping @Sendable () -> Void) {
        self.store = store
        self.client = client
        self.changed = changed
    }

    package func report(_ id: UUID) -> Usage? { lock.withLock { reports[id] } }

    @discardableResult
    package func refresh(_ registration: Registration) throws -> Usage {
        let usage: Usage
        do {
            usage = try client.usage(registration)
            store.recordAvailability(registration, usage)
        } catch {
            store.recordAvailability(registration, nil)
            throw error
        }
        lock.withLock {
            if reports[registration.id]?.checked ?? .distantPast < usage.checked { reports[registration.id] = usage }
        }
        return usage
    }

    package func approve(_ snapshot: Job, message: String? = nil) throws {
        guard let shown = snapshot.review else { throw Failure.invalid }
        let id = snapshot.id
        let token = shown.attempt ?? UUID()
        let first = !shown.active
        let turn = try store.update(id) { job, review, account -> Turn in
            guard job.status != .cancelled, !review.busy, shown.attempt == review.attempt,
                  shown.registration == review.registration, shown.instruction == review.instruction,
                  shown.pending?.prompt == review.pending?.prompt,
                  shown.pending?.id == review.pending?.id, review.inFlight.count < 2,
                  review.sessionConfirmed || job.sessionID == nil else { throw Channel.mismatch }
            guard review.registration.sameAccount(account) else { throw ClaudeCLI.changed }
            if let message {
                guard shown.turns.last?.id == review.turns.last?.id, review.pending == nil, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      message.utf8.count <= 8192 else { throw Failure.invalid }
                try job.append(message)
                try review.add(message, [])
            }
            guard let turn = review.pending else { throw Failure.invalid }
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
            guard job.status != .cancelled, review.attempt == snapshot.review?.attempt else { throw Failure.invalid }
            let token = review.attempt
            review.interrupt(cancel ? "取消済み。未送信の内容を破棄しました。" : "停止しました。成否不明の指示は再送しません。",
                             cancel: cancel)
            job.status = cancel ? .cancelled : .paused
            if cancel { job.messages = review.turns.map(\.text) }
            return token
        }
        if let token { close(token) }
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
                channel = try client.connect(review, id: id, session: session, resume: snapshot.sessionID != nil)
                lock.withLock { channels[token] = channel }
            } else {
                guard let active = lock.withLock({ channels[token] }), active.session == session else { return }
                channel = active
            }
            // Commit before writing. A crash here must never trigger an automatic resend.
            try store.update(id) { job, r, current in
                guard r.attempt == token, r.checking == turn.id, r.pending?.id == turn.id,
                      let index = r.turns.firstIndex(where: { $0.id == turn.id }),
                      r.turns[index].prompt.utf8.elementsEqual(turn.prompt.utf8),
                      r.registration == account, account.sameAccount(current),
                      job.sessionID == snapshot.sessionID, channel.registration == account,
                      channel.session == session else { throw Channel.mismatch }
                job.sessionID = session
                job.status = .running
                r.checking = nil
                r.turns[index].delivery = .sent
            }
            committed = true
            try channel.send(turn)
            changed()
            guard first else { return }
            try listen(id, token, channel)
            channel.child.finish()
        } catch {
            let message = (error as? Failure)?.message ?? "CLI の応答を確認できません。"
            let keep = (try? store.update(id) { job, review, _ -> Bool in
                guard review.attempt == token else { return false }
                job.unread = true
                let reason = review.registration.redacted(message, home: store.home, task: id)
                if !first && !committed && review.checking == turn.id {
                    review.reason = "追記は未送信です。" + reason
                    review.checking = nil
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
                do { try lock.withLock { try reports[channel.registration.id]?.supplement(event) } }
                catch {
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
                let answer = channel.registration.redacted(raw, home: store.home, task: id)
                try Material.validateText(answer)
                let done = try store.update(id) { job, r, _ -> Bool in
                    guard r.attempt == token, let i = r.inFlight.first, r.turns[i].delivery == .accepted,
                          r.turns.reduce(0, { $0 + ($1.answer?.utf8.count ?? 0) }) + answer.utf8.count <= 262_144
                    else { throw Channel.mismatch }
                    r.turns[i].answer = answer
                    let marker = "反映：#\(r.turns[i].number)"
                    r.turns[i].delivery = answer.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(marker)
                        ? .reflected : .answered
                    job.unread = true
                    job.result = answer
                    guard r.inFlight.isEmpty else { return false }
                    r.attempt = nil
                    r.checking = nil
                    job.status = answer.hasPrefix("質問：") ? .question : .completed
                    if r.pending != nil {
                        r.reason = (r.reason ?? "") + "未送信の追記があります。内容を確認して再開してください。"
                    }
                    return true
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
}
