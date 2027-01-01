import Bridge
import Foundation

package enum Scope: String, Codable, CaseIterable, Sendable {
    case common, review, search, implementation

    package var label: String {
        switch self {
        case .common: "共通"
        case .review: "レビュー"
        case .implementation: "実装"
        case .search: "X 検索"
        }
    }
}

package struct Skill: Codable, Equatable, Sendable {
    package var name = ""
    package var purpose = ""
    package var requires = ""
    package var steps = ""
    package var result = ""
    package init() {}
}

package enum Content: Codable, Equatable, Sendable {
    case memory(scope: Scope, text: String)
    case skill(Skill)

    fileprivate func validate() throws {
        func field(_ text: String, _ limit: Int) throws {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure("空の項目があります。すべて記入してください。")
            }
            guard text.utf8.count <= limit else { throw Failure("入力が長すぎます。各欄の上限を確認してください。") }
            try Material.validateShareable(text)
        }
        switch self {
        case .memory(_, let text):
            try field(text, 512)
        case .skill(let value):
            try field(value.name, 80)
            guard !value.name.contains(where: \.isNewline) else { throw Failure("スキル名は1行で入力してください。") }
            try field(value.purpose, 256)
            try field(value.requires, 512)
            try field(value.steps, 4096)
            try field(value.result, 512)
        }
    }
}

package struct LibraryItem: Identifiable, Equatable, Sendable {
    package let id: Int
    package let version: Int
    package let content: Content

    var key: String {
        if case .skill = content { return "s\(id)" }
        return "m\(id)"
    }
    var ref: String { "\(key).\(version)" }

    // Do not encode a Skill as part of the catalog, even on first use.
    var index: [String: String] {
        switch content {
        case .memory(let scope, let text):
            ["ref": ref, "scope": scope.rawValue, "memory": text]
        case .skill(let skill):
            ["ref": ref, "name": skill.name, "purpose": skill.purpose]
        }
    }
}

package struct SkillUse: Codable, Equatable, Sendable {
    package let number: Int
    package let name: String
    package let ref: String
}

// Only version references are persisted. The CLI confirms a snapshot
// after writing it, so a concurrent edit will be sent on the next request.
struct Library {
    let db: Database

    struct Offer {
        let reply: Reply
        let confirm: () throws -> Void
    }

    private struct Shared: Codable, Equatable {
        var versions = [String: String]()
        var opened = Set<String>()
        var topic = "common"
        var resetPending: Bool?
    }

    private static let changed = Failure("共通の設定が変わりました。get_context で差分を確認し、必要なスキルを read_skill で読み直してください。")
    private static let conflict = Failure("項目が変更または削除されました。一覧から開き直してください。")

    func items() throws -> [LibraryItem] {
        try db.query("SELECT id, version, content FROM library ORDER BY id") { row in
            guard let id = try Int(row.text(0)), let version = try Int(row.text(1)) else { throw Failure.storage }
            let content = try row.decode(Content.self, 2)
            try content.validate()
            return LibraryItem(id: id, version: version, content: content)
        }
    }

