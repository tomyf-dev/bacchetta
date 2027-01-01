import Bridge
@testable import Engine
import Foundation
import Testing

@Suite final class ImplementationTests {
    private let base: String
    private let root: String
    private let home: String
    private let paths: Paths
    private let store: Store
    private let runner: Runner
    private let account: Registration
    private let original = "title = 'draft'\n# local edit\n"
    private let replacement = "title = 'ready'\n# local edit\n"

    init() throws {
        base = "/private/tmp/" + UUID().uuidString
        root = base + "/source"
        home = base + "/local"
        try FileManager.default.createDirectory(atPath: root + "/lib", withIntermediateDirectories: true)
        paths = try Paths(directory: home)
        store = try Store(paths)
        runner = Runner(store: store, client: ClaudeFixture(home: home), agy: GoogleFixture(home: home),
                        codex: CodexFixture(home: home), changed: {})
        let login = Login(binary: "/test/claude", email: "review@example.invalid", organization: "test-org", plan: "pro")
        account = Registration(login: login, model: .haiku, effort: "low", root: root)
        try store.configure(account)
        try write("lib/book.py", original)
        try write("notes.md", "reference only")
        try write("test.py", "from lib.book import title\nassert title == 'ready'\n")
        try write("other.txt", "not selected")
        try proposal()
    }

    deinit { try? FileManager.default.removeItem(atPath: base) }

    private var request: [String: String] {
        ["key": "imp", "agent": "claude", "text": "タイトルを直して", "criteria": "旧名を含まないこと",
         "targets": "lib/book.py\nextra.txt", "files": "notes.md", "test": "test.py"]
    }

