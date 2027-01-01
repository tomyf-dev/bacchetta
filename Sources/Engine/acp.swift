import Bridge
import Foundation

// ACP has one reader. Only prompt writes may overlap; setup and replay stay
// on the reader's queue. No server-initiated action receives permission.
final class ACP: Sendable {
    let child: Child
    let directory: String
    let peer: Reviewer
    static let denied = Failure("静的レビューの範囲外の操作を拒否しました。")
    static let unavailable = Failure("指定したモデル・エフォート・確認モードを使用できません。代替は使いません。")
    static let unconfirmed = Failure("Antigravity の本文と会話履歴を照合できません。自動再送しません。")

    struct Session {
        let id: String
        let tierID: String
        let plan: String
        let options: [Object]
        let history: Transcript
    }

    struct Transcript {
        struct Item {
            var user: String
            var answer = ""
        }
        var items = [Item]()
        private var size = 0

        mutating func receive(_ update: Object) throws {
            guard let kind = update["sessionUpdate"] as? String else { throw Channel.mismatch }
            guard kind == "agent_message_chunk" || kind == "user_message_chunk" else { return }
            let part = try ACP.text(update)
            size += part.utf8.count
            guard size <= 1_048_576 else { throw ACP.unconfirmed }
            if kind == "user_message_chunk" {
                guard items.count < 32 else { throw ACP.unconfirmed }
                items.append(Item(user: part))
            } else {
                guard !items.isEmpty else { throw ACP.unconfirmed }
                items[items.count - 1].answer += part
            }
        }

        // Uncertain deliveries may be absent after an interruption. Never
        // accept foreign prompts, reordered turns or a changed prior answer.
        func verified(_ review: Review, directory: String) throws -> [Int: String] {
            guard let first = review.turns.first, !items.isEmpty else { throw ACP.unconfirmed }
            var answers = [Int: String]()
            var previous = 0
            let folder = URL(fileURLWithPath: directory)
            let home = folder.deletingLastPathComponent().path
            let task = String(folder.lastPathComponent.dropFirst("review-".count))
            for item in items {
                guard let turn = review.turns.first(where: {
                    $0.number > previous && ![.pending, .discarded].contains($0.delivery)
                    && ACP.prompt(review.instruction, $0).utf8.elementsEqual(item.user.utf8)
                }) else { throw ACP.unconfirmed }
                if let saved = turn.answer {
                    let redacted = review.registration.redacted(item.answer, home: home, task: task)
                    guard saved.utf8.elementsEqual(redacted.utf8) else { throw ACP.unconfirmed }
                }
                previous = turn.number
                answers[turn.number] = item.answer
            }
            guard answers[first.number] != nil, review.turns.allSatisfy({
                ($0.answer == nil && $0.delivery != .accepted) || answers[$0.number] != nil
            }) else { throw ACP.unconfirmed }
            return answers
        }
    }

    init(child: Child, directory: String, peer: Reviewer = .agy) throws {
        self.peer = peer
        self.child = child
        self.directory = directory
        let result = try request(1, "initialize",
            ["protocolVersion": 1, "clientCapabilities": Object(),
             "clientInfo": ["name": "bacchetta", "version": Installation.version]])
        if peer == .grok {
            try Self.checkGrok(result)
            return
        }
        guard peer == .agy, result["protocolVersion"] as? Int == 1, let info = result["agentInfo"] as? Object,
              info["name"] as? String == "Antigravity ACP Server", info["version"] as? String == "1.6.7",
              let capabilities = result["agentCapabilities"] as? Object,
              flag(capabilities["loadSession"], is: true) else { throw Channel.mismatch }
    }

    static func prompt(_ instruction: String, _ turn: Turn) -> String {
        instruction + "\n\n" + turn.prompt
    }

    func send(_ turn: Turn, session: String, instruction: String) throws {
        if peer == .grok {
            guard turn.isQuery == true, turn.materials.isEmpty, instruction == XQuery.instruction else { throw Self.denied }
            _ = try XQuery(turn.text)
        } else if turn.isQuery == true { throw Self.denied }
        let text = peer == .grok ? turn.text : Self.prompt(instruction, turn)
        let params: Object = ["sessionId": session, "prompt": [["type": "text", "text": text]]]
        try child.send(["jsonrpc": "2.0", "id": 100 + turn.number, "method": "session/prompt", "params": params])
    }

    static func text(_ update: Object) throws -> String {
        guard let content = update["content"] as? Object, content["type"] as? String == "text",
              let text = content["text"] as? String else { throw unconfirmed }
        return text
    }

