import Bridge
import CryptoKit
import Foundation

// Synchronous requests have a single reader. Once turn/start is sent, only
// CodexSession reads this child's stdout, including replies to live steering.
final class CodexServer: Sendable {
    let child: Child
    let binary: String
    let paths: CodexCLI.Paths

    init(child: Child, binary: String, paths: CodexCLI.Paths) throws {
        self.child = child
        self.binary = binary
        self.paths = paths
        let result = try request("initialize", ["clientInfo": ["name": "bacchetta", "title": "Bacchetta", "version": Installation.version],
                                                "capabilities": ["experimentalApi": true]])
        guard result["codexHome"] as? String == paths.state else { throw Failure.permissions }
        try child.send(["method": "initialized", "params": Object()])
    }

    func request(_ method: String, _ params: Object) throws -> Object {
        let id = UUID().uuidString
        try child.send(["id": id, "method": method, "params": params])
        let deadline = ContinuousClock.now + .seconds(25)
        while true {
            let event = try child.event(until: deadline)
            if let name = event["method"] as? String {
                guard event["id"] == nil, name != "error", name != "model/rerouted" else { throw CodexCLI.unavailable }
                if name == "account/updated", !method.hasPrefix("account/"),
                   (event["params"] as? Object)?["reason"] as? String != "workspaceRoutingReady" {
                    throw CodexCLI.changed
                }
                continue
            }
            guard event["id"] as? String == id, event["error"] == nil, let value = event["result"] as? Object else {
                throw method == "thread/resume" ? Channel.mismatch : CodexCLI.unavailable
            }
            return value
        }
    }

    static func identity(_ info: Object, rates: Object, binary: String) throws -> Login {
        guard flag(info["requiresOpenaiAuth"], is: true), let account = info["account"] as? Object,
              account["type"] as? String == "chatgpt", let email = account["email"] as? String,
              email.utf8.count <= 320, email.range(of: #"^[^\s@<>]+@[^\s@<>]+$"#, options: .regularExpression) != nil,
              let plan = account["planType"] as? String, ["plus", "pro", "prolite", "promax"].contains(plan),
              let workspace = rates["accountId"] as? String, !workspace.isEmpty else { throw CodexCLI.auth }
        if let routing = info["workspaceRouting"], !(routing is NSNull) {
            guard (routing as? Object)?["chatgptAccountId"] as? String == workspace else { throw CodexCLI.changed }
        }
        try Material.validateText(email)
        let owner = [info["userId"] as? String ?? "", workspace].joined(separator: "\u{0}")
        let fingerprint = Data(SHA256.hash(data: Data(owner.utf8))).base64EncodedString()
        return Login(binary: binary, email: email, organization: "codex-" + fingerprint, plan: plan)
    }

    func account() throws -> (Login, Usage) {
        let info = try request("account/read", ["refreshToken": false])
        guard (info["account"] as? Object)?["type"] as? String == "chatgpt" else { throw CodexCLI.auth }
        let rates = try request("account/rateLimits/read", ["supportsLunaReserve": false, "excludeResetCreditDetails": true])
        let login = try Self.identity(info, rates: rates, binary: binary)
        let current = try request("account/read", ["refreshToken": false])
        guard try Self.identity(current, rates: rates, binary: binary) == login else { throw CodexCLI.changed }
        return try (login, Usage(codex: rates, plan: login.plan))
    }

    func authorizedChannel(_ review: Review, session: String?) throws -> Channel {
        let registration = review.registration
        let (login, usage) = try account()
        guard login == registration.login else { throw CodexCLI.changed }
        try usage.requireNormal(registration.model)
        guard try catalog()[registration.model]?.contains(registration.effort) == true else { throw CodexCLI.modelError }
        return try channel(review, session: session)
    }

    func catalog() throws -> [Model: [String]] {
        var choices = [Model: [String]]()
        var params: Object = ["includeHidden": false, "limit": 100, "modelProvider": "openai"]
        for _ in 0..<8 {
            let list = try request("model/list", params)
            guard let rows = list["data"] as? [Object] else { throw CodexCLI.modelError }
            for row in rows {
                guard let name = row["model"] as? String, let model = Model(rawValue: name), model.reviewer == .codex,
                      flag(row["hidden"], is: false), let options = row["supportedReasoningEfforts"] as? [Object]
                else { continue }
                let supported = Set(options.compactMap { $0["reasoningEffort"] as? String })
                let values = model.efforts.filter(supported.contains)
                if !values.isEmpty { choices[model] = values }
            }
            guard let next = list["nextCursor"] as? String else {
                guard !choices.isEmpty else { throw CodexCLI.modelError }
                return choices
            }
            params["cursor"] = next
        }
        throw CodexCLI.modelError
    }
}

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
