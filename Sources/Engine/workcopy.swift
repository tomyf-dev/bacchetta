import Bridge
import Darwin
import Foundation

// Work products are immutable. A new reply gets a new directory, even on the same task.
struct WorkCopy {
    let order: WorkOrder
    let materials: [Material]
    let changes: ChangeSet
    let revision: UUID
    let number: Int
    let home: String
    let folder: String

    init(_ job: Job, home: String) throws {
        guard let review = job.review, let order = review.order, UUID(uuidString: job.id) != nil,
              let materials = review.turns.first?.materials, !materials.isEmpty,
              let turn = review.turns.last(where: { $0.answer != nil }), let answer = turn.answer
        else { throw Failure.invalid }
        self.order = order
        self.materials = materials
        self.home = home
        revision = turn.id
        number = turn.number
        folder = home + "/work/" + job.id + "/" + turn.id.uuidString
        changes = try ChangeSet(answer, review: review, home: home, id: job.id)
    }

    static let modified = Failure("作業コピーが変わったか、内容を照合できません。元には反映しません。")

    private static func directory(_ path: String, fresh: Bool) throws {
        if mkdir(path, 0o700) != 0 && (errno != EEXIST || fresh) { throw Failure.permissions }
        let fd = open(path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.permissions }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700
        else { throw Failure.permissions }
    }

    // Only the approved files are copied. Never clone the project or its Git configuration.
    func populate(_ root: String) throws {
        for material in materials {
            let path = material.path
            try Material.validatePath(path)
            var parent = root
            for name in path.components(separatedBy: "/").dropLast() {
                parent += "/" + name
                try Self.directory(parent, fresh: false)
            }
            guard let data = changes.files[path] else { continue }
            let fd = open(root + "/" + path, O_CREAT | O_WRONLY | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
            guard fd >= 0 else { throw Failure.permissions }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try file.write(contentsOf: data)
            try file.close()
        }
    }

    func verify() throws {
        for material in materials {
            let path = material.path
            guard let (_, text) = try? Original.capture(folder, path),
                  text.map({ Data($0.utf8) }) == changes.files[path] else { throw Self.modified }
        }
    }

    func build() throws -> WorkResult {
        try Self.directory(home + "/work", fresh: false)
        try Self.directory((folder as NSString).deletingLastPathComponent, fresh: false)
        try Self.directory(folder, fresh: true)
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(atPath: folder) } }
        try populate(folder)
        try verify()
        var diff = ""
        for path in changes.changed {
            guard let source = materials.first(where: { $0.path == path }), let data = changes.files[path]
            else { throw Failure.invalid }
            diff += try Self.difference(source, data, home: home)
            guard diff.utf8.count <= 262_144 else { throw Failure("差分が大きすぎます。変更範囲を絞ってください。") }
        }
        keep = true
        return WorkResult(revision: revision, turn: number, summary: changes.summary, changed: changes.changed,
                          diff: diff, unverified: changes.unverified,
                          testDetail: order.test == nil ? "テスト指定なし" : "メニューから実行できます")
    }

    static func difference(_ source: Material, _ after: Data, home: String) throws -> String {
        let path = home + "/diff-" + UUID().uuidString
        try directory(path, fresh: true)
        defer { try? FileManager.default.removeItem(atPath: path) }
        try Data(source.content.utf8).write(to: URL(fileURLWithPath: path + "/a"), options: .withoutOverwriting)
        try after.write(to: URL(fileURLWithPath: path + "/b"), options: .withoutOverwriting)
        let old = source.kind == .addition ? "/dev/null" : "a/" + source.path
        let data = try Child("/usr/bin/diff", ["-u", "-L", old, "-L", "b/" + source.path, "a", "b"],
                             at: path, environment: ["LC_ALL": "C", "PATH": "/usr/bin:/bin"])
            .collect(limit: 262_144, seconds: 3, allow: [1])
        guard let diff = String(data: data, encoding: .utf8), diff.hasPrefix("--- "), diff.contains("\n@@ ")
        else { throw Failure("変更の差分を確認できません。") }
        return diff
    }
}

extension Review {
    // Called only from a local control with the exact version the user inspected.
    func verifiedCopy(_ shown: Job, job: Job, account: Registration?, home: String) throws -> WorkCopy {
        guard job.status == .completed, shown.status == .completed,
              job.id == shown.id, !active, !busy, pending == nil,
              let result = turns.last?.work, !result.applied, result.warning == nil,
              result.testState != .running, shown.review?.turns.last?.work == result,
              registration == shown.review?.registration, registration.sameAccount(account),
              registration.root != nil, registration.root == account?.root else { throw Channel.mismatch }
        let copy = try WorkCopy(job, home: home)
        guard result.revision == copy.revision, result.changed == copy.changes.changed else { throw WorkCopy.modified }
        try copy.verify()
        return copy
    }
}

extension Store {
    // There is deliberately no socket route here. request_apply only sets a flag.
    // The warning is committed before staging or exchanging any file. If the process dies,
    // it is still there after restart and blocks another attempt. Only a confirmed result removes it.
    // checkpoint runs before each exchange, and once more before the result is saved.
    package func apply(_ shown: Job, checkpoint: (Int) throws -> Void = { _ in }) throws {
        do {
            try withApplyTransactions(shown.id) { write in
                var start: (root: String, copy: WorkCopy, result: WorkResult, unread: Bool)?
                try write { job, review, account in
                    guard review.readyToApply, let root = review.registration.root,
                          let index = review.turns.indices.last, let result = review.turns[index].work
                    else { throw Failure.invalid }
                    let copy = try review.verifiedCopy(shown, job: job, account: account, home: home)
                    start = (root, copy, result, job.unread)
                    review.turns[index].work?.requested = false
                    review.turns[index].work?.warning = Transfer.uncertain.message
                    job.unread = true
                }
                guard let (root, copy, before, unread) = start else { throw Failure.storage }
                func record(_ result: WorkResult, unread: Bool) throws {
                    try write { job, review, _ in
                        guard let index = review.turns.indices.last,
                              review.turns[index].work?.revision == before.revision else { throw Channel.mismatch }
                        review.turns[index].work = result
                        job.unread = unread
                    }
                }
                let transfer = Transfer()
                var result = before
                do {
                    result.conflicts = try transfer.install(root: root, order: copy.order, materials: copy.materials,
                                                           changes: copy.changes, beforeExchange: checkpoint)
                    result.requested = false
                    result.applied = result.conflicts.isEmpty
                    try checkpoint(copy.changes.changed.count)
                    try record(result, unread: true)
                } catch {
                    // Keep the warning unless both the files and the record are back to their previous state.
                    do {
                        try transfer.finish(commit: false)
                        try record(before, unread: unread)
                    } catch { throw Transfer.uncertain }
                    throw error
                }
                do { try transfer.finish(commit: true) } catch {
                    result.warning = Transfer.uncertain.message
                    try? record(result, unread: true)
                    throw Transfer.uncertain
                }
            }
        } catch { throw (error as? Failure) ?? Failure.storage }
    }
}
