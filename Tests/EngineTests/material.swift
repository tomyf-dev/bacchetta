import Bridge
@testable import Engine
import Foundation
import Testing

@Test func snapshotsAndGitSafety() throws {
    let directory = "/private/tmp/" + UUID().uuidString
    let root = directory + "/project"
    let home = directory + "/data"
    let manager = FileManager.default
    try manager.createDirectory(atPath: root, withIntermediateDirectories: true)
    defer { try? manager.removeItem(atPath: directory) }
    let paths = try Paths(directory: home)
    let store = try Store(paths)
    let login = Login(binary: "/test/cli", email: "test@example.invalid", organization: "unit", plan: "pro")
    let registration = Registration(login: login, model: .haiku, effort: "low", root: root)
    try store.configure(registration)

    func git(_ args: String...) throws {
        _ = try Child("/usr/bin/git", args, at: root,
                      environment: ["PATH": "/usr/bin:/bin", "HOME": directory, "GIT_CONFIG_NOSYSTEM": "1",
                                    "GIT_CONFIG_GLOBAL": "/dev/null"]).collect()
    }
    func write(_ file: String, _ text: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: root + "/" + file))
    }
    try git("init", "-q")
    try write("a.txt", "original @")
    try git("add", "a.txt")
    try git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture")
    let linked = directory + "/linked"
    try git("worktree", "add", "--detach", "-q", linked)
    try Data("linked change".utf8).write(to: URL(fileURLWithPath: linked + "/a.txt"))
    let linkedDiff = try Material.capture(["diff": "a.txt"], root: linked, home: home)
    #expect(linkedDiff.first?.content.contains("linked change") == true)
    try write("a.txt", "staged")
    try git("add", "a.txt")
    try write("a.txt", "current @MainActor @ ＠")
    try write("b.txt", "new line")
    try write("notes.md", "private fixture")
    try write("other.txt", "exclude this")
    try write(".gitignore", "hidden.txt")
    try write("hidden.txt", "ignored")
    try git("config", "diff.external", "touch " + directory + "/executed")
    try git("config", "core.fsmonitor", "touch " + directory + "/executed")
    try write(".gitattributes", "*.txt diff=helper filter=helper")
    try git("config", "diff.helper.textconv", "touch " + directory + "/executed")
    try git("config", "filter.helper.clean", "touch " + directory + "/executed")
    let args = ["agent": "claude", "text": "確認", "key": "first", "files": "notes.md", "diff": "a.txt\nb.txt"]
    let call = Call(thread: "A", tool: .create, arguments: args)
    let reply = store.respond(call)
    try #require(!reply.isError)
    let id = try #require(store.entries().first?.id)
    let frozen = try #require(store.job(id).review?.pending)
    #expect(frozen.materials.count == 3)
    #expect(frozen.prompt.contains("@@ -1 +1 @@"))
    #expect(frozen.prompt.contains("+current @MainActor @ ＠"))
    #expect(frozen.prompt.contains("-original @"))
    #expect(frozen.prompt.contains(frozen.materials[1].content))
    for part in ["original", "staged", "current", "new line", "private fixture"] {
        #expect(frozen.prompt.contains(part))
    }
    #expect(!frozen.prompt.contains("exclude this"))
    let second = Registration(login: Login(binary: "/test/agy", email: "agy@example.invalid",
        organization: "g1-pro-tier", plan: "Google AI Pro"), model: .neon, effort: "high", root: root)
    try store.configure(second, for: .agy)
    var shared = args
    shared["agent"] = nil
    shared["key"] = "both"
    let pair = Call(thread: "A", tool: .pair, arguments: shared)
    let receipt = store.respond(pair)
    try #require(!receipt.isError)
    let ids = try store.entries().filter { $0.task.peerID != nil }.map(\.id)
    try #require(ids.count == 2)
    try write("notes.md", "updated")
    try write("a.txt", "changed")
    #expect(store.respond(call).text == reply.text)
    #expect(store.respond(pair).text == receipt.text)
    for paired in ids {
        let job = try Store(paths).job(paired)
        #expect(job.review?.pending?.prompt == frozen.prompt)
        #expect(job.review?.pending?.materials == frozen.materials)
        #expect(job.review?.peerID == ids.first(where: { $0 != paired }))
    }
    let detail = store.respond(Call(thread: "A", tool: .detail, arguments: ["id": id]))
    #expect(!detail.text.contains("private fixture"))
    #expect(!detail.text.contains("staged"))
    #expect(!detail.text.contains(root))
    #expect(try Store(paths).job(id).review?.pending?.prompt == frozen.prompt)
    #expect(frozen.materials[0].comparison(root: root, home: home) == "現在と異なります")
    #expect(frozen.materials[1].comparison(root: root, home: home) == "現在と異なります")
    #expect(!manager.fileExists(atPath: directory + "/executed"))
    try manager.createSymbolicLink(atPath: root + "/link.txt", withDestinationPath: root + "/a.txt")
    try manager.linkItem(atPath: root + "/a.txt", toPath: root + "/hard.txt")
    try write("binary.txt", "\0")
    try write("large.txt", String(repeating: "x", count: 140000))
    try write("key.txt", "password=" + "example")
    for path in ["../a.txt", "/a.txt", ".git/config", ".env", "link.txt", "hard.txt", "large.txt",
                 "binary.txt", "key.txt", "*.txt", ":(glob)a.txt", "--help.txt", "hidden.txt"] {
        #expect(throws: Failure.self) {
            try Material.capture([path == "hidden.txt" ? "diff" : "files": path], root: root, home: home)
        }
    }
    #expect(throws: Failure.self) { try Material.capture(["files": "notes.md"], root: nil, home: home) }
}

@Test func stageOneMigration() throws {
    let paths = try Paths(directory: "/private/tmp/" + UUID().uuidString)
    try paths.prepare()
    defer { try? FileManager.default.removeItem(atPath: paths.directory) }
    let id = UUID().uuidString
    let previous = #"{"id":"\#(id)","agent":"mock","created":0,"seconds":0,"messages":["旧依頼"],"status":"作業中","sessionID":"test","unread":false}"#
    let summary = #"{"id":"\#(id)","agent":"mock","created":0,"title":"旧依頼","manual":true,"notes":0,"status":"作業中","unread":false}"#
    let db = try Database(paths.database)
    try db.execute("DROP TABLE settings")
    try db.execute("INSERT INTO tasks VALUES(?, 'A', NULL, ?, ?)", [id, summary, previous])
    let store = try Store(paths)
    #expect(try store.account() == nil)
    #expect(try store.entries().first?.task.title == "旧依頼")
    _ = try store.local(tool: .finish, id: id)
    #expect(try store.job(id).sessionID == "test")
    #expect(try store.job(id).result?.contains("旧依頼") == true)
}
