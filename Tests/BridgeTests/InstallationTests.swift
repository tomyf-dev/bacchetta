import Bridge
import Foundation
import Testing

final class InstallationTests {
    private let files = FileManager.default
    private let root = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString, isDirectory: true)
    private var opt: URL { root.appendingPathComponent("opt/bacchetta") }
    private var stable: URL { opt.appendingPathComponent("libexec/Bacchetta.app") }
    private var home: String { root.appendingPathComponent("test data").path }

    init() throws {
        try files.createDirectory(at: opt.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    deinit { try? files.removeItem(at: root) }

    private func bundle(_ version: String, marker: String? = nil) throws -> URL {
        let app = root.appendingPathComponent(version + "/libexec/Bacchetta.app")
        let helper = app.appendingPathComponent("Contents/Helpers/bacchetta")
        try files.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: helper)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        var metadata = ["CFBundleIdentifier": "dev.tomyf.bacchetta", "CFBundleExecutable": "BacchettaMenu",
                        "CFBundleShortVersionString": version]
        metadata["BacchettaOptApp"] = marker
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        return app
    }

    @Test func bothSettingsStayStableWhenTheOldVersionIsRemoved() throws {
        let first = try bundle("1.0.0", marker: stable.path)
        try files.createSymbolicLink(at: opt, withDestinationURL: root.appendingPathComponent("1.0.0"))
        let running = try Installation(app: first, home: home)
        let mcp = try running.settings(.mcp)
        let hooks = try running.settings(.hooks)
        #expect(running.homebrew)
        #expect(mcp.contains(stable.path) && hooks.contains(stable.path))
        #expect(try running.installedVersion() == "1.0.0")
        try files.removeItem(at: opt)
        #expect(throws: Failure.self) { try running.settings(.mcp) }
        _ = try bundle("1.1.0", marker: stable.path)
        try files.createSymbolicLink(at: opt, withDestinationURL: root.appendingPathComponent("1.1.0"))
        try files.removeItem(at: root.appendingPathComponent("1.0.0"))
        let reopened = try Installation(app: stable, home: home)
        #expect(try running.installedVersion() == "1.1.0")
        for app in [running, reopened] {
            #expect(try app.settings(.mcp) == mcp)
            #expect(try app.settings(.hooks) == hooks)
        }
    }

    @Test func neverPickAnotherCopyOrTheFirstCLIOnPath() throws {
        let direct = try bundle("1.0.0")
        try files.createSymbolicLink(at: opt, withDestinationURL: root.appendingPathComponent("1.0.0"))
        let local = try Installation(app: direct, home: home)
        #expect(!local.homebrew)
        #expect(local.command == direct.resolvingSymlinksInPath().path + "/Contents/Helpers/bacchetta")
        let moved = try bundle("2.0.0", marker: stable.path)
        #expect(throws: Failure.self) { try Installation(app: moved, home: self.home) }
        let foreign = try bundle("3.0.0", marker: root.path)
        #expect(throws: Failure.self) { try Installation(app: foreign, home: self.home) }
        try files.removeItem(atPath: local.command)
        try files.createSymbolicLink(atPath: local.command, withDestinationPath: "/usr/bin/true")
        #expect(throws: Failure.self) { try local.settings(.hooks) }
        #expect(throws: Failure.self) { try local.settings(.mcp) }
    }

    @Test func escapesLocalPathsAndRejectsMultilineInput() throws {
        let app = try bundle("1.0.0")
        let special = home + "/it's \"local\"\\data"
        let install = try Installation(app: app, home: special)
        let mcp = try install.settings(.mcp)
        #expect(mcp.contains("it's \\\"local\\\"\\\\data"))
        let json = try JSONSerialization.jsonObject(with: Data(install.settings(.hooks).utf8))
        let events = try #require((json as? [String: Any])?["hooks"] as? [String: [[String: Any]]])
        #expect(Set(events.keys) == ["SessionStart", "UserPromptSubmit"])
        for groups in events.values {
            let handlers = try #require(groups.first?["hooks"] as? [[String: Any]])
            let command = try #require(handlers.first?["command"] as? String)
            #expect(command.contains("it'\\''s \"local\"\\data"))
            #expect(command.hasSuffix("'\(install.command)' hook"))
        }
        #expect(throws: Failure.self) { try Installation(app: app, home: self.home + "\nextra") }
        #expect(!files.fileExists(atPath: home))
    }
}
