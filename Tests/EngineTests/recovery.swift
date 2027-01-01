import Bridge
@testable import Engine
import Foundation
import Testing

@Test func rateLimitEventsOnlySupplementExistingWindows() throws {
    var report: Usage? = try Usage(report: ["rate_limits": ["limits": [["kind": "session"], ["kind": "weekly_all"]]]])
    try Usage.applyRateLimit([:], to: &report)
    for (kind, time) in [("five_hour", 54321.0), ("seven_day", 98765.0)] {
        let info: Object = ["rateLimitType": kind, "resetsAt": time, "status": "allowed_warning", "isUsingOverage": false]
        try Usage.applyRateLimit(["rate_limit_info": info], to: &report)
    }
    #expect(report?.limits.map { $0.reset?.timeIntervalSince1970 } == [54321, 98765])
    report = nil
    #expect(throws: Failure.self) {
        try Usage.applyRateLimit(["rate_limit_info": ["status": "rejected"]], to: &report)
    }
    #expect(throws: Failure.self) {
        try Usage.applyRateLimit(["rate_limit_info": ["isUsingOverage": true]], to: &report)
    }
}

extension XSearchTests {
    @Test func onlyUniqueOrderedHistoriesAreResumable() throws {
        func verify(_ history: [String], _ turns: [(String, Delivery)], fresh: Bool = false) throws {
            var review = Review(account)
            for (text, delivery) in turns {
                try review.add(text, [])
                review.turns[review.turns.count - 1].delivery = delivery
            }
            try ACP.verifyXHistory(history, against: review, resuming: !fresh)
        }
        try verify([], [("a", .pending)], fresh: true)
        #expect(throws: Failure.self) { try verify(["a"], [("a", .pending)], fresh: true) }
        #expect(throws: Failure.self) { try verify([], [("a", .unknown)], fresh: true) }
        try verify(["a"], [("a", .unknown)])
        try verify(["a"], [("a", .processed), ("b", .unknown), ("c", .pending)])
        try verify(["a", "b"], [("a", .processed), ("b", .unknown), ("c", .pending)])
        try verify(["a", "c"], [("a", .processed), ("b", .unknown), ("c", .processed)])
        try verify(["a", "b"], [("a", .processed), ("b", .unknown), ("b", .processed)])
        try verify(["a"], [("a", .processed), ("a", .unknown)])
        let duplicates: [(String, Delivery)] = [("a", .processed), ("b", .unknown), ("b", .unknown)]
        try verify(["a"], duplicates)
        try verify(["a", "b", "b"], duplicates)
        #expect(throws: Failure.self) { try verify(["a", "b"], duplicates) }
        #expect(throws: Failure.self) { try verify(["a"], [("a", .unknown), ("a", .unknown)]) }
        #expect(throws: Failure.self) { try verify(["a"], [("a", .unknown), ("b", .unknown), ("a", .unknown)]) }
        for history in [[], ["a"], ["b"], ["b", "a"], ["a", "b", "c"], ["a", "b!"]] {
            #expect(throws: Failure.self) { try verify(history, [("a", .processed), ("b", .processed)]) }
        }
        for delivery in [Delivery.pending, .discarded, .unknown] {
            #expect(throws: Failure.self) { try verify(["a", "x"], [("a", .processed), ("b", delivery)]) }
        }
        #expect(throws: Failure.self) { try verify(["a", "b"], [("a", .processed), ("b", .pending)]) }
        #expect(throws: Failure.self) { try verify(["a", "b"], [("a", .processed), ("b", .discarded)]) }
        #expect(throws: Failure.self) { try verify([], [("a", .unknown)]) }
        #expect(throws: Failure.self) { try verify(["か\u{3099}"], [("が", .processed)]) }
        var answered = Review(account)
        try answered.add("a", [])
        answered.turns[0].delivery = .processed
        try answered.add("b", [])
        answered.turns[1].delivery = .unknown
        answered.turns[1].answer = "saved"
        #expect(throws: Failure.self) { try ACP.verifyXHistory(["a"], against: answered, resuming: true) }
    }

    private func follow(_ job: Job, _ text: String, expecting status: Phase) throws -> Job {
        _ = try store.local(tool: .append, id: job.id, text: text)
        try runner.approve(store.job(job.id), topUpOff: true)
        return try wait(job) { $0.status == status }
    }

    @Test func resumeAfterAnUnrecordedSearchNeverRepeatsIt() throws {
        let job = try create()
        try runner.approve(job, topUpOff: true)
        let first = try wait(job) { $0.status == .completed }
        try flag("drop-before-record")
        let second = try follow(job, "Xcode", expecting: .held)
        #expect(second.review?.turns.map(\.delivery) == [.processed, .unknown])
        try flag("drop-before-record", enabled: false)
        let third = try follow(job, "Swift UI", expecting: .completed)
        #expect(third.sessionID == first.sessionID)
        #expect(third.review?.turns.map(\.delivery) == [.processed, .unknown, .processed])
        #expect(third.review?.turns[1].search == nil && third.review?.turns[1].answer == nil)
        #expect(third.review?.turns[2].search?.status == .verified)
        let fourth = try follow(job, "Metal", expecting: .completed)
        #expect(fourth.sessionID == first.sessionID)
        #expect(fourth.review?.turns.map(\.delivery) == [.processed, .unknown, .processed, .processed])
        #expect(calls(job) == job.messages + ["Xcode", "Swift UI", "Metal"])
    }

    @Test func rejectAmbiguousDuplicateSearchesWithoutSending() throws {
        let job = try create()
        try runner.approve(job, topUpOff: true)
        _ = try wait(job) { $0.status == .completed }
        for fault in ["disconnect", "drop-before-record"] {
            try flag(fault)
            _ = try follow(job, "Xcode", expecting: .held)
            try flag(fault, enabled: false)
        }
        let held = try follow(job, "SwiftUI", expecting: .held)
        #expect(held.review?.pending?.text == "SwiftUI")
        #expect(calls(job) == job.messages + ["Xcode", "Xcode"])
    }

    @Test(arguments: ["drop-before-record", "drop-last", "wrong-load-id", "wrong-replay-id"])
    func rejectIncompleteOrUnrelatedHistory(_ fault: String) throws {
        let job = try create()
        let empty = fault == "drop-before-record"
        if empty { try flag(fault) }
        try runner.approve(job, topUpOff: true)
        _ = try wait(job) { $0.status == (empty ? .held : .completed) }
        if fault == "drop-last" { _ = try follow(job, "Xcode", expecting: .completed) }
        try flag(fault, enabled: !empty)
        let held = try follow(job, "SwiftUI", expecting: .held)
        #expect(held.review?.pending?.text == "SwiftUI")
        #expect(calls(job) == job.messages + (fault == "drop-last" ? ["Xcode"] : []))
    }
}
