import Bridge
import Foundation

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
