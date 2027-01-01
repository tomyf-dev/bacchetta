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