    // A notification carries a session ID; a response is associated via its
    // outstanding JSON-RPC request ID. Neither is inferred from arrival order.
    func notification(_ event: Object, session: String?) throws -> Object? {
        guard event["jsonrpc"] as? String == "2.0" else { throw Channel.mismatch }
        guard let method = event["method"] as? String else {
            // Grok can also send an unsolicited string-ID reload acknowledgement.
            // Our outstanding requests always have numeric IDs.
            if peer == .grok, event["id"] is String,
               let wrapper = event["result"] as? Object, wrapper["result"] is Object {
                return [:]
            }
            return nil
        }
        if let id = event["id"] {
            if method == "session/request_permission" {
                try child.send(["jsonrpc": "2.0", "id": id, "result": ["outcome": ["outcome": "cancelled"]]])
            } else {
                try child.send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Not supported"]])
            }
            throw peer == .grok ? XSearchEvidence.denied : Self.denied
        }
        if peer == .grok { return try xNotification(method, event, session: session) }
        guard method == "session/update", let params = event["params"] as? Object,
              let source = params["sessionId"] as? String, UUID(uuidString: source) != nil,
              session == nil || session == source, let update = params["update"] as? Object,
              let kind = update["sessionUpdate"] as? String else { throw Channel.mismatch }
        switch kind {
        case "agent_message_chunk", "user_message_chunk", "agent_thought_chunk", "available_commands_update",
             "config_option_update", "session_info_update", "usage_update": return update
        case "current_mode_update":
            guard update["currentModeId"] as? String == "default" else { throw Self.denied }
            return update
        default: throw Self.denied
        }
    }

    func request(_ id: Int, _ method: String, _ params: Object,
                         onUpdate: (Object) throws -> Void = { _ in }) throws -> Object {
        let deadline = ContinuousClock.now + .seconds(30)
        try child.send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        while true {
            let event = try child.event(until: deadline)
            if let update = try notification(event, session: params["sessionId"] as? String) {
                try onUpdate(update)
                continue
            }
            guard event["id"] as? Int == id, event["error"] == nil,
                  let result = event["result"] as? Object else { throw Channel.mismatch }
            return result
        }
    }

    func open(_ id: String? = nil) throws -> Session {
        var params: Object = ["cwd": directory, "mcpServers": [Object]()]
        if let id { params["sessionId"] = id }
        var history = Transcript()
        let result = try request(2, id == nil ? "session/new" : "session/load", params) {
            try history.receive($0)
        }
        guard let session = result["sessionId"] as? String, UUID(uuidString: session) != nil,
              id.map({ $0 == session }) ?? history.items.isEmpty,
              let options = result["configOptions"] as? [Object] else { throw Channel.mismatch }
        guard let meta = result["_meta"] as? Object, let agy = meta["antigravity"] as? Object,
              let tier = agy["tier"] as? Object, let tierID = tier["id"] as? String,
              let name = tier["name"] as? String,
              ["g1-pro-tier": "Google AI Pro", "g1-ultra-tier": "Google AI Ultra"][tierID] == name
        else { throw AntigravityCLI.authError }
        return Session(id: session, tierID: tierID, plan: name, options: options, history: history)
    }

    func close(_ session: String) throws {
        _ = try request(9, "session/close", ["sessionId": session])
    }

    static func verifyOptions(_ options: [Object], _ account: Registration) throws {
        for (key, value) in [("model", account.model.rawValue), ("thought_level", account.effort), ("mode", "default")] {
            let matched = options.filter { $0["id"] as? String == key }
            guard matched.count == 1, matched[0]["currentValue"] as? String == value else { throw unavailable }
        }
    }

    func connect(_ review: Review, resume id: String?) throws -> Channel {
        let account = review.registration
        let session = try open(id)
        guard account.reviewer == .agy, session.tierID == account.login.organization,
              session.plan == account.login.plan else { throw AntigravityCLI.changed }
        if id != nil { _ = try session.history.verified(review, directory: directory) }
        var options = session.options
        for (index, pair) in [("model", account.model.rawValue), ("thought_level", account.effort)].enumerated() {
            let (key, value) = pair
            guard let option = options.first(where: { $0["id"] as? String == key }),
                  let choices = option["options"] as? [Object],
                  choices.contains(where: { $0["value"] as? String == value }) else { throw Self.unavailable }
            let response = try request(3 + index, "session/set_config_option",
                                       ["sessionId": session.id, "configId": key, "value": value])
            guard let updated = response["configOptions"] as? [Object] else { throw Self.unavailable }
            options = updated
        }
        try Self.verifyOptions(options, account)
        return Channel(child: child, session: session.id, registration: account, acp: self, instruction: review.instruction)
    }

    func answers(_ review: Review, session: String, body: String) throws -> [Int: String] {
        // In 1.6.7 the first end_turn can precede *all* text when a second
        // prompt arrives. Once all calls return, use the replay as boundaries.
        var live = body
        _ = try request(9, "session/close", ["sessionId": session]) { update in
            if update["sessionUpdate"] as? String == "agent_message_chunk" {
                live += try Self.text(update)
                guard live.utf8.count <= 131_072 else { throw Self.unconfirmed }
            } else if update["sessionUpdate"] as? String == "config_option_update" {
                guard let options = update["configOptions"] as? [Object] else { throw Self.unavailable }
                try Self.verifyOptions(options, review.registration)
            }
        }
        let loaded = try open(session)
        let account = review.registration
        guard loaded.tierID == account.login.organization, loaded.plan == account.login.plan else { throw AntigravityCLI.changed }
        try Self.verifyOptions(loaded.options, account)
        let answers = try loaded.history.verified(review, directory: directory)
        let numbers = review.inFlight.map { review.turns[$0].number }
        let replay = numbers.compactMap { answers[$0] }.joined()
        guard !replay.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              replay.utf8.elementsEqual(live.utf8), let last = numbers.last, answers[last]?.isEmpty == false
        else { throw Self.unconfirmed }
        return answers
    }
}
