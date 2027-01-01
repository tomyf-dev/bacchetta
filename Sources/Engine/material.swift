import Bridge
import Darwin
import Foundation

package struct Material: Codable, Equatable, Sendable {
    package enum Kind: String, Codable, Sendable { case file = "資料", diff = "未コミット差分", target = "変更可", addition = "新規作成可", test = "テスト・変更不可" }
    package let kind: Kind
    package let path: String
    package let content: String
    private static let invalid = Failure("資料を固定できません。許可フォルダ・相対パス・形式・容量・機密情報を確認してください。")
    // Check recognizable credentials in every channel, including reviews and replies.
    private static let credentialPattern = #"(?i)(?:-----BEGIN (?:[a-z0-9-]+ )*PRIVATE KEY|(?:gh[pousr]_|github_pat_|sk-(?:ant-)?|xox[baprs]-|AKIA|xai-)[a-z0-9_-]{12,}|(?:ya29\.|AIza)[\w-]{15,}|eyJ[\w-]{10,}\.[\w-]+\.[\w-]+|bearer\s+\S{6,}|://[^/\s]+:[^/\s]+@)"#
    private static let assignment = try? NSRegularExpression(
        pattern: #"(?i)(password|passwd|private[_-]?key|api[_-]?key|secret|token|authorization|cookie)["']?\s*(?::\s*\w+\??\s*(?==))?([:=])(?!=)\s*(?=("[^"\r\n]*"|'[^'\r\n]*'|[^\s,;}]+))"#)

    private static func hasCredentialValue(_ text: String) -> Bool {
        guard let assignment else { return true }
        let source = text as NSString
        for match in assignment.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let value = source.substring(with: match.range(at: 3))
            // Declarations, argument labels and generated IDs are not credential literals.
            // Quoted values and recognizable credentials never get these exceptions.
            if !value.hasPrefix("\"") && !value.hasPrefix("'") {
                let word = String(value.prefix { !",)]};".contains($0) })
                if ["true", "false", "null"].contains(word) { continue }
                if source.substring(with: match.range(at: 2)) == ":",
                   ["UUID", "String", "String?", "UUID?", source.substring(with: match.range(at: 1))].contains(word) {
                    continue
                }
                if value.hasPrefix("UUID()") || (value.hasPrefix("String(") && !value.contains("\"") && !value.contains("'")) { continue }
                let start = match.range.location
                if start >= 4, ["let ", "var "].contains(source.substring(with: NSRange(location: start - 4, length: 4))),
                   word.range(of: #"^[a-zA-Z_]\w*(?:\.[a-zA-Z_]\w*)+$"#, options: .regularExpression) != nil { continue }
            }
            if value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).utf8.count >= 4 { return true }
        }
        return false
    }

    static func validateText(_ text: String) throws {
        guard !text.unicodeScalars.contains(where: {
            ($0.value < 32 && ![9, 10, 13].contains($0.value)) || (0x202a...0x202e).contains($0.value)
                || (0x2066...0x2069).contains($0.value)
        }), text.range(of: credentialPattern, options: .regularExpression) == nil, !hasCredentialValue(text) else {
            throw Failure("機密情報らしき文字列または制御文字を含むため拒否しました。")
        }
    }

    // Refuse sensitive code verbatim. Redacting a patch would silently change its meaning.
    static func validateShareable(_ text: String) throws {
        try validateText(text)
        guard text.range(of: #"(?i)(?:/(?:users|home)/[^\s/]+|(?<![\w.+-])[\w.+-]+@[\w.-]+\.\w+)"#,
                         options: .regularExpression) == nil else {
            throw Failure("メールアドレス、個人のパス、認証情報は保存できません。")
        }
    }

    static func validateRoot(_ root: String) throws {
        guard root.hasPrefix("/"), root != "/", root != NSHomeDirectory(),
              !root.contains("\0"), !root.contains("//"), !root.hasSuffix("/"),
              !root.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              !(root as NSString).lastPathComponent.hasPrefix(".")
        else { throw invalid }
        let fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        close(fd)
    }

    static func capture(_ args: [String: String], root: String?, home: String) throws -> [Material] {
        var items = [Material]()
        for (key, kind) in [("files", Kind.file), ("diff", Kind.diff)] {
            guard let paths = args[key] else { continue }
            guard let root, paths.utf8.count <= 4096 else { throw invalid }
            try validateRoot(root)
            guard !home.hasPrefix(root + "/"), home != root, !root.hasPrefix(home + "/") else { throw invalid }
            for path in paths.components(separatedBy: "\n") {
                guard items.count < 12, !items.contains(where: { $0.path == path && $0.kind == kind }) else { throw invalid }
                do { items.append(try read(kind, path, root: root, home: home)) }
                catch { throw invalid }
            }
        }
        return items
    }

    package func comparison(root: String, home: String) -> String {
        if kind == .addition {
            if let (source, _) = try? Original.capture(root, path), source.file == nil { return "新規作成予定" }
            return "競合の可能性あり"
        }
        let sourceKind: Kind = kind == .diff ? .diff : .file
        guard let now = try? Self.read(sourceKind, path, root: root, home: home, comparing: true) else {
            return "現在は比較できません"
        }
        return now.content.utf8.elementsEqual(content.utf8) ? "現在と一致" : "現在と異なります"
    }

    // A linked worktree is valid only with an exact backlink from its private admin directory.
    private static func gitDirectory(_ root: String) throws -> String {
        func line(_ path: String) throws -> String {
            let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw invalid }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_uid == geteuid(), info.st_size < 4096,
                  let data = try file.read(upToCount: 4096), let text = String(data: data, encoding: .utf8),
                  !text.contains("\0") else { throw invalid }
            return text.trimmingCharacters(in: .newlines)
        }
        let marker = root + "/.git"
        var directory = marker
        var common = marker
        var info = stat()
        guard lstat(marker, &info) == 0 else { throw invalid }
        if info.st_mode & S_IFMT == S_IFREG {
            let target = try line(marker)
            guard target.hasPrefix("gitdir: /") else { throw invalid }
            directory = String(target.dropFirst(8))
            let parent = (directory as NSString).deletingLastPathComponent
            common = (parent as NSString).deletingLastPathComponent
            guard parent.hasSuffix("/.git/worktrees"), !directory.split(separator: "/").contains(".."),
                  try line(directory + "/gitdir") == marker, try line(directory + "/commondir") == "../.."
            else { throw invalid }
        }
        for path in [directory, common + "/objects", common + "/refs"] {
            let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw invalid }
            close(fd)
        }
        return directory
    }

    static func validatePath(_ path: String) throws {
        try validateText(path)
        let components = path.components(separatedBy: "/")
        let suffix = (path as NSString).pathExtension.lowercased()
        let allowed = "md txt swift py rs go c cpp h hpp ts tsx js jsx css html java kt rb sql sh json yaml yml toml xml csv"
        guard allowed.split(separator: " ").contains(Substring(suffix)), path.utf8.count <= 512,
              !components.contains(where: { $0.isEmpty || $0.hasPrefix(".") || $0.hasPrefix("-") }),
              path.range(of: #"(?i)[\\:*?\[\]@\p{C}]|credential|secret|password|token|id_rsa|private.?key|auth\.json"#,
                         options: .regularExpression) == nil else { throw invalid }
    }

    private static func read(_ kind: Kind, _ path: String, root: String, home: String, comparing: Bool = false) throws -> Material {
        try validateRoot(root)
        try validatePath(path)
        let fd = open(root + "/" + path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        let data: Data?
        let executable: Bool
        if fd < 0 {
            guard errno == ENOENT && kind == .diff else { throw invalid }
            data = nil
            executable = false
        } else {
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_size <= 131_072 else { throw invalid }
            executable = info.st_mode & S_IXUSR != 0
            data = try file.read(upToCount: 131_073) ?? Data()
            guard data?.count == Int(info.st_size) else { throw invalid }
        }

        func checked(_ bytes: Data) throws -> String {
            guard let value = String(data: bytes, encoding: .utf8) else { throw invalid }
            try validateText(value)
            return value
        }
        let current = try data.map(checked)
        if kind == .file {
            guard let current else { throw invalid }
            return Material(kind: kind, path: path, content: current)
        }

        // Never run diff, checkout, status, smudge filters or textconv in the source repository.
        let directory = try gitDirectory(root)
        let env = ["PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1",
                   "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_NO_REPLACE_OBJECTS": "1",
                   "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": "", "GIT_TERMINAL_PROMPT": "0"]
        func git(_ command: [String], allow: [Int32] = [0]) throws -> Data {
            try Child("/usr/bin/git", ["--git-dir=" + directory, "--work-tree=" + root, "--no-optional-locks",
                       "--literal-pathspecs", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                       "-c", "core.untrackedCache=false"] + command, at: home, environment: env)
                .collect(seconds: 2, allow: allow)
        }
        struct Snapshot {
            let mode: String
            let text: String
        }
        func blob(_ args: [String], stage: Bool) throws -> Snapshot? {
            let entry = try git(args + ["--", path])
            if entry.isEmpty { return nil }
            let parts = try checkedWithoutNull(entry).components(separatedBy: "\t")
            guard parts.count == 2, parts[1] == path else { throw invalid }
            let meta = parts[0].split(separator: " ")
            guard meta.count == 3, ["100644", "100755"].contains(meta[0]),
                  stage ? meta[2] == "0" : meta[1] == "blob" else { throw invalid }
            let oid = meta[stage ? 1 : 2]
            guard [40, 64].contains(oid.count), oid.allSatisfy(\.isHexDigit) else { throw invalid }
            return try Snapshot(mode: String(meta[0]), text: checked(git(["cat-file", "blob", String(oid)])))
        }
        func checkedWithoutNull(_ entry: Data) throws -> String {
            guard entry.last == 0 else { throw invalid }
            return try checked(entry.dropLast())
        }

        let hasHead = !(try git(["rev-parse", "--verify", "--quiet", "HEAD"], allow: [0, 1]).isEmpty)
        let base = hasHead ? try blob(["ls-tree", "-z", "HEAD"], stage: false) : nil
        let staged = try blob(["ls-files", "--stage", "-z"], stage: true)
        // core.fileMode affects the working tree only. Preserve explicit index changes.
        let tracksMode = try git(["config", "--bool", "--default", "true", "--get", "core.fileMode"]) == Data("true\n".utf8)
        let mode = tracksMode ? (executable ? "100755" : "100644") : (staged?.mode ?? "100644")
        let working = current.map { Snapshot(mode: mode, text: $0) }
        if base == nil && staged == nil {
            guard try git(["ls-files", "--others", "--exclude-standard", "-z", "--", path]) == Data((path + "\0").utf8) else { throw invalid }
        }

        let temp = home + "/" + UUID().uuidString
        guard mkdir(temp, 0o700) == 0 else { throw invalid }
        defer { try? FileManager.default.removeItem(atPath: temp) }
        func difference(_ before: Snapshot?, _ after: Snapshot?, _ title: String) throws -> String {
            var modes = ""
            switch (before?.mode, after?.mode) {
            case (let old?, let new?) where old != new: modes = "old mode \(old)\nnew mode \(new)\n"
            case (nil, let new?): modes = "new file mode \(new)\n"
            case (let old?, nil): modes = "deleted file mode \(old)\n"
            default: break
            }
            let old = Data((before?.text ?? "").utf8), new = Data((after?.text ?? "").utf8)
            if old == new, (before == nil) == (after == nil) {
                return modes.isEmpty ? "" : title + "\n" + modes
            }
            try old.write(to: URL(fileURLWithPath: temp + "/a"))
            try new.write(to: URL(fileURLWithPath: temp + "/b"))
            let output = try Child("/usr/bin/diff", ["-u", "-L", before == nil ? "/dev/null" : "a/" + path,
                "-L", after == nil ? "/dev/null" : "b/" + path, "a", "b"], at: temp, environment: env)
                .collect(seconds: 2, allow: [0, 1])
            return title + "\n" + modes + (output.isEmpty ? (before == nil ? "空ファイル追加\n" : "空ファイル削除\n") : try checked(output))
        }
        let result = try difference(base, staged, "ステージ済み") + difference(staged, working, "未ステージ")
        guard comparing || !result.isEmpty, result.utf8.count <= 131_072 else { throw invalid }
        return Material(kind: kind, path: path, content: result)
    }
}
