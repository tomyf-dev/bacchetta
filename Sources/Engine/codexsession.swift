import Bridge
import Foundation

extension CodexServer {
    func channel(_ review: Review, session: String?) throws -> Channel {
        let account = review.registration
        guard account.reviewer == .codex, review.sessionConfirmed == (session != nil),
              UUID(uuidString: (paths.work as NSString).lastPathComponent) != nil else { throw Channel.mismatch }
        // Request standard speed explicitly. Disabling the speed selector
        // itself makes these builds return a null, unverifiable tier.
        var params: Object = [
            "cwd": paths.work, "model": account.model.rawValue, "modelProvider": "openai", "serviceTier": "default",
            "approvalPolicy": "never", "sandbox": "read-only", "config": ["model_reasoning_effort": account.effort],
            "baseInstructions": review.instruction, "developerInstructions": "",
        ]
        if let session {
            guard UUID(uuidString: session) != nil else { throw Channel.mismatch }
            params["threadId"] = session
            params["excludeTurns"] = false
        } else {
            // isolatedDynamicTools requires an ephemeral thread. Keep the
            // session durable and disable environments again on every turn.
            params["environments"] = [Object]()
            params["allowProviderModelFallback"] = false
            params["historyMode"] = "legacy"
            params["ephemeral"] = false
        }
        let value = try request(session == nil ? "thread/start" : "thread/resume", params)
        guard let thread = value["thread"] as? Object,
              let id = thread["id"] as? String, UUID(uuidString: id) != nil,
              session == nil || session == id, thread["sessionId"] as? String == id,
              thread["historyMode"] as? String == "legacy", flag(thread["ephemeral"], is: false),
              ["forkedFromId", "parentThreadId", "attachedToThreadId"].allSatisfy({ thread[$0] == nil || thread[$0] is NSNull }),
              thread["cwd"] as? String == paths.work, value["cwd"] as? String == paths.work,
              let path = thread["path"] as? String, path.hasPrefix(paths.state + "/sessions/"),
              !path.split(separator: "/").contains(".."), path.hasSuffix("-" + id + ".jsonl"),
              thread["modelProvider"] as? String == "openai", value["modelProvider"] as? String == "openai",
              thread["model"] as? String == account.model.rawValue, value["model"] as? String == account.model.rawValue,
              thread["reasoningEffort"] as? String == account.effort, value["reasoningEffort"] as? String == account.effort,
              value["serviceTier"] as? String == "default", value["approvalPolicy"] as? String == "never",
              let sandbox = value["sandbox"] as? Object, sandbox["type"] as? String == "readOnly",
              flag(sandbox["networkAccess"], is: false), (value["instructionSources"] as? [String])?.isEmpty == true,
              let turns = thread["turns"] as? [Object] else { throw Channel.mismatch }
        if session != nil {
            try validateHistory(turns, review: review)
        } else {
            guard turns.isEmpty, (thread["environments"] as? [Object])?.isEmpty == true else { throw Channel.mismatch }
        }
        let codex = CodexSession(child: child, thread: id, account: account)
        return Channel(child: child, session: id, registration: account, codex: codex)
    }

    // The wire item IDs are regenerated on reload. Client input UUIDs and
    // exact approved bytes survive a process change, including steering.
    func validateHistory(_ history: [Object], review: Review) throws {
        var seen = Set<UUID>()
        var answered = Set<UUID>()
        var number = 0
        let job = (paths.work as NSString).lastPathComponent
        let home = (paths.root as NSString).deletingLastPathComponent
        for row in history {
            guard let items = row["items"] as? [Object],
                  let status = row["status"] as? String, ["completed", "interrupted", "failed"].contains(status)
            else { throw Channel.mismatch }
            var latest: Turn?
            for item in items {
                switch item["type"] as? String {
                case "userMessage":
                    let (key, text) = try CodexSession.input(item)
                    guard let turn = review.turns.first(where: { $0.id == key }), turn.number > number,
                          ![.pending, .discarded].contains(turn.delivery), turn.prompt.utf8.elementsEqual(text.utf8),
                          seen.insert(key).inserted else { throw Channel.mismatch }
                    latest = turn
                    number = turn.number
                case "agentMessage":
                    guard item["phase"] as? String != "commentary" else { continue }
                    guard let latest, let body = item["text"] as? String else { throw Channel.mismatch }
                    if let answer = latest.answer {
                        let clean = review.registration.redacted(body, home: home, task: job)
                        guard answer.utf8.elementsEqual(clean.utf8), answered.insert(latest.id).inserted else {
                            throw Channel.mismatch
                        }
                    } else if latest.delivery != .unknown { throw Channel.mismatch }
                case "reasoning": continue
                default: throw Channel.mismatch
                }
            }
        }
        guard !seen.isEmpty, review.turns.allSatisfy({ turn in
            if turn.answer != nil { return answered.contains(turn.id) }
            return turn.delivery != .combined || seen.contains(turn.id)
        }) else { throw Channel.mismatch }
    }
}

