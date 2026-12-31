import Bridge
import Foundation

typealias Object = [String: Any]

func flag(_ value: Any?, is expected: Bool) -> Bool {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
    return number.boolValue == expected
}

package struct Limit: Sendable {
    let kind: String
    let model: String?
    package let title: String
    package let remaining: Double?
    package var reset: Date?
    let severity: String?
}

package struct Usage: Sendable {
    package let checked = Date()
    package var limits: [Limit]
    package let extraDisabled: Bool

    init(report: Object) throws {
        guard let rate = report["rate_limits"] as? Object, let rows = rate["limits"] as? [Object] else {
            throw Failure("利用枠を取得できません。通常枠と追加利用の状態を確認してから再開してください。")
        }
        let extra = rate["extra_usage"] as? Object
        extraDisabled = flag(extra?["is_enabled"], is: false)
        limits = try rows.map { row in
            guard let kind = row["kind"] as? String else { throw Failure.invalid }
            let model = row["model"] as? String
            let title = switch kind {
            case "session": "セッション"
            case "weekly_all": "週全体"
            case "weekly_scoped": "週 · " + (model ?? row["surface"] as? String ?? "個別")
            default: kind
            }
            let value = row["percent"] as? NSNumber
            if let value, CFGetTypeID(value) == CFBooleanGetTypeID() || !(0...100).contains(value.doubleValue) {
                throw Failure.invalid
            }
            let reset = (row["resets_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
            return Limit(kind: kind, model: model, title: title, remaining: value.map { 100 - $0.doubleValue },
                         reset: reset, severity: row["severity"] as? String)
        }
    }

    func requireNormal(_ model: Model) throws {
        guard extraDisabled else { throw Failure("追加利用が無効と確認できないため保留しました。") }
        for limit in limits {
            // Ignore only scopes known to belong to a different model.
            if limit.kind == "weekly_scoped", let name = limit.model?.lowercased() {
                if ["fable", "opus", "haiku", "sonnet"].contains(name),
                   !model.rawValue.hasPrefix("claude-" + name + "-") { continue }
                if let scoped = Model.allCases.first(where: {
                    $0.rawValue == name || $0.title.lowercased() == name
                }), scoped != model { continue }
            }
            if limit.remaining == 0 || !["normal", "warning", nil].contains(limit.severity) {
                if limit.kind == "weekly_scoped" {
                    throw Failure("\(model.title) に適用される個別の週枠が上限または制限中です。回復後に再開してください。")
                }
                throw Failure("利用上限に到達、または利用制限があります。回復後に再開してください。")
            }
        }
        guard limits.contains(where: {
            ["session", "weekly_all"].contains($0.kind) && (($0.remaining ?? 0) > 0 || $0.severity == "normal")
        }) else { throw Failure("通常枠の利用可否を確認できません。") }
    }

    mutating func supplement(_ event: Object) throws {
        guard let info = event["rate_limit_info"] as? Object else { return }
        guard !flag(info["isUsingOverage"], is: true), info["status"] as? String != "rejected" else {
            throw Failure("通常枠の上限通知を受けました。利用枠を確認してください。")
        }
        guard let at = info["resetsAt"] as? Double, let kind = info["rateLimitType"] as? String else { return }
        let target = ["five_hour": "session", "seven_day": "weekly_all"][kind]
        if let i = limits.firstIndex(where: { $0.kind == target }) {
            limits[i].reset = Date(timeIntervalSince1970: at)
        }
    }
}
