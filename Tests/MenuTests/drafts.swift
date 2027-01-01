import Bridge
@testable import Engine
@testable import Menu
import Foundation
import Testing

private struct Offline: ReviewClient {
    func usage(_ registration: Registration) throws -> Usage { throw Failure("模擬") }
    func connect(_ review: Review, id: String, session: String, resume: Bool) throws -> Channel { throw Failure("模擬") }
}

@MainActor @Test(arguments: [true, false]) func draftSurvivesFixedContinuation(_ fixed: Bool) throws {
    let base = "/private/tmp/" + UUID().uuidString
    defer { try? FileManager.default.removeItem(atPath: base) }
    try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    let store = try Store(Paths(directory: base + "/local"))
    let login = Login(binary: "/test/claude", email: "review@example.invalid", organization: "test-org", plan: "pro")
    try store.configure(Registration(login: login, model: .haiku, effort: "low", root: nil))
    for key in ["a", "b"] {
        let reply = store.respond(Call(thread: "A", tool: .create, arguments: ["key": key, "agent": "claude", "text": "確認"]))
        try #require(!reply.isError, "\(reply.text)")
    }
    let entries = try store.entries()
    let id = entries[0].id, other = entries[1].id
    try store.update(id) { job, review, _ in
        job.status = .paused
        job.sessionID = UUID().uuidString.lowercased()
        review.sessionConfirmed = true
        review.turns[0].delivery = .answered
    }
    let model = MenuModel(store: store, app: URL(fileURLWithPath: base + "/none.app"))
    model.runner = Runner(store: store, client: Offline(), changed: {})
    model.refresh()
    model.select(model.entries.first { $0.id == id })
    model.drafts = [id: "未送信の下書き", other: "別タスクの下書き"]
    model.approve(try #require(model.detail), message: fixed ? Runner.continuation : model.drafts[id])
    #expect(model.feedback == nil)
    #expect(try store.job(id).messages.last == (fixed ? Runner.continuation : "未送信の下書き"))
    #expect(model.drafts[id] == (fixed ? "未送信の下書き" : nil))
    #expect(model.drafts[other] == "別タスクの下書き")
}

@MainActor @Test func staleReadRefreshesTheVisibleResult() throws {
    let base = "/private/tmp/" + UUID().uuidString
    defer { try? FileManager.default.removeItem(atPath: base) }
    let store = try Store(Paths(directory: base))
    let login = Login(binary: "/test/claude", email: "review@example.invalid", organization: "test-org", plan: "pro")
    try store.configure(Registration(login: login, model: .haiku, effort: "low", root: nil))
    let reply = store.respond(Call(thread: "A", tool: .create, arguments: ["key": "a", "agent": "claude", "text": "確認"]))
    try #require(!reply.isError)
    let id = try #require(store.entries().first?.id)
    try store.update(id) { job, _, _ in job.unread = true }
    let model = MenuModel(store: store, app: URL(fileURLWithPath: base + "/none.app"))
    model.runner = Runner(store: store, client: Offline(), changed: {})
    model.select(try store.entries().first)
    let seen = try #require(model.detail)
    try store.update(id) { job, _, _ in job.unread = true }
    model.perform(.read, for: seen)
    let latest = try #require(model.detail)
    #expect(model.feedback != nil && latest.unread && seen.currentReadVersion != latest.currentReadVersion)
    model.perform(.read, for: latest)
    #expect(model.feedback == nil && model.detail?.unread == false)
}
