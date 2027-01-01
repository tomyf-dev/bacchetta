import Bridge
import Darwin
import Foundation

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
