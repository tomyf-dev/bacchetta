import Bridge
import Engine
import SwiftUI

@main
struct Bacchetta {
    @MainActor static func main() {
        umask(0o077)
        do {
            let paths = try Paths()
            let listener = try Listener(paths)
            let store = try Store(paths)
            let model = MenuModel(store: store)
            model.start(listener)
            if CommandLine.arguments.contains("--headless") {
                RunLoop.main.run()
            } else {
                MenuApp.model = model
                MenuApp.main()
            }
        } catch {
            let failure = error as? Failure ?? .storage
            FileHandle.standardError.write(Data((failure.message + "\n").utf8))
            exit(EXIT_FAILURE)
        }
    }
}

private struct MenuApp: App {
    static var model: MenuModel!
    var body: some Scene {
        MenuBarExtra {
            Panel(model: Self.model)
        } label: {
            let model = Self.model!
            Image(systemName: model.problem == nil ? "wand.and.stars" : "exclamationmark.triangle")
                .accessibilityLabel("Bacchetta")
            if model.unread > 0 { Text("● \(model.unread)") }
            else if model.active > 0 { Text("\(model.active)") }
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor @Observable
final class MenuModel {
    let store: Store
    @ObservationIgnored private var worker: Task<Void, Never>?
    var filter = Panel.Filter.all
    var entries: [Entry] = []
    var selected: Entry?
    var detail: Job?
    var problem: String?
    var feedback: String?
    var drafts: [String: String] = [:]
    var unread: Int { entries.filter(\.task.unread).count }
    var active: Int { entries.filter { $0.task.status != .completed }.count }

    init(store: Store) { self.store = store }

    func start(_ listener: Listener) {
        listener.start { [store] call in
            let reply = store.respond(call)
            if !reply.isError, call.tool != .list, call.tool != .detail {
                Task { @MainActor in
                    self.refresh()
                    if call.tool == .create || call.tool == .finish { self.schedule() }
                }
            }
            return reply
        }
        _ = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { _ in listener.cleanUp() }
        refresh()
        schedule()
    }

    // No periodic reads while idle or waiting for a manual completion.
    private func schedule() {
        worker?.cancel()
        worker = Task.detached(priority: .utility) { [store] in
            do {
                while !Task.isCancelled, let wake = try store.nextWake() {
                    let delay = wake - Date().timeIntervalSince1970
                    if delay > 0 { try await Task.sleep(for: .seconds(min(delay, 60))) }
                    try Task.checkCancellation()
                    if try store.advance() { await self.refresh() }
                }
            } catch is CancellationError {
                return
            } catch {
                await self.storageError()
            }
        }
    }

    private func storageError() { problem = Failure.storage.message }

    func refresh() {
        do {
            entries = try store.entries()
            if let selected {
                let reply = try store.local(tool: .detail, id: selected.id)
                detail = try JSONDecoder().decode(Job.self, from: Data(reply.text.utf8))
            } else {
                detail = nil
            }
            problem = nil
        } catch { storageError() }
    }

    func select(_ entry: Entry?) {
        feedback = nil
        selected = entry
        detail = nil
        refresh()
    }

    func perform(_ tool: Tool, for job: Job) {
        guard selected?.id == job.id else { return }
        do {
            _ = try store.local(tool: tool, id: job.id, text: tool == .append ? drafts[job.id] : nil)
            if tool == .append { drafts[job.id] = nil }
            if tool == .finish { schedule() }
            feedback = nil
            refresh()
        } catch {
            feedback = (error as? Failure ?? .storage).message
        }
    }
}