final class CodexSession: @unchecked Sendable {
    let child: Child
    let thread: String
    private let account: Registration
    private let lock = NSLock()
    private var first: UUID?
    private var turnID: String?
    private var closed = false
    private var prompts = [UUID: String]()

    init(child: Child, thread: String, account: Registration) {
        self.child = child
        self.thread = thread
        self.account = account
    }

    var canSteer: Bool { lock.withLock { !closed && turnID != nil } }

    func send(_ turn: Turn) throws {
        let id = turn.id.uuidString.lowercased()
        let text: Object = ["type": "text", "text": turn.prompt, "text_elements": []]
        var params: Object = ["threadId": thread, "clientUserMessageId": id, "input": [text]]
        try lock.withLock {
            // A completed turn already took its snapshot of sent IDs. Let
            // the reader keep this late, unwritten follow-up pending.
            if closed, first != nil { return }
            guard !closed, prompts[turn.id] == nil else { throw Channel.mismatch }
            let method: String
            if first == nil {
                method = "turn/start"
                first = turn.id
                params["environments"] = [Object]()
                params["model"] = account.model.rawValue
                params["effort"] = account.effort
                params["serviceTier"] = "default"
                params["approvalPolicy"] = "never"
            } else {
                guard let turnID else { throw Channel.mismatch }
                method = "turn/steer"
                params["expectedTurnId"] = turnID
            }
            prompts[turn.id] = turn.prompt
            try child.send(["method": method, "params": params, "id": id])
        }
    }

    func interrupt() {
        let id = lock.withLock { () -> String? in
            guard !closed else { return nil }
            closed = true
            return turnID
        }
        guard let id else { child.stop(); return }
        try? child.send(["method": "turn/interrupt", "id": UUID().uuidString,
                         "params": ["threadId": thread, "turnId": id]])
        child.finish()
    }

    static func input(_ item: Object) throws -> (UUID, String) {
        guard let value = item["clientId"] as? String, let id = UUID(uuidString: value),
              let content = item["content"] as? [Object], content.count == 1, content[0]["type"] as? String == "text",
              let body = content[0]["text"] as? String else { throw Channel.mismatch }
        return (id, body)
    }

    struct Result {
        let body: String
        let sent: Set<UUID>
        let accepted: Set<UUID>
    }

