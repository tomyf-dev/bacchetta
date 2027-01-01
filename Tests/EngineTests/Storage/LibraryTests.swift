import Bridge
@testable import Engine
import Foundation
import Testing

final class LibraryTests {
    private let paths: Paths
    private var store: Store!
    private var review: Skill {
        var skill = Skill()
        skill.name = "互換性レビュー"
        skill.purpose = "保存形式の変更"
        skill.requires = "読込処理の調査"
        skill.steps = "旧形式の読み込みを照合"
        skill.result = "影響と根拠"
        return skill
    }

    init() throws {
        paths = try Paths(directory: "/private/tmp/" + UUID().uuidString)
        store = try Store(paths)
    }

    deinit {
        store = nil
        try? FileManager.default.removeItem(atPath: paths.directory)
    }

    private func send(_ thread: String, _ tool: Tool, _ args: [String: String]) -> Reply {
        store.respond(Call(thread: thread, tool: tool, arguments: args))
    }

    private func sync(_ topic: String, chat: String = "A", restore: String? = nil) -> String {
        var args = ["topic": topic]
        args["restore"] = restore
        let reply = send(chat, .context, args)
        #expect(!reply.isError)
        return reply.text
    }

    private func setup() throws {
        try store.save(.memory(scope: .common, text: "短く報告"))
        try store.save(.memory(scope: .search, text: "原投稿のリンク"))
        try store.save(.memory(scope: .review, text: "実装者以外に頼む"))
        try store.save(.skill(review))
    }

    @Test func newTopicBeforeSelectionAndIndependentChatVersions() throws {
        #expect(sync("review") == "{}")
        try setup()
        let first = sync("search")
        #expect(first.contains("短く報告") && first.contains("原投稿のリンク"))
        #expect(!first.contains("実装者以外に頼む"))
        #expect(first.contains(review.name) && first.contains(review.purpose))
        #expect(!first.contains(review.steps) && !first.contains(review.requires) && !first.contains(review.result))
        #expect(sync("search") == "{}")
        #expect(sync("search", chat: "B") == first)
        store = nil
        store = try Store(paths)
        let next = sync("review")
        #expect(next.contains("実装者以外に頼む") && !next.contains("短く報告") && !next.contains("原投稿のリンク"))
        #expect(!next.contains(review.name))
        #expect(sync("both") == "{}")
        #expect(sync("review", chat: "B") == next)
        #expect(sync("review", chat: "fork").contains("短く報告"))
        let memory = sync("review", restore: "memory")
        #expect(memory.contains("実装者以外に頼む") && !memory.contains("原投稿のリンク") && !memory.contains(review.name))
        let skills = sync("common", restore: "skills")
        #expect(skills.contains(review.name) && !skills.contains(review.steps) && !skills.contains("短く報告"))
    }

    @Test func revisionsAndRemovalNeverResurrectOldInstructions() throws {
        try setup()
        _ = sync("review")
        let old = try store.libraryItems()
        try store.save(old[2].content, replacing: old[2])
        #expect(sync("review") == "{}")
        try store.save(.memory(scope: .review, text: "根拠を明示"), replacing: old[2])
        var updated = review
        updated.steps = "移行時の挙動を確認"
        try store.save(.skill(updated), replacing: old[3])
        #expect(send("A", .skill, ["ref": "s4.1"]).isError)
        #expect(send("A", .skill, ["ref": "s4.2"]).isError)
        let delta = sync("review")
        #expect(delta.contains("changed") && delta.contains("replaces") && delta.contains("s4.1"))
        #expect(delta.contains("m3.1") && delta.contains("根拠を明示"))
        #expect(!delta.contains("実装者以外に頼む") && !delta.contains(updated.steps))
        #expect(send("A", .skill, ["ref": "s4.2"]).text.contains(updated.steps))
        let edited = try store.libraryItems()
        try store.delete(edited[3])
        try store.delete(edited[2])
        #expect(send("A", .skill, ["ref": "s4.2"]).isError)
        #expect(sync("search").contains(#""removed":["m3.2","s4.2"]"#))
        #expect(sync("review") == "{}")
        try store.save(.skill(review))
        #expect(sync("review").contains("s5.1"))
        #expect(send("A", .skill, ["ref": "s4.1"]).isError)
        #expect(throws: Failure.self) { try store.delete(old[3]) }
        #expect(throws: Failure.self) { try store.save(.skill(review), replacing: old[3]) }
    }

