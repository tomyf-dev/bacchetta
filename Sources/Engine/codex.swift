import Bridge
import CryptoKit
import Darwin
import Foundation

/// An independently signed-in Codex. The ordinary app's HOME, session store,
/// credentials, CLI settings and MCP servers are never imported.
package struct CodexCLI: ReviewClient {
    let home: String
    package init(home: String) { self.home = home }

    package static let bundled = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
    static let versions = ["0.180.0-alpha.5.1", "0.180.0"]
    static let auth = Failure("作業用の ChatGPT ログインと個人の通常枠を確認してください。普段の Codex には接続しません。")
    static let changed = Failure("登録時の作業用アカウント・契約・CLI と一致しません。")
    static let modelError = Failure("指定した Codex のモデルとエフォートを確認できません。自動切替はしません。")
    static let unavailable = Failure("作業用 Codex の応答を確認できません。ログインと利用枠を確認してください。")

    // macOS enforces the filesystem and process boundary even if CLI tool
    // settings change. The CLI needs its own state and HTTPS for ChatGPT.
    static let profile = #"""
    (version 1)
    (allow default)
    (deny process-fork process-exec)
    (allow process-exec (literal (param "CLI")))
    (deny file-write*)
    (deny file-read-data (regex #"^/.+"))
    (allow file-read-data
        (subpath "/System") (subpath "/usr") (subpath "/Library/Apple")
        (subpath "/private/etc") (subpath "/private/var/db/timezone")
        (subpath "/dev") (literal (param "CLI")))
    (allow file-read-data file-write*
        (literal "/dev/null") (subpath (param "STATE")) (subpath (param "TEMP")))
    (deny file-read-data file-write* (subpath (param "WORK")))
    (deny file-read-data file-write*
        (regex #"/(config\.toml|hooks\.json|AGENTS(\.override)?\.md)$")
        (regex #"/(\.agents|skills|plugins|memories|mcp)(/|$)"))
    """#

    static let arguments = ["app-server", "--stdio", "--forced-login-method", "chatgpt"] +
        ["model_provider=\"openai\"", "cli_auth_credentials_store=\"file\"", "web_search=\"disabled\"",
         "sandbox_mode=\"read-only\"", "approval_policy=\"never\"", "project_doc_max_bytes=0",
         "analytics.enabled=false", "feedback.enabled=false", "check_for_update_on_startup=false"]
        .flatMap { ["-c", $0] } +
        ["shell_tool", "unified_exec", "shell_snapshot", "apply_patch_freeform", "image_generation", "view_image",
         "computer_use", "browser_use", "apps", "plugins", "remote_plugin", "multi_agent", "hooks", "memories",
         "external_agent_memory_import", "code_mode", "code_mode_host", "tool_suggest", "sleep_tool", "goals",
         "daemon_auto_start", "skill_mcp_dependency_install", "mcp_connection_sharing", "model_catalog_lookup",
         "unbounded_connection_retries"]
        .flatMap { ["--disable", $0] }

    struct Paths: Sendable {
        let root: String
        let work: String
        var state: String { root + "/profile" }
        var temp: String { root + "/tmp" }
        var environment: [String: String] {
            ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "HOME": root, "CODEX_HOME": state, "TMPDIR": temp]
        }

        init(home: String, task: String? = nil, resume: Bool = false) throws {
            guard home.hasPrefix("/"), !home.utf8.contains(0),
                  task.map({ UUID(uuidString: $0) != nil }) ?? true else { throw Failure.permissions }
            // Foundation can present /private/tmp as /tmp. Check the actual
            // path components without following links or rewriting the path.
            let fd = Darwin.open(home, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.permissions }
            close(fd)
            root = home + "/codex"
            work = root + "/work" + (task.map { "/" + $0 } ?? "")
            let ordinary = [NSHomeDirectory() + "/.codex", ProcessInfo.processInfo.environment["CODEX_HOME"]]
            for path in ordinary.compactMap({ $0 }) where !path.isEmpty {
                let actual = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                let candidate = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
                guard actual != candidate, !candidate.hasPrefix(actual + "/"), !actual.hasPrefix(candidate + "/") else {
                    throw Failure.permissions
                }
            }
            for path in [home, root, state, temp, root + "/work"] + (task == nil ? [] : [work]) {
                if path != home && !resume && mkdir(path, 0o700) != 0 && errno != EEXIST { throw Failure.permissions }
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
                      info.st_mode & 0o7777 == 0o700 else { throw Failure.permissions }
            }
            // Never follow a link to the ordinary profile, even for login.
            for leaf in ["auth.json", "sessions", "state_5.sqlite"] {
                var info = stat()
                if lstat(state + "/" + leaf, &info) != 0 {
                    guard errno == ENOENT else { throw Failure.permissions }
                    continue
                }
                let directory = leaf == "sessions"
                guard info.st_uid == geteuid(), info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
                      directory || info.st_nlink == 1, info.st_mode & 0o022 == 0,
                      leaf != "auth.json" || info.st_mode & 0o077 == 0 else { throw Failure.permissions }
            }
        }

        func launch(_ binary: String, _ arguments: [String]) throws -> Child {
            let args = ["-D", "CLI=" + binary, "-D", "STATE=" + state, "-D", "TEMP=" + temp, "-D", "WORK=" + work,
                        "-p", CodexCLI.profile, binary] + arguments
            return try Child("/usr/bin/sandbox-exec", args, at: work, environment: environment)
        }
    }

    func open(_ path: String, task: String? = nil, resume: Bool = false) throws -> CodexServer {
        let paths = try Paths(home: home, task: task, resume: resume)
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw Failure.invalid }
        var binary = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        // The desktop bin/codex is a shell wrapper. Verify and run its native
        // sibling directly, never execute an unverified launcher.
        if binary.hasSuffix("/codex-cli/bin/codex") {
            binary = String(binary.dropLast("/bin/codex".count)) + "/CodexCLI.app/Contents/MacOS/codex"
        }
        let requirement = #"identifier "codex" and anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2""#
        do {
            _ = try Child("/usr/bin/codesign", ["--verify", "--strict", "-R=" + requirement, binary],
                          at: paths.work, environment: paths.environment).collect()
            let version = try paths.launch(binary, ["--version"]).collect(limit: 1024)
            let line = String(decoding: version, as: UTF8.self).trimmingCharacters(in: .newlines)
            guard Self.versions.contains(where: { line == "codex-cli " + $0 }) else { throw Failure.invalid }
        } catch {
            throw Failure("署名付き Codex 0.180.0 または同梱版 0.180.0-alpha.5.1 と macOS の実行制限を確認してください。")
        }
        return try CodexServer(child: paths.launch(binary, Self.arguments), binary: binary, paths: paths)
    }

    package struct Choices: Sendable {
        package let login: Login
        package let options: [Model: [String]]
    }

    // Only the menu can request this flow. The transient OAuth URL stays in
    // memory and is never a setting, MCP result, diagnostic or task message.
    package final class SignIn: Sendable {
        private let child: Child
        private let id: String
        package let url: URL

        init(_ server: CodexServer) throws {
            child = server.child
            let response = try server.request("account/login/start", ["type": "chatgpt"])
            guard response["type"] as? String == "chatgpt",
                  let loginID = response["loginId"] as? String, !loginID.isEmpty,
                  let address = response["authUrl"] as? String,
                  let url = URL(string: address), url.scheme == "https", url.host == "auth.openai.com",
                  url.user == nil, url.password == nil, url.port == nil else { throw CodexCLI.auth }
            self.id = loginID
            self.url = url
        }

        package func cancel() {
            try? child.send(["id": UUID().uuidString, "method": "account/login/cancel", "params": ["loginId": id]])
            child.stop()
        }

        package func finish() throws {
            defer { child.finish() }
            let deadline = ContinuousClock.now + .seconds(300)
            while true {
                let event = try child.event(until: deadline)
                guard event["id"] == nil else { throw CodexCLI.auth }
                guard event["method"] as? String == "account/login/completed" else { continue }
                guard let params = event["params"] as? Object, params["loginId"] as? String == id,
                      flag(params["success"], is: true) else { throw CodexCLI.auth }
                return
            }
        }
    }

    package func signIn(_ path: String) throws -> SignIn {
        try SignIn(open(path))
    }

    package func identify(_ path: String) throws -> Choices {
        let server = try open(path)
        defer { server.child.finish() }
        let (login, _) = try server.account()
        return try Choices(login: login, options: server.catalog())
    }

    package func usage(_ registration: Registration) throws -> Usage {
        guard registration.reviewer == .codex else { throw Failure.invalid }
        let server = try open(registration.login.binary)
        defer { server.child.finish() }
        let (login, usage) = try server.account()
        guard login == registration.login else { throw Self.changed }
        return usage
    }

    func connect(_ review: Review, id: String, session: String, resume: Bool) throws -> Channel {
        let account = review.registration
        guard account.reviewer == .codex, review.sessionConfirmed == resume else { throw Channel.mismatch }
        let server = try open(account.login.binary, task: id, resume: resume)
        return try server.authorizedChannel(review, session: resume ? session : nil)
    }
}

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
