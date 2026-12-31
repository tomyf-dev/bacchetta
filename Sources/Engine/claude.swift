import Bridge
import Foundation

protocol ReviewClient: Sendable {
    func usage(_ registration: Registration) throws -> Usage
    func connect(_ review: Review, id: String, session: String, resume: Bool) throws -> Channel
}

package struct ClaudeCLI: ReviewClient {
    let home: String
    package init(home: String) { self.home = home }

    static var environment: [String: String] {
        ["HOME": NSHomeDirectory(), "USER": NSUserName(), "LOGNAME": NSUserName(),
         "PATH": "/usr/bin:/bin", "TMPDIR": NSTemporaryDirectory(),
         "CLAUDE_CODE_DISABLE_ATTACHMENTS": "1", "CLAUDE_CODE_DISABLE_FILE_MENTIONS": "1",
         "CLAUDE_CODE_SAFE_MODE": "1", "ENABLE_CLAUDEAI_MCP_SERVERS": "false",
         "CLAUDE_CODE_DISABLE_MODEL_ACCESS_FALLBACK": "1", "CLAUDE_CODE_DISABLE_REFUSAL_FALLBACK": "1",
         "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1", "CLAUDE_CODE_MAX_RETRIES": "0",
         "DISABLE_AUTOUPDATER": "1", "DISABLE_TELEMETRY": "1", "DISABLE_ERROR_REPORTING": "1"]
    }

    static let options = ["--safe-mode", "--restricted", "--setting-sources", "", "--settings",
        #"{"disableAllHooks":true,"autoMemoryEnabled":false,"permissions":{"deny":["mcp__*"]}}"#]
    static let authError = Failure("公式 CLI の Claude.ai ログインと契約を確認してください。")
    static let changed = Failure("登録時のログイン・契約・CLI と一致しません。")

    package func identify(_ path: String) throws -> Login {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw Self.authError }
        let binary = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let requirement = #"identifier "com.anthropic.claude-code" and anchor apple generic and certificate leaf[subject.OU] = "Q6L2SF6YDW""#
        do {
            _ = try Child("/usr/bin/codesign", ["--verify", "--strict", "-R=" + requirement, binary],
                          at: home, environment: Self.environment).collect()
            let version = try Child(binary, ["--version"], at: home, environment: Self.environment).collect()
            guard String(decoding: version, as: UTF8.self).hasPrefix("2.1.354 (Claude Code)") else { throw Failure.invalid }
        } catch {
            throw Failure("署名付きの公式 Claude Code 2.1.354 を指定してください。")
        }
        let auth = try? Child(binary, Self.options + ["auth", "status", "--json"],
                              at: home, environment: Self.environment).collect()
        guard let auth, let info = try? JSONSerialization.jsonObject(with: auth) as? Object,
              flag(info["loggedIn"], is: true), info["authMethod"] as? String == "claude.ai",
              info["apiProvider"] as? String == "firstParty", info["apiKeySource"] == nil,
              let email = info["email"] as? String, !email.isEmpty,
              let org = info["orgId"] as? String, UUID(uuidString: org) != nil,
              let plan = info["subscriptionType"] as? String,
              ["pro", "max", "ultra", "team"].contains(plan) else { throw Self.authError }
        return Login(binary: binary, email: email, organization: org, plan: plan)
    }

    static func arguments(_ review: Review, session: String?, resume: Bool) -> [String] {
        let account = review.registration
        var args = options + ["-p", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
            "--replay-user-messages", "--strict-mcp-config", "--permission-mode", "dontAsk",
            "--permission-prompts", "none", "--no-chrome", "--tools", "", "--model", account.model.rawValue,
            "--system-prompt", review.instruction, "--prompt-suggestions", "false"]
        if !account.effort.isEmpty { args += ["--effort", account.effort] }
        if let session {
            args += ["--disable-slash-commands", "--include-partial-messages", resume ? "--resume" : "--session-id", session]
        } else {
            args += ["--no-session-persistence"]
        }
        return args
    }

    package func usage(_ registration: Registration) throws -> Usage {
        guard registration.reviewer == .claude, try identify(registration.login.binary) == registration.login else { throw Self.changed }
        let child = try Child(registration.login.binary, Self.arguments(Review(registration), session: nil, resume: false),
                              at: home, environment: Self.environment)
        defer { child.stop() }
        let channel = Channel(child: child, session: nil, registration: registration)
        try channel.initialize()
        try child.send(["type": "user", "message": ["role": "user", "content": "/usage"]])
        let deadline = ContinuousClock.now + .seconds(25)
        var report: Object?
        var initialized = false
        while true {
            let event = try child.event(until: deadline)
            switch event["type"] as? String {
            case "system" where event["subtype"] as? String == "init":
                try channel.verify(event)
                initialized = true
            case "assistant": report = event["usage_report"] as? Object
            case "result":
                guard initialized, event["subtype"] as? String == "success", event["num_turns"] as? Int == 0,
                      let report else { throw Failure("利用枠の取得に失敗しました。") }
                return try Usage(report: report)
            default: continue
            }
        }
    }

    func connect(_ review: Review, id: String, session: String, resume: Bool) throws -> Channel {
        guard review.registration.reviewer == .claude, UUID(uuidString: id) != nil, UUID(uuidString: session) != nil,
              review.sessionConfirmed == resume else { throw Channel.mismatch }
        let path = home + "/review-" + id
        if !resume {
            if mkdir(path, 0o700) != 0 && errno != EEXIST { throw Failure.permissions }
        }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o777 == 0o700, info.st_uid == geteuid() else { throw Failure.permissions }
        let history = resume ? try VerifiedSession(review, session: session, directory: path) : nil
        let process = try Child(review.registration.login.binary, Self.arguments(review, session: session, resume: resume),
                                at: path, environment: Self.environment)
        let channel = Channel(child: process, session: session, registration: review.registration)
        try channel.initialize(history: history)
        return channel
    }
}