    @Test func scopeChangeWithdrawsSharedTextEvenOffTopic() throws {
        try setup()
        _ = sync("review")
        try store.save(.memory(scope: .search, text: "引用元を確認"), replacing: store.libraryItems()[2])
        let revoked = sync("review")
        #expect(revoked.contains("removed") && revoked.contains("m3.1") && !revoked.contains("引用元を確認"))
        #expect(sync("search").contains("引用元を確認"))
        #expect(sync("review") == "{}")
        let reset = send("A", .context, ["restore": "reset"]).text
        #expect(reset.contains("reset") && reset.contains(review.name) && !reset.contains("引用元を確認"))
        #expect(sync("search").contains("引用元を確認"))
    }

    @Test func pinOnlyTheOpenedRevisionForThisChatAndTurn() throws {
        try setup()
        let args = ["agent": "mock", "key": "first", "text": "確認", "skill": "s4.1", "seconds": "0"]
        _ = sync("review")
        #expect(send("A", .create, args).isError)
        #expect(send("B", .skill, ["ref": "s4.1"]).isError)
        let read = send("A", .skill, ["ref": "s4.1"])
        #expect(read.text.contains(review.steps) && read.text.contains(review.result))
        _ = sync("review", chat: "B")
        #expect(send("B", .create, args).isError)
        let receipt = send("A", .create, args)
        #expect(!receipt.isError)
        let id = try #require(store.entries().first?.id)
        let note = ["id": id, "text": "追記", "key": "second", "skill": "s4.1"]
        #expect(!send("A", .append, note).isError)
        let job = try store.job(id)
        #expect(job.skills?.map(\.number) == [1, 2])
        #expect(job.messages == ["確認", "追記"])
        try store.delete(store.libraryItems()[3])
        #expect(send("A", .create, args).text == receipt.text)
        #expect(send("A", .append, note.merging(["key": "third"]) { _, b in b }).isError)
        let history = send("A", .detail, ["id": id])
        #expect(history.text.contains(review.name) && !history.text.contains(review.steps))
        #expect(try store.entries().count == 1)
        #expect(sync("review").contains("removed"))
        #expect(send("A", .create, args.merging(["key": "again"]) { _, b in b }).isError)
    }

    @Test func explicitNoHookAndPendingPairAfterEdit() throws {
        try setup()
        for model in [Model.neon, .sonnet] {
            let login = Login(binary: "/test", email: "agent@example.invalid", organization: "test", plan: "test")
            try store.configure(Registration(login: login, model: model, effort: "medium", root: nil), for: model.reviewer)
        }
        let args = ["agent": "claude", "key": "no-hooks", "text": "確認"]
        #expect(!send("plain", .create, args).isError)
        _ = sync("review")
        _ = send("A", .skill, ["ref": "s4.1"])
        let pair = ["key": "two", "text": "確認", "skill": "s4.1"]
        #expect(!send("A", .pair, pair).isError)
        let jobs = try store.entries().filter { $0.task.peerID != nil }.map { try store.job($0.id) }
        #expect(jobs.count == 2)
        var updated = review
        updated.steps = "改訂"
        try store.save(.skill(updated), replacing: store.libraryItems()[3])
        let runner = Runner(store: store) {}
        for job in jobs {
            #expect(job.skills?.first?.ref == "s4.1")
            #expect(job.review?.pending?.prompt.contains("旧形式") == false)
            #expect(throws: Failure.self) { try runner.approve(job) }
            #expect(try store.job(job.id).status == .approval)
            try runner.stop(job, cancel: true)
        }
        #expect(send("A", .create, args).isError)
        #expect(sync("review").contains("s4.2"))
        #expect(!send("A", .create, args).isError)
    }

