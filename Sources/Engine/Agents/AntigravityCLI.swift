import Bridge
import Darwin
import Foundation

/// Only the explicitly registered, signed Google CLI may open a review.
package struct AntigravityCLI: ReviewClient {
    let home: String
    package init(home: String) { self.home = home }

    static let authError = Failure("Antigravity の Google OAuth ログインと契約を確認してください。")
    static let changed = Failure("登録した Antigravity のログイン・プラン・CLI と一致しません。")
    private static let settingsError = Failure("agy の設定を確認できません。追加クレジット、独自プロバイダー、実行設定は使用できません。")
    private static let state = NSHomeDirectory() + "/.gemini/antigravity-cli"
    private static let options = ["acp", "--disable-telemetry", "--sandbox", "--log-file", "/dev/null",
                                  "--include-default-customizations=false", "--agent", "bacchetta-review"]
    private static let agent = """
    ---
    name: bacchetta-review
    description: Static review of supplied material
    mainAgent: true
    subagent: false
    tools: []
    excludeDefaultComponents: true
    model: inherit
    ---
    Review only the text given by the user. Never call tools.
    """

    // The CLI's tool preferences are not a security boundary. Do not inherit an
    // interactive environment, start subprocesses or expose a project as the cwd.
    private static let profile = #"""
    (version 1)
    (allow default)
    (deny process-fork)
    (deny process-exec)
    (allow process-exec (literal (param "CLI")))
    (deny file-write*)
    (deny file-read-data (regex #"^/.+"))
    (allow file-read-data
       (subpath "/System") (subpath "/usr") (subpath "/Library/Apple")
       (subpath "/private/etc") (subpath "/private/var/db/timezone")
       (subpath "/dev") (literal (param "CLI")))
    (allow file-read-data file-write*
       (literal "/dev/null") (subpath (param "STATE")) (subpath (param "WORK")))
    (deny file-read-data (subpath (string-append (param "STATE") "/plugin_bin"))
       (subpath (string-append (param "STATE") "/mcp")))
    (deny file-write* (literal (string-append (param "STATE") "/settings.json"))
        (subpath (string-append (param "WORK") "/.agents")))
    """#

    static func environment(_ directory: String) -> [String: String] {
        ["HOME": NSHomeDirectory(), "USER": NSUserName(), "PATH": "/usr/bin:/bin",
         "LANG": "en_US.UTF-8", "TMPDIR": directory]
    }

    static func launch(_ binary: String, _ arguments: [String], at directory: String) throws -> Child {
        let args = ["-D", "CLI=" + binary, "-D", "STATE=" + state, "-D", "WORK=" + directory,
                    "-p", profile, binary] + arguments
        return try Child("/usr/bin/sandbox-exec", args, at: directory, environment: environment(directory))
    }

    static func verify(_ path: String, at directory: String) throws -> String {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw authError }
        let binary = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let requirement = #"identifier "cli" and anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV""#
        do {
            _ = try Child("/usr/bin/codesign", ["--verify", "--strict", "-R=" + requirement, binary],
                          at: directory, environment: environment(directory)).collect()
            let data = try launch(binary, ["--version"], at: directory).collect()
            guard String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines) == "1.6.7"
            else { throw Failure.invalid }
        } catch {
            throw Failure("署名付きの公式 Antigravity CLI 1.6.7 と macOS の実行制限を確認してください。")
        }
        return binary
    }

    static func email(_ data: Data) throws -> String {
        let line = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        let start = "Signed in as ", end = " (Google OAuth)."
        guard line.hasPrefix(start), line.hasSuffix(end) else { throw authError }
        let address = String(line.dropFirst(start.count).dropLast(end.count))
        guard address.utf8.count <= 320, address.range(of: #"^[^\s@<>]+@[^\s@<>]+$"#, options: .regularExpression) != nil
        else { throw authError }
        try Material.validateText(address)
        return address
    }

    private static func identity(_ binary: String, at directory: String) throws -> String {
        guard let data = try? launch(binary, ["login", "--status"], at: directory).collect(limit: 4096) else {
            throw authError
        }
        return try email(data)
    }

    // A missing useG1Credits setting in this version defaults to off. Do not
    // infer the billing route from a positive percentage or a model name.
    static func creditsDisabled(at path: String = state + "/settings.json") throws -> Bool {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        if fd < 0, errno == ENOENT { return true }
        guard fd >= 0 else { throw settingsError }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0, info.st_nlink == 1, info.st_size <= 524_288,
              let data = try file.read(upToCount: 524_289), data.count == info.st_size,
              let fields = try? JSONSerialization.jsonObject(with: data) as? Object,
              Set(fields.keys).isSubset(of: ["title", "trustedWorkspaces", "useG1Credits"])
        else { throw settingsError }
        return fields["useG1Credits"] == nil || flag(fields["useG1Credits"], is: false)
    }

    private func scratch<T>(_ body: (String) throws -> T) throws -> T {
        let path = home + "/check-" + UUID().uuidString
        guard mkdir(path, 0o700) == 0 else { throw Failure.permissions }
        defer { try? FileManager.default.removeItem(atPath: path) }
        return try body(path)
    }

    private static func prepare(_ directory: String, implementing: Bool = false) throws {
        let path = directory + "/.agents/agents"
        for folder in [directory, directory + "/.agents", path] {
            if mkdir(folder, 0o700) != 0 && errno != EEXIST { throw Failure.permissions }
            let fd = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.permissions }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700
            else { throw Failure.permissions }
        }
        let agent = implementing ? Self.agent
            .replacingOccurrences(of: "Static review of supplied material", with: "Propose textual edits to supplied material")
            .replacingOccurrences(of: "Review only the text given by the user.", with: "Return only requested changes as text.")
            : Self.agent
        let file = path + "/bacchetta-review.md"
        let fd = open(file, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        if fd >= 0 {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: Data(agent.utf8))
            try handle.close()
        } else {
            guard errno == EEXIST else { throw Failure.permissions }
            let existing = open(file, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
            guard existing >= 0 else { throw Failure.permissions }
            let handle = FileHandle(fileDescriptor: existing, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(existing, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_nlink == 1, info.st_mode & 0o777 == 0o600,
                  try handle.read(upToCount: agent.utf8.count + 1) == Data(agent.utf8) else { throw Failure.permissions }
        }
    }

    package func identify(_ path: String) throws -> Login {
        try scratch { folder in
            try Self.prepare(folder)
            let binary = try Self.verify(path, at: folder)
            let email = try Self.identity(binary, at: folder)
            _ = try Self.creditsDisabled()
            let acp = try ACP(child: Self.launch(binary, Self.options, at: folder), directory: folder)
            defer { acp.child.stop() }
            let session = try acp.open()
            try acp.close(session.id)
            guard try Self.identity(binary, at: folder) == email else { throw Self.changed }
            return Login(binary: binary, email: email, organization: session.tierID, plan: session.plan)
        }
    }

    package func usage(_ registration: Registration) throws -> Usage {
        try scratch { folder in
            let account = registration.login
            let binary = try Self.verify(account.binary, at: folder)
            guard registration.reviewer == .agy, binary == account.binary,
                  try Self.identity(binary, at: folder) == account.email else { throw Self.changed }
            let disabled = try Self.creditsDisabled()
            guard let report = try? Self.launch(binary, ["usage", "--json"], at: folder).collect(seconds: 25),
                  let object = try? JSONSerialization.jsonObject(with: report) as? Object
            else { throw Failure("Antigravity の利用枠を取得できません。") }
            guard try Self.identity(binary, at: folder) == account.email,
                  try Self.creditsDisabled() == disabled else { throw Self.changed }
            return try Usage(antigravity: object, creditsDisabled: disabled)
        }
    }

    func connect(_ review: Review, id: String, session: String, resume: Bool) throws -> Channel {
        let account = review.registration
        guard account.reviewer == .agy, review.sessionConfirmed == resume,
              UUID(uuidString: id) != nil, UUID(uuidString: session) != nil else { throw Channel.mismatch }
        let folder = home + "/review-" + id
        try Self.prepare(folder, implementing: review.order != nil)
        let binary = account.login.binary
        guard try Self.verify(binary, at: folder) == binary, try Self.creditsDisabled(),
              try Self.identity(binary, at: folder) == account.login.email else { throw Self.changed }
        let acp = try ACP(child: Self.launch(binary, Self.options, at: folder), directory: folder)
        let connection = try acp.connect(review, resume: resume ? session : nil)
        guard try Self.identity(binary, at: folder) == account.login.email, try Self.creditsDisabled()
        else { throw Self.changed }
        return connection
    }
}