// This is the 2.1.354 native CLI's local JSONL layout. Never enumerate projects or
// search by title. An unknown layout, missing file or foreign turn blocks resume.
struct VerifiedSession {
    let id: String

    init(_ review: Review, session: String, directory: String,
         projects: String = NSHomeDirectory() + "/.claude/projects") throws {
        guard review.sessionConfirmed, UUID(uuidString: session)?.uuidString.lowercased() == session,
              directory.hasPrefix("/") else { throw Channel.mismatch }
        let slug = directory.replacingOccurrences(of: "[^A-Za-z0-9]", with: "-", options: .regularExpression)
        let path = projects + "/" + slug + "/" + session + ".jsonl"
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Channel.mismatch }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        let limit = 32 * 1024 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o022 == 0,
              info.st_size > 0, info.st_size <= limit, let data = try file.read(upToCount: limit + 1),
              data.count == info.st_size else { throw Channel.mismatch }

        var owner = false
        var previous = 0
        var matched = Set<UUID>()
        for row in data.split(separator: 10) {
            guard let event = try? JSONSerialization.jsonObject(with: row) as? Object,
                  event["sessionId"] as? String == session else { throw Channel.mismatch }
            switch event["type"] as? String {
            case "session-owner":
                guard event["organizationUuid"] as? String == review.registration.login.organization else {
                    throw Channel.mismatch
                }
                owner = true
            case "user":
                guard event["cwd"] as? String == directory, let uuid = event["uuid"] as? String,
                      let key = UUID(uuidString: uuid), let turn = review.turns.first(where: { $0.id == key }),
                      turn.number > previous, turn.delivery != .pending, turn.delivery != .discarded,
                      let message = event["message"] as? Object, message["role"] as? String == "user",
                      let text = message["content"] as? String, text.utf8.elementsEqual(turn.prompt.utf8)
                else { throw Channel.mismatch }
                previous = turn.number
                matched.insert(key)
            default: break
            }
        }
        guard owner, let first = review.turns.first, matched.contains(first.id),
              review.turns.allSatisfy({ $0.answer == nil || matched.contains($0.id) }) else { throw Channel.mismatch }
        id = session
    }
}