    @Test func deletingDuringApprovalStopsTheActualWrite() throws {
        // Invalidate the version after the first approval check, before
        // the final write to a real pipe. Never open an external service.
        struct DeletingClient: ReviewClient {
            let store: Store
            let old: LibraryItem
            var fixture: ClaudeFixture { ClaudeFixture(home: store.home) }
            func usage(_ registration: Registration) throws -> Usage {
                try store.delete(old)
                return try fixture.usage(registration)
            }
            func connect(_ review: Review, id: String, session: String, resume: Bool) throws -> Channel {
                try fixture.connect(review, id: id, session: session, resume: resume)
            }
        }
        try setup()
        let login = Login(binary: "/test/claude", email: "review@example.invalid", organization: "test-org", plan: "pro")
        try store.configure(Registration(login: login, model: .haiku, effort: "low", root: nil))
        _ = sync("review")
        _ = send("A", .skill, ["ref": "s4.1"])
        let request = ["key": "race", "agent": "claude", "text": "確認", "skill": "s4.1"]
        #expect(!send("A", .create, request).isError)
        let id = try #require(store.entries().first?.id)
        let client = DeletingClient(store: store, old: try store.libraryItems()[3])
        let runner = Runner(store: store, client: client) {}
        try runner.approve(store.job(id))
        let deadline = Date().addingTimeInterval(4)
        while try store.job(id).status == .checking && Date() < deadline { usleep(10_000) }
        let job = try store.job(id)
        #expect(job.status == .held && job.review?.pending?.number == 1)
        #expect(job.review?.reason?.contains("スキル") == true)
        #expect(!FileManager.default.fileExists(atPath: store.home + "/calls"))
    }

    @Test func interruptedSharingDoesNotConsumeUpdatesOrOpenSkills() throws {
        try setup()
        let request = Call(thread: "A", tool: .context, arguments: ["topic": "review"])
        #expect(throws: Failure.self) {
            try store.share(request) { reply in
                #expect(reply.text.contains("m3.1"))
                throw Failure.offline
            }
        }
        #expect(send("A", .skill, ["ref": "s4.1"]).isError)
        #expect(sync("review").contains("m3.1"))
        let open = Call(thread: "A", tool: .skill, arguments: ["ref": "s4.1"])
        #expect(throws: Failure.self) { try store.share(open) { _ in throw Failure.offline } }
        let task = ["key": "task", "agent": "mock", "text": "確認", "skill": "s4.1"]
        #expect(send("A", .create, task).isError)
        #expect(!store.respond(open).isError)
        try store.delete(store.libraryItems()[2])
        #expect(throws: Failure.self) {
            try store.share(request) { reply in
                #expect(reply.text.contains("removed"))
                throw Failure.offline
            }
        }
        store = try Store(paths)
        #expect(send("A", .create, task).isError)
        #expect(sync("common").contains("m3.1"))
        #expect(sync("review") == "{}")
        #expect(!send("A", .create, task).isError)
        let reset = Call(thread: "A", tool: .context, arguments: ["restore": "reset"])
        #expect(throws: Failure.self) { try store.share(reset) { _ in throw Failure.offline } }
        store = try Store(paths)
        #expect(store.respond(open).isError)
        let retried = sync("search")
        #expect(retried.contains("reset") && retried.contains("m1.1") && retried.contains("m2.1"))
        #expect(!store.respond(open).isError)
    }

    @Test func confirmOnlyTheDeliveredSnapshot() throws {
        try setup()
        let call = Call(thread: "A", tool: .context, arguments: ["topic": "review,implementation"])
        try store.share(call) { reply in
            #expect(reply.text.contains("m3.1"))
            try store.save(.memory(scope: .review, text: "最新版"), replacing: store.libraryItems()[2])
        }
        let delta = sync("review")
        #expect(delta.contains("m3.1") && delta.contains("m3.2") && delta.contains("最新版"))
        #expect(sync("review") == "{}")
    }

    @Test func validationAndRollback() throws {
        #expect(send("", .context, ["topic": "search"]).isError)
        #expect(send("A", .context, ["topic": "hidden"]).isError)
        #expect(send("A", .context, ["prompt": "not allowed"]).isError)
        #expect(send("A", .skill, ["ref": "m1.1"]).isError)
        for text in [" ", "user@example.invalid", "api_key: example", "xai-" + String(repeating: "0", count: 24), "bad\u{202E}abc", String(repeating: "x", count: 513)] {
            #expect(throws: Failure.self) { try store.save(.memory(scope: .common, text: text)) }
        }
        try store.save(.skill(review))
        #expect(throws: Failure.self) { try store.save(.skill(review)) }
        #expect(throws: Failure.self) { try store.save(.skill(Skill())) }
        let text = String(repeating: "例", count: 160)
        for _ in 0..<10 { try store.save(.memory(scope: .common, text: text)) }
        let count = try store.libraryItems().count
        #expect(throws: Failure.self) {
            for _ in 0..<4 { try store.save(.memory(scope: .common, text: text)) }
        }
        let after = try store.libraryItems().count
        #expect(after >= count && after < count + 4)
        #expect(sync("common").utf8.count < 8192)
    }
}
