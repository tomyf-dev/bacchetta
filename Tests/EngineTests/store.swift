import Bridge
import Engine
import Foundation
import Testing

final class StoreTests {
    private var paths: Paths!
    private var store: Store!

    init() throws {
        paths = try Paths(directory: "/private/tmp/" + UUID().uuidString)
        store = try Store(paths)
    }

    deinit {
        store = nil
        try? FileManager.default.removeItem(atPath: paths.directory)
    }

    private func send(_ thread: String, _ tool: Tool, _ args: [String: String] = [:]) -> Reply {
        store.respond(Call(thread: thread, tool: tool, arguments: args))
    }

    private let create = ["agent": "mock", "key": "first", "text": "確認", "seconds": "0"]

    private func make(_ thread: String, seconds: String = "0", key: String = "first") throws -> String {
        var args = create
        args["key"] = key
        args["seconds"] = seconds
        let reply = send(thread, .create, args)
        #expect(!(reply.isError))
        return try JSONDecoder().decode([String: String].self, from: Data(reply.text.utf8))["id"]!
    }

    private func job(_ thread: String, _ id: String) throws -> Job {
        let reply = send(thread, .detail, ["id": id])
        #expect(!(reply.isError))
        return try JSONDecoder().decode(Job.self, from: Data(reply.text.utf8))
    }

    @Test func testReverseOrderAndIsolation() throws {
        let a = try make("A")
        let b = try make("B")
        #expect(a != b)
        #expect(try job("A", a).sessionID == nil)
        let note = ["id": a, "key": "second", "text": "補足"]
        #expect(send("A", .append, note).text.contains("送信待ち"))
        try store.advance()
        #expect(try job("A", a).sessionID != job("B", b).sessionID)
        #expect(!(send("B", .finish, ["id": b]).isError))
        #expect(try job("A", a).status == .running)
        #expect(try job("B", b).messages.count == 1)
        #expect(try job("B", b).unread)
        #expect(!(send("A", .finish, ["id": a]).isError))
        #expect(try #require(job("A", a).result).contains("補足"))
        let version = try job("A", a).currentReadVersion
        #expect(send("A", .read, ["id": a]).isError)
        #expect(send("B", .read, ["id": a, "readVersion": version]).isError)
        #expect(!send("A", .read, ["id": a, "readVersion": version]).isError)
        store = try Store(paths)
        #expect(!(try job("A", a).unread))
        #expect(try job("B", b).unread)
        #expect(!(send("A", .list).text.contains(b)))
        #expect(!(send("B", .list).text.contains(a)))
        #expect(send("F", .list).text == #"{"items":[]}"#)
    }

    @Test func testForeignAndAmbiguousRequests() throws {
        let id = try make("A")
        _ = try make("A", key: "other")
        try store.advance()
        let before = send("A", .list).text
        for thread in ["B", "F", "", " ", "A\u{0}"] {
            for tool in [Tool.detail, .read, .finish] {
                #expect(send(thread, tool, ["id": id]).isError)
            }
            #expect(send(thread, .append, ["id": id, "key": "k", "text": "x"]).isError)
        }
        #expect(send("", .create, create).isError)
        #expect(send("A", .append, ["key": "k", "text": "x"]).isError)
        #expect(send("A", .append, ["id": id, "threadId": "B", "key": "k", "text": "x"]).isError)
        #expect(send("A", .list, ["before": ""]).isError)
        #expect(send("A", .list).text == before)
        #expect(try store.entries().count == 2)
    }

    @Test func testOriginalReceiptsSurviveCompletionAndRestart() throws {
        let original = send("A", .create, create)
        let id = try make("A")
        let args = ["id": id, "text": "確認", "key": "note"]
        let note = send("A", .append, args)
        #expect(!(note.isError))
        try store.advance()
        #expect(!(send("A", .finish, ["id": id]).isError))
        store = try Store(paths)
        #expect(send("A", .create, create).text == original.text)
        #expect(send("A", .append, args).text == note.text)
        for (tool, input) in [(Tool.create, create), (.append, args)] {
            var other = input
            other["text"] = "別内容"
            #expect(send("A", tool, other).isError)
        }
        #expect(send("A", .append, ["id": id, "key": "first", "text": "確認"]).isError)
        #expect(send("A", .append, ["id": id, "key": "new", "text": "確認"]).isError)
        #expect(try store.entries().count == 1)
        #expect(try job("A", id).messages.count == 2)
    }

    @Test func testAppendKeyCannotChangeTarget() throws {
        let a = try make("A")
        let b = try make("A", key: "other")
        try store.advance()
        #expect(try store.nextWake() == nil)
        #expect(!send("A", .append, ["id": a, "key": "note", "text": "追加"]).isError)
        #expect(send("A", .append, ["id": b, "key": "note", "text": "追加"]).isError)
        #expect(send("A", .append, ["id": b, "key": "first", "text": "確認"]).isError)
        #expect(try job("A", b).messages == ["確認"])
    }

    @Test func testConcurrentReplay() throws {
        let call = Call(thread: "A", tool: .create, arguments: create)
        let shared = try #require(store)
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            #expect(!(shared.respond(call).isError))
        }
        let id = try make("A")
        let note = Call(thread: "A", tool: .append, arguments: ["id": id, "key": "note", "text": "追記"])
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            #expect(!(shared.respond(note).isError))
        }
        #expect(try store.entries().count == 1)
        #expect(try job("A", id).messages.count == 2)
    }

    @Test func testRecoverQueuedAndRunningThenFinishExactlyOnce() throws {
        let id = try make("A", seconds: "5")
        store = try Store(paths)
        #expect(try store.nextWake() == 0)
        try store.advance(now: 10)
        #expect(try store.nextWake() == 15)
        let session = try #require(job("A", id).sessionID)
        _ = try store.local(tool: .append, id: id, text: "追加")
        store = try Store(paths)
        #expect(!(try store.advance(now: 14)))
        #expect(try store.advance(now: 16))
        #expect(!(try store.advance(now: 17)))
        #expect(try store.nextWake() == nil)
        let finished = try job("A", id)
        #expect(finished.sessionID == session)
        #expect(finished.status == .completed)
        #expect(finished.messages == ["確認", "追加"])
        _ = try store.local(tool: .read, id: id, readVersion: finished.currentReadVersion)
        #expect(!(try job("A", id).unread))
    }

    @Test func testLimitsAndPagination() throws {
        for key in ["", " ", String(repeating: "x", count: 161)] {
            var invalid = create
            invalid["key"] = key
            #expect(send("A", .create, invalid).isError)
        }
        for text in ["", "  ", "x\0", String(repeating: "字", count: 2800)] {
            var invalid = create
            invalid["text"] = text
            #expect(send("A", .create, invalid).isError)
        }
        let ids = try (0..<51).map { try make("A", key: "k\($0)") }
        let first = send("A", .list).text
        #expect(!(first.contains(ids[0])))
        #expect(first.contains(#""next":"\#(ids[1])""#))
        #expect(send("A", .list, ["before": ids[1]]).text.contains(ids[0]))
        #expect(send("B", .list, ["before": ids[1]]).isError)
    }
}