    // An interrupted item's deltas may never be completed. Only commit a
    // complete final message, once, by item ID. Never append two streams.
    func answer(accepted: (UUID) throws -> Void) throws -> Result {
        let deadline = ContinuousClock.now + .seconds(600)
        var rejected = Set<UUID>()
        var receipts = Set<UUID>()
        var echoed = Set<UUID>()
        var confirmed = Set<UUID>()
        var started: String?
        var messages = [String: String]()
        func acknowledge(_ key: UUID) throws {
            if receipts.contains(key), echoed.contains(key), confirmed.insert(key).inserted {
                try accepted(key)
            }
        }
        func record(_ item: Object) throws {
            guard let id = item["id"] as? String, !id.isEmpty, let body = item["text"] as? String,
                  body.utf8.count <= 65_536 else { throw Channel.mismatch }
            if item["phase"] as? String == "commentary" { return }
            if let other = messages[id], !other.utf8.elementsEqual(body.utf8) { throw Channel.mismatch }
            messages[id] = body
            guard messages.count == 1 else { throw Channel.mismatch }
        }
        while true {
            let event = try child.event(until: deadline)
            if let request = event["id"] {
                // No server-initiated approval or tool call is allowed.
                guard event["method"] == nil, let raw = request as? String, let key = UUID(uuidString: raw),
                      lock.withLock({ prompts[key] != nil }), !receipts.contains(key),
                      !rejected.contains(key) else { throw Channel.mismatch }
                // The active turn may end as a steer request arrives. Keep
                // the original answer when the server rejects that steer.
                if let error = event["error"] as? Object, error["code"] as? Int == -32600,
                   event["result"] == nil, !echoed.contains(key), lock.withLock({ first != key }) {
                    rejected.insert(key)
                    continue
                }
                guard event["error"] == nil, let reply = event["result"] as? Object else { throw Channel.mismatch }
                if lock.withLock({ first == key }) {
                    guard let turn = reply["turn"] as? Object, let id = turn["id"] as? String,
                          !id.isEmpty, turn["status"] as? String == "inProgress", started == nil || started == id
                    else { throw Channel.mismatch }
                    lock.withLock { turnID = id }
                } else {
                    guard let id = reply["turnId"] as? String, id == lock.withLock({ turnID }) else { throw Channel.mismatch }
                }
                receipts.insert(key)
                try acknowledge(key)
                continue
            }
            guard let name = event["method"] as? String, let params = event["params"] as? Object else { throw Channel.mismatch }
            if let id = params["threadId"] as? String, id != thread { throw Channel.mismatch }
            let active = lock.withLock { turnID }
            if let id = params["turnId"] as? String, id != active && id != started { throw Channel.mismatch }
            switch name {
            case "turn/started":
                guard params["threadId"] as? String == thread, let turn = params["turn"] as? Object,
                      let id = turn["id"] as? String, started == nil, active == nil || active == id else { throw Channel.mismatch }
                started = id
            case "item/started", "item/completed":
                guard params["threadId"] as? String == thread, let id = params["turnId"] as? String,
                      id == started, let item = params["item"] as? Object else { throw Channel.mismatch }
                switch item["type"] as? String {
                case "userMessage":
                    guard name == "item/completed" else { continue }
                    let (key, body) = try Self.input(item)
                    guard !rejected.contains(key), let expected = lock.withLock({ prompts[key] }),
                          expected.utf8.elementsEqual(body.utf8)
                    else { throw Channel.mismatch }
                    echoed.insert(key)
                    try acknowledge(key)
                case "agentMessage":
                    if name == "item/completed" { try record(item) }
                case "reasoning": continue
                default: throw Failure("許可していない操作を検出し、Codex のレビューを停止しました。")
                }
            case "turn/completed":
                let (initial, sent) = lock.withLock {
                    closed = true
                    return (first, Set(prompts.keys))
                }
                guard let active, started == active, params["threadId"] as? String == thread,
                      let turn = params["turn"] as? Object, turn["id"] as? String == active,
                      turn["status"] as? String == "completed", turn["error"] == nil || turn["error"] is NSNull,
                      let initial, confirmed.contains(initial) else { throw Channel.mismatch }
                for item in turn["items"] as? [Object] ?? [] {
                    switch item["type"] as? String {
                    case "agentMessage": try record(item)
                    case "reasoning", "userMessage": continue
                    default: throw Channel.mismatch
                    }
                }
                guard let body = messages.values.first, !body.isEmpty else { throw CodexCLI.unavailable }
                return Result(body: body, sent: sent.subtracting(rejected), accepted: confirmed)
            case "account/updated":
                guard params["reason"] as? String == "workspaceRoutingReady" else { throw CodexCLI.changed }
            case "error", "model/rerouted", "thread/closed", "thread/deleted", "thread/compacted":
                throw Channel.mismatch
            case "thread/settings/updated":
                guard let settings = params["threadSettings"] as? Object, settings["model"] as? String == account.model.rawValue,
                      settings["effort"] as? String == account.effort, settings["modelProvider"] as? String == "openai",
                      settings["approvalPolicy"] as? String == "never", settings["serviceTier"] as? String == "default",
                      (settings["sandboxPolicy"] as? Object)?["type"] as? String == "readOnly" else { throw Channel.mismatch }
            default: continue
            }
        }
    }
}
