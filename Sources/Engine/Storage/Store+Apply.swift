import Bridge
import Foundation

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
