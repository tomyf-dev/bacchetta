import Foundation

/// A running menu can outlive its Homebrew keg. Capture the opt path at launch,
/// while we can still verify that it points to this copy of the application.
package struct Installation: Sendable {
    package static let version = "0.8.0"
    package enum Setting: String, Sendable {
        case mcp, hooks
    }

    private static let helper = "Contents/Helpers/bacchetta"
    private static let key = "BacchettaOptApp"
    private static let invalid = Failure("同梱 CLI の場所を確認できません。インストール済みの Bacchetta.app を開き直してください。")
    package let app: URL
    package let home: String
    package let homebrew: Bool
    package var command: String { app.appendingPathComponent(Self.helper).path }

    package init(app: URL, home: String) throws {
        let source = app.resolvingSymlinksInPath()
        let metadata = try Self.metadata(source)
        let location: URL
        if let opt = metadata[Self.key] {
            guard let path = opt as? String, path.hasPrefix("/"), path.hasSuffix("/opt/bacchetta/libexec/Bacchetta.app")
            else { throw Self.invalid }
            location = URL(fileURLWithPath: path, isDirectory: true)
            guard !path.contains("//"), !path.contains("/./"), !path.contains("/../"),
                  location.resolvingSymlinksInPath().path == source.path
            else { throw Self.invalid }
            homebrew = true
        } else {
            location = source
            homebrew = false
        }
        guard home.hasPrefix("/"), [location.path, home].allSatisfy({
            $0.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
        }) else { throw Self.invalid }
        self.app = location
        self.home = home
        _ = try installedVersion()
    }

    private static func metadata(_ url: URL) throws -> [String: Any] {
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              values["CFBundleIdentifier"] as? String == "dev.tomyf.bacchetta",
              values["CFBundleExecutable"] as? String == "BacchettaMenu"
        else { throw invalid }
        return values
    }

    package func installedVersion() throws -> String {
        let target = app.resolvingSymlinksInPath()
        let values = try Self.metadata(target)
        let helper = target.appendingPathComponent(Self.helper)
        guard let version = values["CFBundleShortVersionString"] as? String, !version.isEmpty,
              homebrew ? values[Self.key] as? String == app.path : values[Self.key] == nil,
              helper.resolvingSymlinksInPath().path == helper.path,
              FileManager.default.isExecutableFile(atPath: helper.path),
              (try? helper.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { throw Self.invalid }
        return version
    }

    /// Output is for explicit installation by the user. Never write to CODEX_HOME.
    package func settings(_ kind: Setting) throws -> String {
        _ = try installedVersion()
        switch kind {
        case .mcp:
            func toml(_ value: String) -> String {
                "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"") + "\""
            }
            return """
            [mcp_servers.bacchetta]
            command = \(toml(command))
            env = { BACCHETTA_HOME = \(toml(home)) }
            """
        case .hooks:
            func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            let action = "/usr/bin/env " + quote("BACCHETTA_HOME=" + home) + " " + quote(command) + " hook"
            let handler: [String: Any] = ["type": "command", "command": action, "timeout": 5, "additionalContextLimit": 4096]
            let config: [String: Any] = [
                "UserPromptSubmit": [["hooks": [handler]]],
                "SessionStart": [["matcher": "^(compact|fork|clear)$", "hooks": [handler]] as [String: Any]]
            ]
            let data = try JSONSerialization.data(withJSONObject: ["hooks": config], options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            return String(decoding: data, as: UTF8.self)
        }
    }
}
