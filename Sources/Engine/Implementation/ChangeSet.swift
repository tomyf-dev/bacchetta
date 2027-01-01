import Bridge
import Foundation

// The agent never supplies an executable, a filesystem root or a unified diff to apply.
// Reconstruct each version independently from allowlisted inputs, comparing exact UTF-8.
struct ChangeSet {
    let summary: String
    let unverified: [String]
    let changed: [String]
    let files: [String: Data]
    static let invalid = Failure("変更案の形式・対象・原文が一致しません。変更を適用せず、確認のため保留しました。")

    init(_ answer: String, review: Review, home: String, id: String) throws {
        guard let order = review.order, let materials = review.turns.first?.materials, !materials.isEmpty
        else { throw Failure.invalid }
        try self.init(answer, order: order, materials: materials) { text in
            try Material.validateShareable(text)
            guard review.registration.redacted(text, home: home, task: id).utf8.elementsEqual(text.utf8)
            else { throw Failure("作業コピーに非公開情報が含まれる可能性があるため、変更を拒否しました。") }
        }
    }

    // JSONSerialization collapses duplicate keys. We keep the original reply for
    // session matching, so no unvalidated values may hide behind a duplicate.
    private static func memberCount(_ json: String) -> Int {
        var count = 0, quoted = false, escaped = false
        for byte in json.utf8 {
            if escaped { escaped = false }
            else if quoted && byte == UInt8(ascii: "\\") { escaped = true }
            else if byte == UInt8(ascii: "\"") { quoted.toggle() }
            else if !quoted && byte == UInt8(ascii: ":") { count += 1 }
        }
        return count
    }

    init(_ answer: String, order: WorkOrder, materials: [Material], check: (String) throws -> Void) throws {
        guard answer.utf8.count <= 65_536,
              let object = try? JSONSerialization.jsonObject(with: Data(answer.utf8)) as? Object,
              Set(object.keys) == ["summary", "unverified", "edits"],
              let summary = object["summary"] as? String, summary.utf8.count <= 4096,
              !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let unverified = object["unverified"] as? [String], unverified.count <= 32,
              let edits = object["edits"] as? [[String: String]], edits.count <= 64,
              Self.memberCount(answer) == 3 + 3 * edits.count
        else { throw Self.invalid }
        try check(summary)
        for item in unverified {
            guard !item.isEmpty, item.utf8.count <= 1024 else { throw Self.invalid }
            try check(item)
        }
        var files = [String: Data]()
        for item in materials where item.kind != .addition { files[item.path] = Data(item.content.utf8) }
        let original = files
        for edit in edits {
            guard edit.count == 3, let path = edit["path"],
                  order.targets.contains(where: { $0.utf8.elementsEqual(path.utf8) }),
                  let find = edit["find"], let replacement = edit["replace"] else { throw Self.invalid }
            try check(path)
            try check(find)
            try check(replacement)
            var bytes = files[path] ?? Data()
            let needle = Data(find.utf8)
            let range: Range<Int>
            if needle.isEmpty {
                guard bytes.isEmpty, !replacement.isEmpty else { throw Self.invalid }
                range = 0..<0
            } else {
                guard let match = bytes.range(of: needle),
                      bytes.range(of: needle, in: (match.lowerBound + 1)..<bytes.count) == nil
                else { throw Self.invalid }
                range = match
            }
            bytes.replaceSubrange(range, with: replacement.utf8)
            guard bytes.count <= 131_072 else { throw Self.invalid }
            files[path] = bytes
        }
        guard files.values.reduce(0, { $0 + $1.count }) <= 327_680 else { throw Self.invalid }
        changed = order.targets.filter { original[$0] != files[$0] }
        for path in changed {
            guard let data = files[path], let value = String(data: data, encoding: .utf8) else { throw Self.invalid }
            try check(value)
        }
        self.files = files
        self.summary = summary
        self.unverified = unverified
    }
}
