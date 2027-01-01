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
    let reviewer: Reviewer

    init(report: Object) throws {
        reviewer = .claude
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

    // agy reports fractions remaining, whereas Claude reports percentages consumed.
    // Never promote spare capacity in the third-party pool to a Gemini allowance.
    init(antigravity report: Object, creditsDisabled: Bool) throws {
        reviewer = .agy
        extraDisabled = creditsDisabled
        let missing = Failure("Antigravity の通常枠を確認できません。ログインと利用枠を確認してください。")
        guard report["status"] as? String == "SUCCESS", report["num_turns"] as? Int == 0,
              let command = report["command"] as? Object, command["name"] as? String == "usage",
              let data = command["data"] as? Object, let groups = data["groups"] as? [Object] else { throw missing }
        var seen = Set<String>()
        var parsed = [Limit]()
        let date = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for group in groups {
            guard let buckets = group["buckets"] as? [Object] else { throw missing }
            for bucket in buckets {
                guard let id = bucket["id"] as? String, let window = bucket["window"] as? String,
                      seen.insert(id).inserted else { throw missing }
                let pool: String
                if id == "gemini-" + window { pool = "Gemini" }
                else if id == "3p-" + window { pool = "Claude / GPT" }
                else { continue }
                let label = ["weekly": "週", "5h": "5時間"][window]
                guard let label else { throw missing }
                var percent: Double?
                if let raw = bucket["remaining_fraction"], !(raw is NSNull) {
                    guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                          (0...1).contains(value.doubleValue) else { throw missing }
                    percent = value.doubleValue * 100
                }
                let reset = (bucket["reset_time"] as? String).flatMap { date.date(from: $0) ?? fractional.date(from: $0) }
                parsed.append(Limit(kind: id, model: pool, title: pool + " · " + label,
                                    remaining: percent, reset: reset, severity: nil))
            }
        }
        guard parsed.contains(where: { $0.model == "Gemini" }) else { throw missing }
        limits = parsed
    }

    // "STATE_NONE" is not proof that auto top-up is disabled. Require
    // the menu confirmation as well as an unspent, zero prepaid balance.
    init(grok report: Object, now: Date = Date()) throws {
        reviewer = .grok
        let missing = Failure("Grok の週次枠を確認できません。ログインと利用枠を確認してください。")
        guard let config = report["config"] as? Object, let period = config["currentPeriod"] as? Object,
              period["type"] as? String == "USAGE_PERIOD_TYPE_WEEKLY" else { throw missing }
        func instant(_ raw: Any?) -> Date? {
            guard let text = raw as? String else { return nil }
            let iso = ISO8601DateFormatter()
            if let date = iso.date(from: text) { return date }
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return iso.date(from: text)
        }
        let start = instant(period["start"]), reset = instant(period["end"])
        var remaining: Double?
        if let raw = config["creditUsagePercent"], !(raw is NSNull) {
            guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  (0...100).contains(value.doubleValue) else { throw missing }
            remaining = 100 - value.doubleValue
        }
        limits = [Limit(kind: "grok-week", model: nil, title: "Grok · 週", remaining: remaining,
                        reset: reset, severity: nil)]
        func zero(_ value: Any?) -> Bool {
            guard let object = value as? Object else { return false }
            if let n = object["val"] as? NSNumber { return CFGetTypeID(n) != CFBooleanGetTypeID() && n.doubleValue == 0 }
            return object["val"] as? String == "0"
        }
        guard let start, let reset, start <= now, now < reset,
              abs(reset.timeIntervalSince(start) - 604_800) < 1,
              instant(config["billingPeriodStart"]) == start, instant(config["billingPeriodEnd"]) == reset,
              flag(config["isUnifiedBillingUser"], is: true),
              let additional = config["additionalUsageLimit"] as? Object,
              additional["state"] as? String == "STATE_NONE", zero(additional["spent"]),
              zero(config["prepaidBalance"]), config["onDemandCap"] == nil, config["onDemandUsed"] == nil,
              !config.keys.contains(where: { $0.lowercased().contains("auto") })
        else { extraDisabled = false; return }
        extraDisabled = true
    }

    // The backend's explicit ordinary-usage decision is independent of the
    // displayed percentages. A missing window is not an exhausted window.
    init(codex report: Object, plan: String) throws {
        reviewer = .codex
        let missing = Failure("Codex の通常枠と契約を照合できません。")
        let bucket: Object
        if let map = report["rateLimitsByLimitId"], !(map is NSNull) {
            guard let value = (map as? Object)?["codex"] as? Object else { throw missing }
            bucket = value
        } else {
            guard let value = report["rateLimits"] as? Object else { throw missing }
            bucket = value
        }
        guard bucket["limitId"] as? String == "codex", bucket["planType"] as? String == plan else { throw missing }
        var parsed = [Limit]()
        for name in ["primary", "secondary"] {
            guard let row = bucket[name], !(row is NSNull) else { continue }
            guard let values = row as? Object else { throw missing }
            func number(_ key: String) throws -> Double? {
                guard let raw = values[key], !(raw is NSNull) else { return nil }
                guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                      value.doubleValue.isFinite else { throw missing }
                return value.doubleValue
            }
            let used = try number("usedPercent")
            if let used, !(0...100).contains(used) { throw missing }
            let reset = try number("resetsAt")
            if let reset, !(1...253_402_300_799).contains(reset) { throw missing }
            let title: String
            if let duration = try number("windowDurationMins") {
                guard (1...525_600).contains(duration), duration.rounded() == duration else { throw missing }
                let minutes = Int(duration)
                if minutes == 10_080 { title = "週" }
                else if minutes.isMultiple(of: 60) { title = "\(minutes / 60)時間" }
                else { title = "\(minutes)分" }
            } else { title = name == "primary" ? "利用枠 1" : "利用枠 2" }
            parsed.append(Limit(kind: name, model: nil, title: title, remaining: used.map { 100 - $0 },
                                reset: reset.map { Date(timeIntervalSince1970: $0) }, severity: nil))
        }
        limits = parsed.isEmpty ? [Limit(kind: "codex", model: nil, title: "通常枠",
                                         remaining: nil, reset: nil, severity: nil)] : parsed
        let spend = bucket["spendControlReached"]
        let reached = bucket["rateLimitReachedType"]
        let credits = bucket["credits"]
        let noPaidBalance = credits == nil || credits is NSNull ||
            (flag((credits as? Object)?["hasCredits"], is: false) && flag((credits as? Object)?["unlimited"], is: false))
        extraDisabled = flag(report["ordinaryUsageAllowed"], is: true) && noPaidBalance &&
            (spend == nil || spend is NSNull || flag(spend, is: false)) && (reached == nil || reached is NSNull)
    }

    func requireNormal(_ model: Model) throws {
        guard reviewer == model.reviewer else { throw Failure.invalid }
        if reviewer == .codex {
            guard !limits.contains(where: { $0.remaining == 0 }) else {
                throw Failure("Codex の通常枠が上限に達しました。回復後に再開してください。")
            }
            guard extraDisabled else {
                throw Failure("Codex の通常枠の利用可否、利用制限または追加クレジットの状態を確認してください。")
            }
            return
        }
        if reviewer == .grok {
            guard let remaining = limits.first?.remaining else { throw Failure("Grok の週次枠の残量を確認できません。") }
            guard remaining > 0 else { throw Failure("Grok の週次枠が上限です。回復後に再開してください。") }
            guard extraDisabled else { throw Failure("Grok の対象期間・課金先・追加利用の条件を確認できないため保留しました。") }
            return
        }
        if reviewer == .agy {
            guard extraDisabled else { throw Failure("Google の追加クレジットが無効と確認できないため保留しました。") }
            let applicable = limits.filter { $0.model == "Gemini" }
            if let exhausted = applicable.first(where: { $0.remaining == 0 }) {
                throw Failure("\(exhausted.title) の残量がありません。回復後に再開してください。")
            }
            guard applicable.contains(where: { ($0.remaining ?? 0) > 0 }) else {
                throw Failure("Gemini の通常枠の利用可否を確認できません。")
            }
            return
        }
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

    // A failed refresh may have cleared the cached report during generation.
    // The decision to stop must still be made for every incoming event.
    static func applyRateLimit(_ event: Object, to report: inout Usage?) throws {
        guard let info = event["rate_limit_info"] as? Object else { return }
        guard !flag(info["isUsingOverage"], is: true), info["status"] as? String != "rejected" else {
            throw Failure("通常枠の上限通知を受けました。利用枠を確認してください。")
        }
        guard let at = info["resetsAt"] as? Double, let kind = info["rateLimitType"] as? String else { return }
        let target = ["five_hour": "session", "seven_day": "weekly_all"][kind]
        if let i = report?.limits.firstIndex(where: { $0.kind == target }) {
            report?.limits[i].reset = Date(timeIntervalSince1970: at)
        }
    }
}
