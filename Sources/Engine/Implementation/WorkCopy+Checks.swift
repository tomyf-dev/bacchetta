import Bridge
import Darwin
import Foundation

extension WorkCopy {
    // A test is a frozen input selected by the user, never a command from a reply.
    // No scripts, hooks, build manifests or other files from the repository are discovered.
    private static let profile = #"""
    (version 1)
    (deny default)
    (import "system.sb")
    (deny network*)
    (deny process-fork)
    (deny file-write*)
    (allow file-write-data (literal "/dev/null"))
    (allow process-exec (literal (param "TOOL")))
    (allow file-read* (subpath (param "DEV")) (subpath "/usr/lib") (subpath "/System")
        (subpath "/Library/Apple") (subpath (param "COPY")))
    (allow file-read* file-write* (subpath (param "CACHE")))
    (allow signal (target self))
    (allow file-read-metadata)
    (allow file-test-existence (subpath (param "COPY")) (subpath (param "DEV")) (subpath (param "CACHE")))
    """#

    private func testTool(_ path: String, cache: String) throws -> (String, String, [String]) {
        let data = try Child("/usr/bin/xcode-select", ["--print-path"], at: cache,
                             environment: ["PATH": "/usr/bin:/bin"]).collect(limit: 4096, seconds: 3)
        let dev = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        let clt = dev == "/Library/Developer/CommandLineTools"
        guard clt || (dev.hasPrefix("/Applications/Xcode") && dev.hasSuffix(".app/Contents/Developer")),
              URL(fileURLWithPath: dev).resolvingSymlinksInPath().path == dev else { throw Failure.permissions }
        let tool: String
        let args: [String]
        if path.hasSuffix(".swift") {
            let base = clt ? dev : dev + "/Toolchains/XcodeDefault.xctoolchain"
            tool = base + "/usr/bin/swift-frontend"
            let sdk = clt ? dev + "/SDKs/MacOSX.sdk" : dev + "/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
            let inputs = changes.files.keys.filter { $0.hasSuffix(".swift") && $0 != path }.sorted()
            // With multiple sources Swift accepts top-level test statements only in main.swift.
            guard let data = changes.files[path], !inputs.contains(where: {
                ($0 as NSString).lastPathComponent.lowercased() == "main.swift"
            }) else { throw Failure.invalid }
            let driver = cache + "/main.swift"
            try data.write(to: URL(fileURLWithPath: driver), options: .withoutOverwriting)
            args = ["-interpret", "-sdk", sdk, "-module-cache-path", cache, driver] + inputs
        } else {
            guard path.hasSuffix(".py") else { throw Failure.invalid }
            let framework = dev + "/Library/Frameworks/Python3.framework/Versions/Current"
            tool = URL(fileURLWithPath: framework + "/Resources/Python.app/Contents/MacOS/Python")
                .resolvingSymlinksInPath().path
            args = ["-I", "-B", "-S", "-c",
                    "import runpy,sys; sys.path.append('.'); runpy.run_path(sys.argv[1],run_name='__main__')", path]
        }
        guard tool.hasPrefix(dev + "/"), URL(fileURLWithPath: tool).resolvingSymlinksInPath().path == tool,
              FileManager.default.isExecutableFile(atPath: tool) else { throw Failure.permissions }
        return (dev, tool, args)
    }

    func check(_ launch: (() throws -> Child) throws -> Child) -> (TestState, String) {
        guard let path = order.test else { return (.unrun, "テスト指定なし") }
        let temporary = home + "/check-" + UUID().uuidString
        guard mkdir(temporary, 0o700) == 0 else { return (.unknown, "テスト領域を用意できません。") }
        defer { try? FileManager.default.removeItem(atPath: temporary) }
        let code = temporary + "/copy", cache = temporary + "/cache"
        do {
            guard mkdir(code, 0o700) == 0, mkdir(cache, 0o700) == 0 else { throw Failure.permissions }
            // Do not pick up extra files or modules left in the persistent work copy.
            try verify()
            try populate(code)
            let (dev, tool, args) = try testTool(path, cache: cache)
            let options = ["-D", "DEV=" + dev, "-D", "TOOL=" + tool, "-D", "COPY=" + code, "-D", "CACHE=" + cache,
                           "-p", Self.profile, tool] + args
            let child = try launch {
                try Child("/usr/bin/sandbox-exec", options, at: code,
                          environment: ["HOME": cache, "TMPDIR": cache, "LANG": "en_US.UTF-8"])
            }
            defer { child.stop() }
            let code = try child.checkExit()
            try verify()
            // Exit 0 does not show that any test function was called. Never report it as a pass.
            return code == 0 ? (.finished, "終了コード 0。実行されたテストの有無と件数は確認していません。") : (.failed, "終了コード \(code)（起動・構文エラーを含む）")
        } catch {
            return (.unknown, "起動・隔離・正常終了を確認できません。制限は30秒、標準出力64 KiBです。")
        }
    }
}