    private func write(_ path: String, _ text: String, at directory: String? = nil) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: (directory ?? root) + "/" + path))
    }

    private func read(_ path: String, at directory: String? = nil) throws -> String {
        try String(contentsOfFile: (directory ?? root) + "/" + path, encoding: .utf8)
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: root + "/" + path) }
    private func proposal(_ edits: [[String: String]]? = nil) throws {
        let reply: Object = ["summary": "タイトルを変更", "unverified": ["画面表示"], "edits": edits ?? [
            ["path": "lib/book.py", "find": "'draft'", "replace": "'ready'"],
            ["path": "extra.txt", "find": "", "replace": "memo\n"]]]
        let data = try JSONSerialization.data(withJSONObject: reply)
        try data.write(to: URL(fileURLWithPath: home + "/proposal"))
    }

    private func call(_ tool: Tool, _ args: [String: String], _ chat: String = "A") -> Reply {
        store.respond(Call(thread: chat, tool: tool, arguments: args))
    }

    private func start(_ args: [String: String]? = nil, _ chat: String = "A") throws -> Job {
        let reply = call(.implement, args ?? request, chat)
        try #require(!reply.isError, "\(reply.text)")
        let value = try JSONDecoder().decode([String: String].self, from: Data(reply.text.utf8))
        return try store.job(#require(value["id"]))
    }

    private func wait(_ job: Job, forTest: Bool = false) throws -> Job {
        let deadline = ContinuousClock.now + .seconds(forTest ? 40 : 8)
        while .now < deadline {
            let current = try store.job(job.id)
            if current.review?.active == false { return current }
            usleep(15_000)
        }
        throw Failure("試験時間切れ")
    }

    private func finish(_ pending: Job? = nil) throws -> Job {
        let job = try pending ?? start()
        try runner.approve(job)
        let done = try wait(job)
        try #require(done.status == .completed, "\(done.review?.reason ?? "未完了")")
        return done
    }

    private func confirm(_ job: Job, key: String = "apply") throws -> [String: String] {
        ["id": job.id, "key": key, "revision": try #require(job.review?.latestWork?.revision.uuidString)]
    }

    @Test func explicitSeparateApprovalsAndOriginalThread() throws {
        let job = try start()
        #expect(job.status == .approval && job.sessionID == nil)
        let prompt = try #require(job.review?.pending?.prompt)
        #expect(prompt.contains("旧名を含まないこと") && prompt.contains(original))
        #expect(prompt.contains("【新規作成可】extra.txt") && prompt.contains("【テスト・変更不可】test.py"))
        #expect(!prompt.contains("not selected") && !prompt.contains(root))
        #expect(!FileManager.default.fileExists(atPath: home + "/calls"))
        #expect(call(.implement, request).text.contains(job.id))
        #expect(call(.implement, request.merging(["criteria": "別条件"]) { $1 }).isError)
        #expect(call(.detail, ["id": job.id], "fork").isError)
        #expect(!call(.detail, ["id": job.id]).text.contains("reference only"))
        #expect(throws: Failure.self) { try store.apply(job) }
        let done = try finish(job)
        let output = try #require(done.review?.latestWork)
        #expect(output.testState == .unrun && !output.applied)
        #expect(output.diff.contains("-title = 'draft'") && output.diff.contains("+title = 'ready'"))
        #expect(output.diff.contains("--- /dev/null") && output.diff.contains("+++ b/extra.txt"))
        let reply = call(.detail, ["id": job.id]).text
        #expect(reply.contains("画面表示") && reply.contains("未実施") && reply.contains("+memo"))
        #expect(!reply.contains("reference only") && !reply.contains(root) && !reply.contains(home))
        #expect(!reply.contains("example.invalid") && !reply.contains("edits"))
        let copy = try WorkCopy(done, home: home)
        #expect(try read("lib/book.py", at: copy.folder) == replacement)
        #expect(try read("extra.txt", at: copy.folder) == "memo\n")
        #expect(try read("lib/book.py") == original && !exists("extra.txt"))
        let args = try confirm(done)
        #expect(call(.apply, args, "other").isError)
        #expect(call(.apply, args.merging(["revision": UUID().uuidString]) { $1 }).isError)
        let receipt = call(.apply, args)
        #expect(!receipt.isError && call(.apply, args).text == receipt.text)
        #expect(throws: Failure.self) { try store.apply(done) }
        let reopened = try Store(paths)
        let toApply = try reopened.job(job.id)
        #expect(toApply.review?.latestWork?.requested == true)
        #expect(try read("lib/book.py") == original && !exists("extra.txt"))
        try reopened.apply(toApply)
        let applied = try store.job(job.id)
        #expect(applied.review?.latestWork?.applied == true)
        #expect(try read("lib/book.py") == replacement)
        #expect(try read("extra.txt") == "memo\n")
        #expect(try read("other.txt") == "not selected")
        #expect(call(.apply, args).text == receipt.text)
        #expect(throws: Failure.self) { try reopened.apply(toApply) }
        #expect(call(.append, ["key": "late", "id": job.id, "text": "追記"]).isError)
    }

    @Test func isolatedPythonTestAndFailureAreObserved() throws {
        try write("test.py", """
        import os, socket
        from lib.book import title
        assert title == 'ready'
        assert 'HOME' in os.environ and 'API_KEY' not in os.environ
        for path,mode in [('../no','w'), ('lib/book.py','a'), ('../../../history.sqlite','rb'), ('other.txt','r')]:
            try: open(path,mode)
            except OSError: continue
            raise SystemExit(3)
        try: socket.socket().bind(('127.0.0.1',0))
        except OSError: pass
        else: raise SystemExit(4)
        """)
        let done = try finish()
        try runner.runTest(done)
        let tested = try wait(done, forTest: true)
        #expect(tested.review?.latestWork?.testState == .finished)
        #expect(call(.detail, ["id": done.id]).text.contains("終了コード 0"))
        #expect(throws: Failure.self) { try store.apply(done) }
        #expect(!exists("extra.txt"))
        try write("test.py", "raise SystemExit(7)")
        let next = try start(request.merging(["key": "next"]) { $1 })
        let second = try finish(next)
        try runner.runTest(second)
        let failed = try wait(second, forTest: true)
        #expect(failed.review?.latestWork?.testState == .failed)
        #expect(failed.review?.latestWork?.testDetail.contains("コード 7") == true)
        #expect(try read("lib/book.py") == original)
    }

    @Test func viewingTheProposalCannotMarkALaterTestResultRead() throws {
        let done = try finish()
        let reply = call(.detail, ["id": done.id])
        let object = try #require(JSONSerialization.jsonObject(with: Data(reply.text.utf8)) as? Object)
        let seen = try #require(object["readVersion"] as? String)
        #expect(done.unread && seen == done.currentReadVersion)
        try runner.runTest(done)
        let tested = try wait(done, forTest: true)
        #expect(tested.unread && tested.currentReadVersion != seen)
        #expect(call(.read, ["id": done.id, "readVersion": seen]).isError)
        #expect(throws: Failure.self) { try store.local(tool: .read, id: done.id, readVersion: seen) }
        #expect(try store.job(done.id).unread)
        let current = ["id": done.id, "readVersion": tested.currentReadVersion]
        #expect(!call(.read, current).isError)
        #expect(!call(.read, current).isError)
        #expect(try !store.job(done.id).unread)
    }

    @Test func swiftTestUsesSelectedCopyOnly() throws {
        try write("lib/add.swift", "func add(_ a: Int, _ b: Int) -> Int { a - b }\n")
        try write("check.swift", "precondition(add(3, 4) == 7)\n")
        try write("unrelated.swift", "#error(\"unexpected input\")")
        try proposal([["path": "lib/add.swift", "find": "a - b", "replace": "a + b"]])
        let done = try finish(start(request.merging(["targets": "lib/add.swift", "test": "check.swift"]) { $1 }))
        try runner.runTest(done)
        let tested = try wait(done, forTest: true)
        #expect(tested.review?.latestWork?.testState == .finished)
        #expect(try read("lib/add.swift").contains("a - b"))
    }

    @Test func alternateAgentsHaveIndependentSessionsAndWorkCopies() throws {
        let google = Registration(login: Login(binary: "/test/agy", email: "a@example.invalid",
                                                 organization: "g1-pro-tier", plan: "Google AI Pro"),
                                  model: .neon, effort: "high", root: root)
        let codex = Registration(login: try codexLogin(), model: .astra63, effort: "medium", root: root)
        try store.configure(google, for: .agy)
        try store.configure(codex, for: .codex)
        let a = try start(request.merging(["agent": "agy"]) { $1 })
        let b = try start(request.merging(["agent": "codex"]) { $1 }, "B")
        try runner.approve(a)
        try runner.approve(b)
        let first = try wait(a)
        let second = try wait(b)
        try #require(first.status == .completed, "\(first.review?.reason ?? "agy")")
        try #require(second.status == .completed, "\(second.review?.reason ?? "codex")")
        #expect(first.sessionID != second.sessionID)
        #expect(first.review?.latestWork?.diff == second.review?.latestWork?.diff)
        #expect(try WorkCopy(first, home: home).folder != WorkCopy(second, home: home).folder)
        try store.apply(first)
        try store.apply(second)
        #expect(try store.job(b.id).review?.latestWork?.conflicts == ["lib/book.py", "extra.txt"])
        #expect(try read("lib/book.py") == replacement)
    }

    @Test func rejectPermissionExpansionAndNonImplementationTargets() throws {
        let invalid = [
            ["agent": "mock"], ["agent": "grok"], ["criteria": "  "], ["targets": ""],
            ["targets": "notes.md"], ["targets": "a.txt\nA.txt"], ["targets": "lib/../other.txt"],
            ["targets": "dir/file.txt"], ["targets": "lib/.hidden.swift"], ["targets": "lib/secret.txt"],
            ["targets": "/other.txt"], ["test": "lib/book.py"], ["test": "other.txt"], ["test": "no.py"],
            ["test": "verify.py\nrun.py"], ["files": "other.txt\nlib/book.py"],
            ["command": "none"], ["approved": "true"], ["diff": "lib/book.py"],
            ["targets": "lib/book.py\nlib/book.py"], ["criteria": "sample@example.invalid"]
        ]
        for option in invalid {
            #expect(call(.implement, request.merging(option) { $1 }).isError)
        }
        #expect(call(.implement, request, "").isError)
        #expect(try store.entries().isEmpty)
        let job = try start()
        for key in ["targets", "criteria", "files", "diff", "test"] {
            let args = ["id": job.id, "key": "append", "text": "追加", key: "other.txt"]
            #expect(call(.append, args).isError)
        }
        #expect(call(.create, request).isError)
        #expect(call(.pair, request).isError)
        let review = call(.create, ["key": "review", "agent": "claude", "text": "変更して"])
        #expect(!review.isError)
        let ordinary = try store.job(#require(store.entries().first).id)
        #expect(ordinary.review?.order == nil)
        #expect(throws: Failure.self) { try store.apply(ordinary) }
        #expect(call(.apply, ["key": "other", "id": ordinary.id, "revision": UUID().uuidString]).isError)
    }

    @Test func malformedAndOutOfScopeEditsDoNotCreateChanges() throws {
        let pending = try start()
        let review = try #require(pending.review)
        let order = try #require(review.order)
        let materials = try #require(review.pending?.materials)
        for edit in [
            ["path": "notes.md", "find": "reference", "replace": "x"],
            ["path": "test.py", "find": "ready", "replace": "x"],
            ["path": "lib/book.py", "find": "t", "replace": "x"],
            ["path": "lib/book.py", "find": "not found", "replace": "x"],
            ["path": "lib/book.py", "find": "", "replace": "x"],
            ["path": "lib/book.py", "find": "draft", "replace": "x", "shell": "x"],
            ["path": "../lib/book.py", "find": "", "replace": "x"],
            ["path": "extra.txt", "find": "", "replace": "sample@example.invalid"],
        ] {
            try proposal([edit])
            let body = try read("proposal", at: home)
            #expect(throws: Failure.self) {
                try ChangeSet(body, order: order, materials: materials, check: Material.validateShareable)
            }
        }
        try write("proposal", #"{"summary":"x","edits":[],"unverified":[],"command":"unexpected"}"#, at: home)
        try runner.approve(pending)
        let held = try wait(pending)
        #expect(held.status == .held && held.review?.latestWork == nil)
        #expect(!call(.detail, ["id": held.id]).text.contains("unexpected"))
        #expect(try read("lib/book.py") == original && !exists("extra.txt"))
    }

    @Test func conflictOnLastFileLeavesFirstAndCurrentPrivateChangesAlone() throws {
        let pending = try start()
        try write("extra.txt", "new confidential draft")
        let done = try finish(pending)
        try store.apply(done)
        let job = try store.job(done.id)
        let state = try #require(job.review?.latestWork)
        #expect(!state.applied && state.conflicts == ["extra.txt"] && state.diff.contains("+memo"))
        #expect(try read("lib/book.py") == original && read("extra.txt") == "new confidential draft")
        let reply = call(.detail, ["id": done.id]).text
        #expect(reply.contains("conflicts") && !reply.contains("confidential"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/lib") == ["book.py"])
    }

    @Test func changedOrReplacedInputCannotBeOverwritten() throws {
        let pending = try start()
        try write("lib/book.py", "local work")
        #expect(call(.implement, request).text.contains(pending.id))
        let done = try finish(pending)
        try store.apply(done)
        #expect(try read("lib/book.py") == "local work" && !exists("extra.txt"))
        let first = try store.job(done.id)
        #expect(first.review?.latestWork?.conflicts == ["lib/book.py"])
        try FileManager.default.moveItem(atPath: root + "/lib/book.py", toPath: root + "/moved.py")
        try write("lib/book.py", original)
        try store.apply(first)
        #expect(try read("lib/book.py") == original && !exists("extra.txt"))
        #expect(try store.job(done.id).review?.latestWork?.applied == false)
    }

    @Test func linkSubstitutionAndWorkCopyTamperingAreRejected() throws {
        let files = FileManager.default
        try files.createSymbolicLink(atPath: root + "/alias.py", withDestinationPath: "lib/book.py")
        #expect(call(.implement, request.merging(["targets": "alias.py"]) { $1 }).isError)
        try files.linkItem(atPath: root + "/other.txt", toPath: root + "/hard.txt")
        #expect(call(.implement, request.merging(["targets": "hard.txt"]) { $1 }).isError)
        let done = try finish()
        try files.moveItem(atPath: root + "/lib", toPath: root + "/renamed")
        try files.createSymbolicLink(atPath: root + "/lib", withDestinationPath: "renamed")
        try store.apply(done)
        let next = try store.job(done.id)
        #expect(next.review?.latestWork?.conflicts == ["lib/book.py"])
        try write("extra.txt", "tampered", at: WorkCopy(next, home: home).folder)
        #expect(throws: Failure.self) { try store.apply(next) }
        #expect(throws: Failure.self) { try runner.runTest(next) }
        #expect(try read("renamed/book.py") == original && !exists("extra.txt"))
    }

    @Test func rollbackOnConcurrentCreationDuringExchange() throws {
        let done = try finish()
        let copy = try WorkCopy(done, home: home)
        let transfer = Transfer()
        let conflicts = try transfer.install(root: root, order: copy.order, materials: copy.materials, changes: copy.changes) { i in
            if i == 1 { try self.write("extra.txt", "arrived during apply") }
        }
        #expect(conflicts == ["extra.txt"])
        try transfer.finish(commit: true)
        #expect(try read("lib/book.py") == original && read("extra.txt") == "arrived during apply")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/lib") == ["book.py"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: root).allSatisfy { !$0.hasPrefix(".bacchetta-") })
    }

    @Test func cancelledPendingFollowUpKeepsLastWorkAndDiscardsPermissions() throws {
        let done = try finish()
        let copy = try WorkCopy(done, home: home)
        let args = try confirm(done)
        #expect(!call(.apply, args).isError)
        #expect(!call(.append, ["key": "note", "id": done.id, "text": "未送信テキスト"]).isError)
        #expect(throws: Failure.self) { try store.apply(done) }
        let pending = try store.job(done.id)
        #expect(pending.review?.latestWork?.requested == false)
        try runner.stop(pending, cancel: true)
        let restored = try Store(paths).job(done.id)
        #expect(restored.status == .cancelled && restored.review?.latestWork?.diff == done.review?.latestWork?.diff)
        #expect(!call(.detail, ["id": done.id]).text.contains("未送信テキスト"))
        #expect(throws: Failure.self) { try store.apply(restored) }
        try copy.verify()
        #expect(!exists("extra.txt"))
    }

    @Test func followUpReplacesTheProposalNotTheOriginalOrTheEarlierCopy() throws {
        let first = try finish()
        let before = try WorkCopy(first, home: home)
        let oldRequest = try confirm(first)
        #expect(!call(.append, ["id": first.id, "key": "version2", "text": "ファイル追加は不要。タイトルを最終版に"]).isError)
        try proposal([["path": "lib/book.py", "find": "'draft'", "replace": "'final'"]])
        let latest = try finish(store.job(first.id))
        let after = try WorkCopy(latest, home: home)
        #expect(first.sessionID != nil && first.sessionID == latest.sessionID)
        #expect(after.number == 2 && before.folder != after.folder)
        #expect(latest.review?.turns.first?.work == first.review?.latestWork)
        #expect(latest.review?.latestWork?.changed == ["lib/book.py"])
        #expect(try read("lib/book.py") == original)
        #expect(try read("lib/book.py", at: before.folder) == replacement)
        #expect(try read("extra.txt", at: before.folder) == "memo\n")
        #expect(call(.apply, oldRequest).isError)
        #expect(throws: Failure.self) { try store.apply(first) }
        #expect(throws: Failure.self) { try runner.runTest(first) }
        try store.apply(latest)
        #expect(try read("lib/book.py") == "title = 'final'\n# local edit\n")
        #expect(!exists("extra.txt"))
    }

    @Test func approvalAndImportDoNotSurviveAccountReplacement() throws {
        let done = try finish()
        let pending = try start(request.merging(["key": "another"]) { $1 })
        try store.configure(nil)
        let fresh = Registration(login: account.login, model: account.model, effort: account.effort, root: root)
        try store.configure(fresh)
        #expect(fresh.id != account.id)
        #expect(throws: Failure.self) { try runner.approve(pending) }
        #expect(throws: Failure.self) { try runner.runTest(done) }
        #expect(throws: Failure.self) { try store.apply(done) }
        let args = try confirm(done)
        #expect(call(.apply, args).isError)
        #expect(try read("lib/book.py") == original && !exists("extra.txt"))
    }

    @Test func cancelledBeforeApprovalClearsUnsentScopeAndMaterials() throws {
        let job = try start()
        try runner.stop(job, cancel: true)
        let cancelled = try Store(paths).job(job.id)
        #expect(cancelled.status == .cancelled && cancelled.sessionID == nil)
        let payload = try Reply(cancelled).text
        for value in ["旧名を含まないこと", "タイトルを直して", "lib/book.py", "extra.txt", "test.py", "reference only", "local edit"] {
            #expect(!payload.contains(value))
        }
        #expect(throws: Failure.self) { try runner.approve(job) }
        #expect(!FileManager.default.fileExists(atPath: home + "/calls"))
        #expect(!FileManager.default.fileExists(atPath: home + "/work"))
    }

    @Test func decoratorAtStartOfLineIsNotAnEmailInTheEncodedResponse() throws {
        let code = "\n@app.route('/hello')\ndef greet(): return \"x:y\"\n"
        try proposal([["path": "lib/book.py", "find": "# local edit", "replace": code]])
        let job = try finish()
        #expect(job.review?.latestWork?.diff.contains("+@app.route") == true)
        #expect(try read("lib/book.py") == original)
    }

    @Test func checkAssembledResultEvenWhenTheEditsAreHarmless() throws {
        try write("lib/book.py", "private_SEP_example.invalid")
        try proposal([["path": "lib/book.py", "find": "_SEP_", "replace": "@"]])
        let job = try start()
        try runner.approve(job)
        let held = try wait(job)
        #expect(held.status == .held && held.review?.turns.first?.answer == nil)
        #expect(held.review?.latestWork == nil)
    }

    @Test(arguments: [
        #"{"summary":"ok","edits":[{"path":"extra.txt","find":"","replace":"private\u0040example.invalid"}],"unverified":[]}"#,
        #"{"summary":"private\u0040example.invalid","summary":"ok","edits":[],"unverified":[]}"#,
        #"{"summary":"ok","edits":[{"path":"extra.txt","find":"","replace":"first","replace":"second"}],"unverified":[]}"#
    ])
    func escapedOrAmbiguousPrivateTextIsRejectedBeforeSavingTheAnswer(_ raw: String) throws {
        try write("proposal", raw, at: home)
        let job = try start()
        try runner.approve(job)
        let held = try wait(job)
        #expect(held.status == .held && held.review?.turns.first?.answer == nil)
        #expect(held.review?.latestWork == nil && !exists("extra.txt"))
    }

    @Test func lateReferenceChangeRollsBackEveryExchange() throws {
        let copy = try WorkCopy(finish(), home: home)
        let transfer = Transfer()
        let conflicts = try transfer.install(root: root, order: copy.order, materials: copy.materials, changes: copy.changes) { i in
            if i == 1 { try self.write("notes.md", "edited while applying") }
        }
        #expect(conflicts == ["notes.md"])
        try transfer.finish(commit: true)
        #expect(try read("lib/book.py") == original && !exists("extra.txt"))
        #expect(try read("notes.md") == "edited while applying")
    }

    @Test func stoppedTestDoesNotRunAgainOnReopen() throws {
        try write("test.py", "import time\ntime.sleep(4)\n")
        let done = try finish()
        try runner.runTest(done)
        let active = try store.job(done.id)
        #expect(active.review?.latestWork?.testState == .running)
        #expect(call(.append, ["id": done.id, "key": "later", "text": "追記"]).isError)
        #expect(throws: Failure.self) { try store.apply(active) }
        try runner.stop(active, cancel: false)
        let stopped = try Store(paths).job(done.id)
        #expect(stopped.status == .completed && stopped.review?.latestWork?.testState == .unknown)
        #expect(stopped.review?.latestWork?.requested == false)
        #expect(try read("lib/book.py") == original && !exists("extra.txt"))
    }

    @Test func uncalledTestFunctionIsNotReportedAsSuccess() throws {
        let function = "def test_title():\n    assert False\n"
        try write("test.py", function)
        let done = try finish()
        #expect(done.review?.latestWork?.testState == .unrun)
        try runner.runTest(done)
        let uncalled = try #require(wait(done, forTest: true).review?.latestWork)
        #expect(uncalled.testState == .finished && uncalled.testDetail.contains("件数は確認していません"))
        let reply = call(.detail, ["id": done.id]).text
        #expect(reply.contains("正常終了・件数不明") && !reply.contains("成功"))
        try write("test.py", function + "test_title()\n")
        let next = try finish(start(request.merging(["key": "called"]) { $1 }))
        try runner.runTest(next)
        #expect(try wait(next, forTest: true).review?.latestWork?.testState == .failed)
    }

    @Test func savedPassIsReadAsNormalExitOnly() throws {
        #expect(try JSONDecoder().decode([TestState].self, from: Data(#"["成功","失敗","未実施"]"#.utf8))
                == [.finished, .failed, .unrun])
        #expect(throws: DecodingError.self) { try JSONDecoder().decode([TestState].self, from: Data(#"["不正"]"#.utf8)) }
    }

    @Test func warningIsSavedBeforeExchangeAndRemovedAfterCleanRollback() throws {
        let done = try finish()
        #expect(!call(.apply, try confirm(done)).isError)
        let shown = try store.job(done.id)
        let other = try Store(paths)
        for stage in 0...2 {
            var observed = false
            #expect(throws: Failure.self) {
                try store.apply(shown) { i in
                    guard i == stage else { return }
                    observed = true
                    let marked = try other.job(shown.id)
                    #expect(marked.review?.latestWork?.label == "要確認" && marked.review?.readyToApply == false)
                    #expect((try? other.apply(marked)) == nil)
                    throw Failure("模擬の失敗")
                }
            }
            let restored = try store.job(shown.id)
            #expect(observed && restored.review?.latestWork == shown.review?.latestWork)
            #expect(restored.unread == shown.unread)
            #expect(try read("lib/book.py") == original && !exists("extra.txt"))
            #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/lib") == ["book.py"])
        }
        try store.apply(shown)
        let applied = try #require(store.job(shown.id).review?.latestWork)
        #expect(applied.applied && applied.warning == nil)
    }

#if compiler(>=6.3)
    // Kill a separate process for real: before any exchange, after one file, and after every file.
    @Test(arguments: 0...2) func killedApplyNeedsReviewAfterReopen(_ stage: Int) async throws {
        let done = try finish()
        #expect(!call(.apply, try confirm(done)).isError)
        await #expect(processExitsWith: .signal(SIGKILL)) { [home = home as String, id = done.id as String, stage = stage as Int] in
            let store = try Store(Paths(directory: home))
            try store.apply(store.job(id)) {
                guard $0 == stage else { return }
                kill(getpid(), SIGKILL)
                // Another thread can take the signal. Do not run on until the process is gone.
                while true { sleep(1) }
            }
        }
        let changed = (try read("lib/book.py"), exists("extra.txt"))
        #expect(changed.0 == (stage > 0 ? replacement : original))
        #expect(changed.1 == (stage > 1))
        let reopened = try Store(paths)
        let job = try reopened.job(done.id)
        let result = try #require(job.review?.latestWork)
        #expect(result.label == "要確認" && !result.applied && !result.requested && result.conflicts.isEmpty)
        #expect(job.status == .completed && job.unread && job.review?.readyToApply == false)
        #expect(throws: Failure.self) { try reopened.apply(job) }
        #expect(throws: Failure.self) { try runner.runTest(job) }
        #expect(call(.apply, try confirm(job, key: "again")).isError)
        #expect(call(.append, ["id": job.id, "key": "more", "text": "追記"]).isError)
        #expect(try read("lib/book.py") == changed.0 && exists("extra.txt") == changed.1)
        // The original bytes of a replaced file stay beside it.
        let kept = try FileManager.default.contentsOfDirectory(atPath: root + "/lib").filter { $0.hasPrefix(".bacchetta-") }
        #expect(kept.count == 1)
        if stage > 0, let name = kept.first { #expect(try read("lib/" + name) == original) }
    }
#endif
}
