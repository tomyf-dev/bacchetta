import Bridge
import Foundation

package enum Phase: String, Codable, Sendable {
    case approval = "未送信・確認待ち"
    case checking = "送信条件の確認中"
    case verifying = "回答の照合中"
    case held = "保留"
    case paused = "一時停止"
    case question = "回答待ち"
    case cancelled = "取消済み"
    case queued = "未送信"
    case running = "作業中"
    case completed = "完了"
}

package struct Job: Identifiable, Codable, Sendable {
    package let id: String
    package private(set) var agent = "mock"
    package let created: TimeInterval
    package let seconds: Int
    package var messages: [String]
    package var status = Phase.queued
    package var sessionID: String?
    package var deadline: TimeInterval?
    package var result: String?
    // Rotate even when the previous result is still unread. A test, a reply
    // and an apply can all update the same turn and work revision.
    package var unread = false {
        didSet { if unread { readVersion = UUID().uuidString } }
    }
    package var readVersion: String?
    package var currentReadVersion: String { readVersion ?? "0" } // Pre-versioned history.
    package var review: Review?
    // Metadata belongs to the local history, never to the worker's prompt.
    package var skills: [SkillUse]?

    mutating func record(_ skill: SkillUse?) {
        guard let skill else { return }
        skills = (skills ?? []) + [skill]
    }

    init(registration: Registration, text: String, materials: [Material], order: WorkOrder? = nil) throws {
        self.init(text: text, seconds: 0, now: Date().timeIntervalSince1970)
        agent = registration.reviewer.title
        status = .approval
        review = Review(registration, order: order)
        try review?.add(text, materials)
    }

    init(text: String, seconds: Int, now: TimeInterval) {
        id = UUID().uuidString
        created = now
        self.seconds = seconds
        messages = [text]
    }

    mutating func append(_ text: String) throws {
        guard status != .cancelled, review != nil || status != .completed else { throw Failure("完了したタスクには追記できません。") }
        guard messages.count < 64, messages.reduce(text.utf8.count, { $0 + $1.utf8.count }) <= 65_536
        else { throw Failure("会話の上限に達しました。") }
        messages.append(text)
    }

    // Only the local mock has deterministic, side-effect-free restarts.
    mutating func advance(now: TimeInterval) {
        if status == .queued {
            status = .running
            sessionID = UUID().uuidString
            deadline = seconds == 0 ? nil : now + Double(seconds)
        } else if status == .running {
            complete()
        }
    }

    mutating func complete() {
        status = .completed
        deadline = nil
        unread = true
        result = "模擬応答です。依頼と追記 \(messages.count - 1) 件を反映しました。実際の作業は行っていません。\n"
            + messages.enumerated().map { ($0 == 0 ? "依頼" : "追記 \($0)") + "：\($1)" }.joined(separator: "\n")
    }

    var wake: String? {
        if status == .queued { return "0" }
        return deadline.map { String($0) }
    }
}

package struct Summary: Identifiable, Codable, Sendable {
    package let id: String
    package let agent: String
    package let created: TimeInterval
    package let status: Phase
    package let unread: Bool
    package let title: String
    package let manual: Bool
    package let notes: Int
    package let waiting: Bool?
    package let peerID: String?
    package let searchStatus: XResult.Status?
    package let implementation: String?

    init(_ job: Job) {
        id = job.id
        peerID = job.review?.peerID
        implementation = job.review?.order == nil ? nil : (job.review?.latestWork?.label ?? "実装依頼")
        searchStatus = job.status == .completed ? job.review?.turns.last(where: { $0.search != nil })?.search?.status : nil
        agent = job.agent
        created = job.created
        status = job.status
        unread = job.unread
        let scalars = (job.messages.first ?? "").unicodeScalars
        title = String(scalars.prefix(80)) + (scalars.count > 80 ? "…" : "")
        manual = job.seconds == 0 && job.review == nil
        notes = job.messages.count - 1
        waiting = job.review.map { $0.pending != nil || $0.latestWork?.requested == true }
    }
}
