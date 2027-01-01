import Bridge
import Foundation

extension ACP {
    static func checkGrok(_ result: Object) throws {
        guard result["protocolVersion"] as? Int == 1, let meta = result["_meta"] as? Object,
              meta["agentVersion"] as? String == "1.0.122", meta["defaultAuthMethodId"] as? String == "cached_token",
              (meta["mcpServers"] as? [Any])?.isEmpty == true,
              let methods = result["authMethods"] as? [Object], methods.contains(where: { $0["id"] as? String == "cached_token" }),
              let caps = result["agentCapabilities"] as? Object, flag(caps["loadSession"], is: true),
              let info = caps["_meta"] as? Object, let features = info["x.ai/capabilities"] as? Object,
              let overrides = features["toolOverrides"] as? Object, flag(overrides["x_keyword_search"], is: true)
        else { throw GrokAccount.invalid }
    }

    func xLogin(_ account: GrokAccount, binary: String) throws -> Login {
        let result = try request(2, "authenticate", ["methodId": "cached_token"])
        guard peer == .grok, let meta = result["_meta"] as? Object else { throw GrokAccount.invalid }
        return try account.login(meta, binary: binary)
    }

    func xNotification(_ method: String, _ event: Object, session: String?) throws -> Object {
        guard let params = event["params"] as? Object else { throw Channel.mismatch }
        if let source = params["sessionId"] as? String, let session, source != session { throw Channel.mismatch }
        switch method {
        case "_x.ai/mcp/servers_updated":
            guard (params["mcpServers"] as? [Any])?.isEmpty == true else { throw XSearchEvidence.denied }
            return [:]
        case "_x.ai/mcp_initialized":
            guard params["mcpToolCount"] as? Int == 0 else { throw XSearchEvidence.denied }
            return [:]
        case "_x.ai/session/setup", "_x.ai/queue/changed", "_x.ai/settings/update", "_x.ai/models/update",
             "_x.ai/announcements/update", "_x.ai/sessions/changed", "_x.ai/session/prompt_complete":
            return [:]
        case "session/update", "_x.ai/session_notification", "_x.ai/session/update":
            guard let source = params["sessionId"] as? String, UUID(uuidString: source) != nil,
                  let update = params["update"] as? Object, let kind = update["sessionUpdate"] as? String
            else { throw Channel.mismatch }
            switch kind {
            case "user_message_chunk", "agent_message_chunk", "agent_thought_chunk", "usage_update",
                 "available_commands_update", "session_info_update", "response_completed", "session_summary_generated",
                 "turn_completed", "last_turn_summary", "model_changed", "config_option_update":
                return update
            case "background_tasks" where (update["tasks"] as? [Any])?.isEmpty == true: return [:]
            case "tool_call", "tool_call_update":
                guard method == "session/update" else { throw XSearchEvidence.denied }
                return update
            default: throw XSearchEvidence.denied
            }
        default: throw XSearchEvidence.denied
        }
    }

    private static func xOptions(_ options: [Object]?, _ account: Registration) throws {
        guard let options, account.model == .grok47 else { throw unavailable }
        for (name, value) in [("model", account.model.rawValue), ("reasoning_effort", account.effort)] {
            let matches = options.filter { $0["id"] as? String == name }
            guard matches.count == 1, matches[0]["currentValue"] as? String == value else { throw unavailable }
        }
    }

    private static func xSettings(_ update: Object, _ account: Registration) throws {
        if update["sessionUpdate"] as? String == "model_changed" {
            guard update["model_id"] as? String == account.model.rawValue,
                  update["reasoning_effort"] as? String == account.effort else { throw unavailable }
        } else if update["sessionUpdate"] as? String == "config_option_update" {
            try xOptions(update["configOptions"] as? [Object], account)
        }
    }