    func save(_ content: Content, replacing old: LibraryItem?) throws {
        try content.validate()
        let existing = try items()
        if let old {
            guard existing.contains(old) else { throw Self.conflict }
            if old.content == content { return }
        }
        if case .skill(let new) = content {
            guard !existing.contains(where: { item in
                guard item.id != old?.id, case .skill(let skill) = item.content else { return false }
                return skill.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(new.name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
            }) else { throw Failure("同じ名前のスキルがあります。") }
        }
        let value = try Reply(content).text
        if let old {
            switch (old.content, content) {
            case (.memory, .memory), (.skill, .skill): break
            default: throw Failure.invalid
            }
            try db.execute("UPDATE library SET version = version + 1, content = ? WHERE id = ?", [value, String(old.id)])
        } else {
            try db.execute("INSERT INTO library (version, content) VALUES (1, ?)", [value])
        }
        // Leave space for removals and instructions even when the entire
        // catalog changes between two turns. Reject the whole edit on overflow.
        let after = try items()
        guard after.count <= 32, try Reply(after.map(\.index)).text.utf8.count <= 6144 else {
            throw Failure("共通メモリとスキル一覧が上限に達しました。件数を減らすか、好み・名前・用途を短くしてください。")
        }
    }

    func delete(_ item: LibraryItem) throws {
        guard try items().contains(item) else { throw Self.conflict }
        try db.execute("DELETE FROM library WHERE id = ?", [String(item.id)])
    }

    private func shared(_ thread: String) throws -> Shared {
        try db.query("SELECT state FROM shared_versions WHERE thread = ?", [thread]) {
            try $0.decode(Shared.self)
        }.first ?? Shared()
    }

    private func record(_ state: Shared, for thread: String) throws {
        if state.versions.isEmpty {
            try db.execute("DELETE FROM shared_versions WHERE thread = ?", [thread])
        } else {
            try db.execute("INSERT OR REPLACE INTO shared_versions VALUES (?, ?)", [thread, try Reply(state).text])
        }
    }

    // A category is only a relevance hint. It cannot select or start an agent.
    func context(_ call: Call) throws -> Offer {
        let args = call.arguments
        var prior = try shared(call.thread)
        let restore = args["restore"]
        let reset = restore == "reset" || prior.resetPending == true
        let topic = args["topic"] ?? (reset ? prior.topic : "common")
        guard Set(args.keys).isSubset(of: ["topic", "restore"]),
              Tool.topics.contains(topic),
              [nil, "memory", "skills", "all", "reset"].contains(restore) else { throw Failure.invalid }
        let topics = Set((topic == "both" ? "review,search" : topic).components(separatedBy: ","))
        if reset && prior.resetPending != true && !prior.versions.isEmpty {
            // If the compact/fork hook is interrupted, retry the reset on the next prompt.
            prior.resetPending = true
            try record(prior, for: call.thread)
        }
        let catalog = try items()
        var next = reset ? Shared() : prior
        next.topic = topic
        var added = [[String: String]](), changed = added, restored = added
        var removed = [String]()
        for (key, oldRef) in next.versions {
            guard let item = catalog.first(where: { $0.key == key }), item.ref == oldRef else {
                next.opened.remove(oldRef)
                removed.append(oldRef)
                next.versions[key] = nil
                continue
            }
        }
        for item in catalog {
            let category: String
            switch item.content {
            case .memory(let scope, _):
                guard scope == .common || topics.contains(scope.rawValue) else { continue }
                category = "memory"
            case .skill:
                category = "skills"
            }
            if next.versions[item.key] == nil {
                if !reset, let old = prior.versions[item.key] {
                    changed.append(item.index.merging(["replaces": old]) { _, new in new })
                    removed.removeAll { $0 == old }
                } else {
                    added.append(item.index)
                }
                next.versions[item.key] = item.ref
            } else if restore == category || restore == "all" {
                restored.append(item.index)
            }
        }
        struct Delta: Encodable {
            let added, changed, restored: [[String: String]]?
            let removed: [String]?
            let reset: Bool?
        }
        let reply = try Reply(Delta(added: added.isEmpty ? nil : added, changed: changed.isEmpty ? nil : changed,
                                    restored: restored.isEmpty ? nil : restored, removed: removed.isEmpty ? nil : removed.sorted(),
                                    reset: reset ? true : nil))
        guard reply.text.utf8.count <= 8192 else { throw Failure.storage }
        return Offer(reply: reply) {
            if next != prior, !prior.versions.isEmpty || !next.versions.isEmpty { try record(next, for: call.thread) }
        }
    }

    func open(_ call: Call) throws -> Offer {
        guard call.arguments.count == 1, let ref = call.arguments["ref"] else { throw Failure.invalid }
        var state = try shared(call.thread)
        guard let item = try items().first(where: { $0.ref == ref }), case .skill(let skill) = item.content,
              state.resetPending != true, state.versions[item.key] == ref else { throw Self.changed }
        let reply = try Reply(["ref": ref, "name": skill.name, "purpose": skill.purpose,
                               "requires": skill.requires, "steps": skill.steps, "result": skill.result])
        return Offer(reply: reply) {
            if state.opened.insert(ref).inserted { try record(state, for: call.thread) }
        }
    }

    func selected(_ call: Call, number: Int) throws -> SkillUse? {
        let state = try shared(call.thread)
        let ref = call.arguments["skill"]
        if state.versions.isEmpty && ref == nil { return nil } // Direct requests still work without hooks.
        let catalog = try items()
        guard state.resetPending != true, Set(state.versions.values).isSubset(of: catalog.map(\.ref)) else { throw Self.changed }
        guard let ref else { return nil }
        guard state.opened.contains(ref), let item = catalog.first(where: { $0.ref == ref }),
              case .skill(let skill) = item.content else { throw Self.changed }
        return SkillUse(number: number, name: skill.name, ref: ref)
    }

    func checkPending(_ use: SkillUse) throws {
        guard try items().contains(where: { $0.ref == use.ref }) else {
            throw Failure("使用したスキルが更新または削除されました。未送信の依頼を取り消し、元のチャットで依頼し直してください。")
        }
    }
}