final class Channel: Sendable {
    let child: Child
    let session: String?
    let registration: Registration
    let acp: ACP?
    let codex: CodexSession?
    let instruction: String
    static let mismatch = Failure("元の会話または実行条件を照合できません。別の会話には送信しません。")

    init(child: Child, session: String?, registration: Registration, acp: ACP? = nil, instruction: String = "",
         codex: CodexSession? = nil) {
        self.codex = codex
        self.acp = acp
        self.instruction = instruction
        self.child = child
        self.session = session
        self.registration = registration
    }

    func checkSession(_ event: Object) throws {
        if let session, (event["session_id"] as? String)?.lowercased() != session.lowercased() { throw Self.mismatch }
    }

    // Ask the actual process before writing user content. The CLI's init notification
    // arrives only after input, so checking that notification alone would be too late.
    func initialize(history: VerifiedSession? = nil) throws {
        let deadline = ContinuousClock.now + .seconds(20)
        // 2.1.354 may omit ui_invalidate before --resume. Only a verified, exact
        // transcript can stand in for that notification. Still check every emitted ID.
        var seen = session == nil || history?.id == session
        func request(_ subtype: String) throws -> Object {
            let id = UUID().uuidString
            try child.send(["type": "control_request", "request_id": id, "request": ["subtype": subtype]])
            while true {
                let event = try child.event(until: deadline)
                if event["type"] as? String == "system" {
                    try checkSession(event)
                    seen = true
                    continue
                }
                guard let response = event["response"] as? Object, response["request_id"] as? String == id,
                      response["subtype"] as? String == "success", let value = response["response"] as? Object
                else { throw Self.mismatch }
                return value
            }
        }
        let ready = try request("initialize")
        guard ready["claude_code_version"] as? String == "2.1.354",
              ready["current_permission_mode"] as? String == "dontAsk",
              ready["stored_login_organization_uuid"] as? String == registration.login.organization,
              let account = ready["account"] as? Object, account["apiProvider"] as? String == "firstParty",
              account["email"] as? String == registration.login.email else { throw ClaudeCLI.changed }
        var settings = try request("get_settings")
        while settings["served_settings_state"] as? String == "pending", .now < deadline {
            usleep(250_000)
            settings = try request("get_settings")
        }
        guard seen, ["ok", "not_applicable", "none"].contains(settings["served_settings_state"] as? String ?? ""),
              let applied = settings["applied"] as? Object, applied["apiProvider"] as? String == "firstParty",
              applied["model"] as? String == registration.model.rawValue,
              registration.effort.isEmpty || applied["effort"] as? String == registration.effort,
              let effective = settings["effective"] as? Object,
              Set(effective.keys).isSubset(of: ["disableAllHooks", "autoMemoryEnabled", "permissions", "channelsEnabled"]),
              flag(effective["disableAllHooks"], is: true), flag(effective["autoMemoryEnabled"], is: false),
              let permissions = effective["permissions"] as? Object,
              permissions["deny"] as? [String] == ["mcp__*"], permissions.count == 1
        else { throw Failure("指定のモデル・エフォートまたは実行権限を確認できません。契約と組織の設定を確認してください。代替は使いません。") }
    }

    func verify(_ event: Object) throws {
        guard event["model"] as? String == registration.model.rawValue,
              event["apiKeySource"] as? String == "none", flag(event["served_by_anthropic"], is: true),
              event["permissionMode"] as? String == "dontAsk",
              (event["tools"] as? [Any])?.isEmpty == true, (event["mcp_servers"] as? [Any])?.isEmpty == true
        else { throw Self.mismatch }
    }

    func send(_ turn: Turn) throws {
        if let codex { try codex.send(turn); return }
        if let acp {
            guard let session else { throw Self.mismatch }
            try acp.send(turn, session: session, instruction: instruction)
            return
        }
        try child.send(["type": "user", "uuid": turn.id.uuidString.lowercased(), "session_id": session ?? "",
                        "parent_tool_use_id": NSNull(), "message": ["role": "user", "content": turn.prompt]])
    }
}
