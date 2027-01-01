import Foundation

package enum TestState: String, Codable, Sendable {
    case unrun = "未実施", running = "テスト中", finished = "正常終了・件数不明", failed = "失敗", unknown = "確認不能"

    // Earlier versions saved exit 0 as a pass. It never meant more than a normal exit.
    package init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let state = value == "成功" ? .finished : TestState(rawValue: value) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown test state")
        }
        self = state
    }
}

package struct WorkResult: Codable, Equatable, Sendable {
    package let revision: UUID
    package let turn: Int
    package let summary: String
    package let changed: [String]
    package let diff: String
    package let unverified: [String]
    package var testState = TestState.unrun
    package var testDetail: String
    package var requested = false
    package var applied = false
    package var conflicts = [String]()
    package var warning: String?
    package var canApply: Bool { !changed.isEmpty && !applied && testState != .running && warning == nil }

    package var label: String {
        if warning != nil { return "要確認" }
        if applied { return "反映済み" }
        if testState == .running { return testState.rawValue }
        if !conflicts.isEmpty { return "競合あり" }
        if changed.isEmpty { return "変更なし" }
        return requested ? "反映の確認待ち" : "作業コピー"
    }
}

struct WorkReply: Encodable {
    let criteria: String
    let targets: [String]
    let additions: [String]
    let test: String?
    let result: WorkResult?
    let eligible: Bool

    init(_ order: WorkOrder, review: Review, status: Phase) {
        criteria = order.criteria
        targets = order.targets
        additions = order.additions
        test = order.test
        result = review.latestWork
        eligible = status == .completed && review.readyToApply
    }
}
