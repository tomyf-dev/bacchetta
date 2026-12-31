import Bridge
import CryptoKit
import Darwin
import Foundation

/// Read only the signed-in xAI OIDC entry. The key lives for one billing
/// request and is never encoded in a registration, prompt or task.
struct GrokAccount {
    let email: String
    let identifier: String
    private let user: String
    private let team: String
    private let token: String
    static let path = NSHomeDirectory() + "/.grok/auth.json"
    static let invalid = Failure("Grok Build 1.0.122 の xAI ログインが必要です。期限とファイルの権限を確認してください。")

    static func read() throws -> Self {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_mode & 0o077 == 0, info.st_size <= 524_288,
              let data = try? handle.read(upToCount: 524_289), data.count == info.st_size,
              let auth = try? JSONSerialization.jsonObject(with: data) as? Object else { throw invalid }
        return try Self(auth)
    }

    init(_ entries: Object, now: Date = Date()) throws {
        let issuer = "https://auth.x.ai"
        let rows = entries.filter { $0.key.hasPrefix(issuer + "::") }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard rows.count == 1, let (source, value) = rows.first, let row = value as? Object,
              let client = row["oidc_client_id"] as? String, !client.isEmpty,
              source == issuer + "::" + client, row["oidc_issuer"] as? String == issuer,
              row["auth_mode"] as? String == "oidc", let raw = row["expires_at"] as? String,
              let expiry = fractional.date(from: raw) ?? ISO8601DateFormatter().date(from: raw),
              expiry.timeIntervalSince(now) > 300,
              let key = row["key"] as? String, key.utf8.count <= 32_768,
              key.range(of: #"^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
              let user = row["user_id"] as? String, Call.validID(user),
              let team = row["team_id"] as? String, Call.validID(team),
              let address = row["email"] as? String, address.utf8.count <= 320,
              address.range(of: #"^[^\s@<>]+@[^\s@<>]+$"#, options: .regularExpression) != nil
        else { throw Self.invalid }
        try Material.validateText(address)
        self.user = user
        self.team = team
        email = address
        token = key
        identifier = "grok-" + Data(SHA256.hash(data: Data((user + "\0" + team).utf8))).base64EncodedString()
    }

    func matches(_ login: Login) -> Bool {
        identifier == login.organization && email == login.email
    }

    func login(_ meta: Object, binary: String) throws -> Login {
        guard meta["email"] as? String == email, meta["team_id"] as? String == team,
              meta["auth_mode"] as? String == "Oidc", flag(meta["backend_billed"], is: false),
              flag(meta["is_team_principal"], is: false), flag(meta["is_organization_principal"], is: false),
              meta["gate"] == nil || meta["gate"] is NSNull,
              let plan = meta["subscription_tier"] as? String,
              ["SuperGrok Lite", "SuperGrok", "SuperGrok Heavy"].contains(plan)
        else { throw GrokCLI.changed }
        return Login(binary: binary, email: email, organization: identifier, plan: plan)
    }

    func usage() throws -> Usage {
        guard let url = URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits") else { throw Failure.invalid }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("xai-grok-cli", forHTTPHeaderField: "X-XAI-Token-Auth")
        request.setValue(user, forHTTPHeaderField: "x-userid")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try Usage(grok: RestrictedGET.request(request))
    }
}

package struct GrokCLI: ReviewClient {
    let home: String
    package init(home: String) { self.home = home }

    static let changed = Failure("Grok の登録アカウント、契約、CLI または通常のログイン経路と一致しません。")
    static let unsupported = Failure("署名付きの公式 Grok Build 1.0.122 と macOS の実行制限を確認してください。")

    // --tools alone does not constrain this CLI's local tools. Use a fresh
    // profile, explicit denials, no ACP client capabilities and an OS sandbox.
    static let profile = #"""
    (version 1)
    (allow default)
    (deny process-fork process-exec)
    (allow process-exec (literal (param "CLI")))
    (deny file-write*)
    (deny file-read-data (regex #"^/.+"))
    (allow file-read-data
        (subpath "/System") (subpath "/usr/lib") (subpath "/usr/share")
        (subpath "/Library/Apple") (subpath "/private/etc/ssl")
        (subpath "/private/var/db/timezone") (subpath "/private/var/db/dyld")
        (literal "/private/etc/hosts") (literal "/private/etc/resolv.conf")
        (literal "/private/etc/localtime") (subpath "/dev")
        (literal (param "CLI")) (literal (param "LOGIN")) (literal (param "CWD")))
    (allow file-read-data file-write* (literal "/dev/null")
        (subpath (param "WORK")) (subpath (param "SESSIONS")))
    (deny file-write* (literal (param "LOGIN")) (literal (param "ALIAS")))
    """#

    static func environment(_ folder: String) -> [String: String] {
        ["HOME": folder, "GROK_HOME": folder + "/.grok", "PATH": "/usr/bin:/bin",
         "LANG": "en_US.UTF-8", "TMPDIR": folder, "NO_COLOR": "1",
         "GROK_DISABLE_API_KEY_AUTH": "1", "GROK_DISABLE_AUTOUPDATER": "1",
         "GROK_WORKFLOWS": "0", "GROK_CRASH_HANDLER": "0"]
    }

    static func arguments(_ effort: String) -> [String] {
        let denied = ["Read", "Edit", "Write", "Glob", "Grep", "Bash", "Agent", "WebFetch", "WebSearch", "Task", "LS"]
        return ["--no-memory", "--no-subagents", "--tools", "", "--permission-mode", "dontAsk"]
            + denied.flatMap { ["--deny", $0] }
            + ["agent", "--no-leader", "--model", Model.grok47.rawValue, "--reasoning-effort", effort, "stdio"]
    }

    private static func folder(_ path: String, existing: Bool = false) throws {
        if mkdir(path, 0o700) != 0 && !(existing && errno == EEXIST) { throw Failure.permissions }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.permissions }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else { throw Failure.permissions }
    }

    private func verified(_ path: String) throws -> String {
        guard path.hasPrefix("/"), !path.contains("\0") else { throw Self.unsupported }
        let binary = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let requirement = #"identifier "xai-grok-pager" and anchor apple generic and certificate leaf[subject.OU] = "5Y6N3AJ54S""#
        do {
            _ = try Child("/usr/bin/codesign", ["--verify", "--strict", "-R=" + requirement, binary],
                          at: home, environment: Self.environment(home)).collect()
        } catch { throw Self.unsupported }
        return binary
    }

    // Only this job's session directory persists. Do not copy the user's
    // credentials or import any project, MCP server, rule or plugin.
    private func launch(_ binary: String, effort: String, id: String? = nil) throws -> ACP {
        let run = home + "/check-" + UUID().uuidString
        try Self.folder(run)
        let state = id.map { home + "/grok-" + $0 } ?? run
        let directory = state + "/work"
        let sessions = state + "/sessions"
        let alias = run + "/.grok/auth.json"
        let clean: @Sendable () -> Void = { try? FileManager.default.removeItem(atPath: run) }
        do {
            if id != nil { try Self.folder(state, existing: true) }
            try Self.folder(directory, existing: true)
            try Self.folder(sessions, existing: true)
            try Self.folder(run + "/.grok")
            let args = ["-D", "CLI=" + binary, "-D", "LOGIN=" + GrokAccount.path, "-D", "WORK=" + run,
                        "-D", "CWD=" + directory, "-D", "SESSIONS=" + sessions, "-D", "ALIAS=" + alias,
                        "-p", Self.profile, binary]
            let environment = Self.environment(run)
            let version = try Child("/usr/bin/sandbox-exec", args + ["--version"], at: directory,
                                    environment: environment).collect(limit: 1024)
            guard String(decoding: version, as: UTF8.self).hasPrefix("grok 1.0.122 (") else { throw Self.unsupported }
            guard symlink(GrokAccount.path, alias) == 0,
                  symlink(sessions, run + "/.grok/sessions") == 0 else { throw Failure.permissions }
            let child = try Child("/usr/bin/sandbox-exec", args + Self.arguments(effort), at: directory,
                                  environment: environment, cleanup: clean)
            return try ACP(child: child, directory: directory, peer: .grok)
        } catch {
            clean()
            throw error
        }
    }

    package func identify(_ path: String) throws -> Login {
        let binary = try verified(path)
        let account = try GrokAccount.read()
        let acp = try launch(binary, effort: "medium")
        defer { acp.child.stop() }
        let login = try acp.xLogin(account, binary: binary)
        guard try GrokAccount.read().matches(login) else { throw Self.changed }
        return login
    }

    package func usage(_ registration: Registration) throws -> Usage {
        let login = registration.login
        let account = try GrokAccount.read()
        guard registration.reviewer == .grok, try verified(login.binary) == login.binary, account.matches(login)
        else { throw Self.changed }
        let usage = try account.usage()
        guard try GrokAccount.read().matches(login) else { throw Self.changed }
        return usage
    }

    func connect(_ review: Review, id: String, session: String, resume: Bool) throws -> Channel {
        let account = review.registration
        try account.validate()
        let login = account.login
        guard review.isSearch, review.sessionConfirmed == resume, UUID(uuidString: id) != nil,
              UUID(uuidString: session) != nil, try verified(login.binary) == login.binary,
              try GrokAccount.read().matches(login) else { throw Self.changed }
        let acp = try launch(login.binary, effort: account.effort, id: id)
        guard try acp.xLogin(GrokAccount.read(), binary: login.binary) == login else { throw Self.changed }
        let channel = try acp.xConnect(review, resume: resume ? session : nil)
        guard try GrokAccount.read().matches(login) else { throw Self.changed }
        return channel
    }
}