    func xConnect(_ review: Review, resume id: String?) throws -> Channel {
        let account = review.registration
        guard peer == .grok, review.isSearch, review.instruction == XQuery.instruction,
              review.turns.allSatisfy({ $0.materials.isEmpty && $0.isQuery == true }) else { throw Channel.mismatch }
        var settings: Object = ["autoMode": false, "yoloMode": false]
        // A fixed override avoids importing the CLI's default project instructions.
        // On resume the CLI restores the original system prompt.
        if id == nil { settings["systemPromptOverride"] = XQuery.instruction }
        var params: Object = ["cwd": directory, "mcpServers": [Object](), "_meta": settings]
        if let id { params["sessionId"] = id }
        var previous = [String]()
        let result = try request(3, id == nil ? "session/new" : "session/load", params) { update in
            try Self.xSettings(update, account)
            switch update["sessionUpdate"] as? String {
            case "user_message_chunk":
                guard id != nil, previous.count < 32 else { throw Channel.mismatch }
                previous.append(try Self.text(update))
            case "tool_call":
                // Replayed calls cannot provide evidence for the new search.
                guard id != nil, let input = update["rawInput"] as? Object, input["variant"] as? String == "XSearch",
                      flag(input["backend"], is: true) else { throw XSearchEvidence.denied }
            case "agent_message_chunk", "agent_thought_chunk", "tool_call_update":
                guard id != nil else { throw Channel.mismatch }
            default: break
            }
        }
        let meta = result["_meta"] as? Object
        guard let current = (result["sessionId"] ?? meta?["sessionId"]) as? String,
              UUID(uuidString: current) != nil, id == nil || current == id,
              meta?["sessionId"] == nil || meta?["sessionId"] as? String == current,
              let models = result["models"] as? Object, models["currentModelId"] as? String == account.model.rawValue
        else { throw Channel.mismatch }
        try Self.xOptions(result["configOptions"] as? [Object], account)
        try Self.verifyXHistory(previous, against: review, resuming: id != nil)
        return Channel(child: child, session: current, registration: account, acp: self, instruction: review.instruction)
    }

    static func verifyXHistory(_ previous: [String], against review: Review, resuming: Bool) throws {
        let sent = review.turns.filter { ![.pending, .discarded].contains($0.delivery) }
        guard resuming else {
            guard previous.isEmpty, sent.isEmpty else { throw Channel.mismatch }
            return
        }
        guard !previous.isEmpty, previous.count <= sent.count else { throw Channel.mismatch }
        // Require exact order and UTF-8 bytes for all confirmed turns; allow
        // omission only for unconfirmed (.unknown) turns, and reject ambiguity.
        var ways = Array(repeating: 0, count: previous.count + 1)
        ways[0] = 1
        for turn in sent {
            let optional = turn.delivery == .unknown && turn.answer == nil && turn.search == nil
            var next = Array(repeating: 0, count: previous.count + 1)
            for j in 0...previous.count where ways[j] > 0 {
                if optional { next[j] = min(2, next[j] + ways[j]) }
                if j < previous.count, previous[j].utf8.elementsEqual(turn.text.utf8) {
                    next[j + 1] = min(2, next[j + 1] + ways[j])
                }
            }
            ways = next
        }
        guard ways[previous.count] == 1 else { throw Channel.mismatch }
    }

    struct Search {
        let body: String
        let evidence: XSearchEvidence
        let query: XQuery
    }

    // Only one outstanding search in a session. Grok 1.0.122 queues a second
    // prompt, but its tool notifications do not identify the originating turn.
    func xAnswer(_ turn: Turn, session: String, account: Registration, accepted: () throws -> Void) throws -> Search {
        let query = try XQuery(turn.text)
        let deadline = ContinuousClock.now + .seconds(180)
        var body = ""
        var evidence = XSearchEvidence()
        var seen = false
        while true {
            let event = try child.event(until: deadline)
            if let update = try notification(event, session: session) {
                try Self.xSettings(update, account)
                switch update["sessionUpdate"] as? String {
                case "tool_call", "tool_call_update":
                    // Exclude any preamble or links emitted before the tool has finished.
                    body = ""
                    try evidence.receive(update, for: query)
                    if !seen { try accepted(); seen = true }
                case "agent_message_chunk":
                    body += try Self.text(update)
                    guard body.utf8.count <= 65_536 else { throw Channel.mismatch }
                case "user_message_chunk":
                    guard try Self.text(update).utf8.elementsEqual(turn.text.utf8) else { throw Channel.mismatch }
                default: break
                }
                continue
            }
            guard event["id"] as? Int == 100 + turn.number else { throw Channel.mismatch }
            guard event["error"] == nil, let result = event["result"] as? Object,
                  result["stopReason"] as? String == "end_turn" else {
                throw Failure("Grok の検索が終了しませんでした。実行結果は未確認です。")
            }
            guard let meta = result["_meta"] as? Object, meta["sessionId"] as? String == session,
                  meta["modelId"] as? String == account.model.rawValue else { throw Channel.mismatch }
            return Search(body: body, evidence: evidence, query: query)
        }
    }
}
