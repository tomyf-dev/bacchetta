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
    @ObservationIgnored lazy var runner = Runner(store: store) { [weak self] in
        Task { @MainActor [weak self] in self?.refresh() }
    }
    var reviewer = Reviewer.claude
    var registrations = [Reviewer: Registration]()
    var reports = [Reviewer: Usage]()
    var usageFailures = [Reviewer: String]()
    var checking = Set<Reviewer>()
    var showingLimits: Reviewer?
    var registration: Registration? { registrations[reviewer] }
    var usage: Usage? { reports[reviewer] }
    var working = false
    var settings = false
    var showingLibrary = false
    var showingConnection = false
    var copiedSetting: Installation.Setting?
    var connectionError: String?
    let installation: Installation?
    var installedVersion: String?
    @ObservationIgnored lazy var library = LibraryEditor(store: store)
    var removing = false
    var cancelling = false
    var confirmedSearch: UUID?
    struct Decision {
        let snapshot: Job
        let apply: Bool
    }
    var decision: Decision?
    var showHistory = false
    var expanded = false
    var comparisons: [String: String] = [:]
    var binary = ""
    var customCodex = false
    var login: Login?
    var signingIn: CodexCLI.SignIn?
    private var cancelledLogin = false

    func cancelSignIn() {
        cancelledLogin = true
        signingIn?.cancel()
    }

    var codexOptions: [Model: [String]] = [:]
    var availableModels: [Model] {
        reviewer == .codex ? reviewer.models.filter { codexOptions[$0] != nil } : reviewer.models
    }
    var availableEfforts: [String] { reviewer == .codex ? (codexOptions[model] ?? []) : model.efforts }

    func selectEffort() {
        effort = availableEfforts.contains("medium") ? "medium" : (availableEfforts.first ?? "")
    }
    var root = ""
    var model = Model.haiku
    var effort = "medium"
    var filter = Panel.Filter.all
    var entries: [Entry] = []
    var selected: Entry?
    var detail: Job?
    var problem: String?
    var feedback: String?
    var drafts: [String: String] = [:]
    var unread: Int { entries.filter(\.task.unread).count }
    var active: Int { entries.filter { ![.completed, .cancelled].contains($0.task.status) || $0.task.waiting == true }.count }

    init(store: Store, app: URL = Bundle.main.bundleURL) {
        self.store = store
        installation = try? Installation(app: app, home: store.home)
        checkVersion()
    }

    func checkVersion() {
        installedVersion = try? installation?.installedVersion()
    }

    func start(_ listener: Listener) {
        listener.start(share: store.share) { [store] call in
            let reply = store.respond(call)
            if !reply.isError, [.create, .pair, .search, .implement, .apply, .append, .finish, .read].contains(call.tool) {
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
            for kind in Reviewer.allCases {
                registrations[kind] = try store.account(kind)
                reports[kind] = registrations[kind].flatMap { runner.report($0.id) }
            }
            if let id = selected?.id { selected = entries.first { $0.id == id } }
            let previous = detail?.review
            detail = try selected.map { try store.job($0.id) }
            if let review = detail?.review, review.order != nil {
                if previous?.latestWork?.revision != review.latestWork?.revision { showHistory = false }
                if review.pending != nil || detail?.status == .question { showHistory = true }
                if decision?.snapshot.review?.latestWork != review.latestWork ||
                    decision?.snapshot.status != detail?.status { decision = nil }
            }
            problem = nil
        } catch { storageError() }
    }

    func select(_ entry: Entry?) {
        feedback = nil
        selected = entry
        comparisons = [:]
        cancelling = false
        confirmedSearch = nil
        decision = nil
        showHistory = false
        expanded = entry?.task.waiting == true && entry?.task.implementation == nil && entry?.task.agent != Reviewer.grok.title
        detail = nil
        refresh()
    }

    func openSettings(_ kind: Reviewer) {
        reviewer = kind
        removing = false
        login = registration?.login
        binary = login?.binary ?? (kind == .codex ? CodexCLI.bundled : "")
        customCodex = kind == .codex && binary != CodexCLI.bundled
        codexOptions = [:]
        root = registration?.root ?? ""
        model = registration?.model ?? (kind.models.first ?? .haiku)
        effort = registration?.effort ?? "medium"
        feedback = nil
        settings = true
        if kind == .codex && registration != nil { inspect() }
    }

    func signIn() {
        guard !working, reviewer == .codex, !checking.contains(.codex), !binary.isEmpty else { return }
        guard !entries.contains(where: { $0.task.agent == Reviewer.codex.title &&
            [.running, .checking, .verifying].contains($0.task.status) }) else {
            feedback = "進行中の Codex の依頼を一時停止してからログインしてください。"
            return
        }
        let path = binary
        login = registration?.login
        cancelledLogin = false
        codexOptions = [:]
        working = true
        feedback = nil
        Task {
            defer { signingIn = nil; working = false }
            do {
                let flow = try await Task.detached { [store] in try CodexCLI(home: store.home).signIn(path) }.value
                signingIn = flow
                guard binary == path, NSWorkspace.shared.open(flow.url) else {
                    flow.cancel()
                    throw Failure("ログイン画面を開けません。")
                }
                try await Task.detached { try flow.finish() }.value
                signingIn = nil
                guard !cancelledLogin else { throw Failure.invalid }
                try await inspectCodex(path)
                if registration != nil { checkUsage(.codex) }
            } catch {
                feedback = cancelledLogin ? "ログインを中止しました。" : (error as? Failure ?? .offline).message
            }
        }
    }

    private func inspectCodex(_ path: String) async throws {
        let found = try await Task.detached { [store] in try CodexCLI(home: store.home).identify(path) }.value
        guard binary == path, reviewer == .codex, settings else { return }
        guard registration == nil || registration?.login == found.login else {
            throw Failure("登録した作業用のログインと異なります。元のログインを確認してください。")
        }
        login = found.login
        codexOptions = found.options
        if registration == nil, let first = availableModels.first {
            model = first
            selectEffort()
        } else if !availableEfforts.contains(effort) {
            feedback = "元のモデルまたはエフォートは現在選べません。新規依頼用に選び直してください。"
        }
    }

    func inspect() {
        let path = binary
        guard !working else { return }
        let kind = reviewer
        if registration == nil { login = nil }
        if kind == .codex { codexOptions = [:] }
        working = true
        feedback = nil
        Task {
            defer { working = false }
            do {
                if kind == .codex {
                    try await inspectCodex(path)
                    return
                }
                let found = try await Task.detached { [store] () throws -> Login in
                    switch kind {
                    case .codex: throw Failure.invalid
                    case .claude: return try ClaudeCLI(home: store.home).identify(path)
                    case .agy: return try AntigravityCLI(home: store.home).identify(path)
                    case .grok: return try GrokCLI(home: store.home).identify(path)
                    }
                }.value
                if binary == path && reviewer == kind && settings { login = found }
            } catch { feedback = (error as? Failure ?? .storage).message }
        }
    }

    func save(remove: Bool = false) {
        guard let login, !working else { return }
        do {
            if remove {
                guard !entries.contains(where: { $0.task.agent == reviewer.title && [.running, .checking, .verifying].contains($0.task.status) })
                else { throw Failure("実行中のタスクを一時停止してください。") }
                try store.configure(nil, for: reviewer)
                self.login = nil
                binary = ""
                root = ""
            } else {
                guard reviewer != .codex || availableEfforts.contains(effort) else { throw Failure.invalid }
                var value = registration ?? Registration(login: login, model: model, effort: effort, root: nil)
                value.root = root.isEmpty ? nil : root
                value.model = model
                value.effort = effort
                try store.configure(value, for: reviewer)
            }
            settings = false
            feedback = nil
            usageFailures[reviewer] = nil
            refresh()
            if !remove {
                showingLimits = reviewer
                checkUsage(reviewer)
            }
        } catch { feedback = (error as? Failure ?? .storage).message }
    }

    func checkUsage(_ kind: Reviewer) {
        guard let account = registrations[kind], checking.insert(kind).inserted else { return }
        usageFailures[kind] = nil
        Task {
            defer { checking.remove(kind) }
            do {
                let result = try await Task.detached { [runner] in try runner.refresh(account) }.value
                if registrations[kind] == account { reports[kind] = result }
            } catch {
                guard registrations[kind] == account else { return }
                usageFailures[kind] = (error as? Failure ?? .storage).message
                reports[kind] = nil
            }
        }
    }

    func approve(_ job: Job, message: String? = nil, topUpOff: Bool = false) {
        guard selected?.id == job.id else { return }
        do {
            try runner.approve(job, message: message, topUpOff: topUpOff)
            // The fixed continuation text is not the draft. Clear only what was actually sent.
            if let message, drafts[job.id]?.utf8.elementsEqual(message.utf8) == true { drafts[job.id] = nil }
            feedback = nil
            refresh()
        } catch { feedback = (error as? Failure ?? .storage).message }
    }

    func confirm(_ shown: Job, apply: Bool) {
        guard selected?.id == shown.id, detail?.id == shown.id, detail?.review?.latestWork == shown.review?.latestWork else { return }
        do {
            if apply { try store.apply(shown) }
            else { try runner.runTest(shown) }
            feedback = nil
        } catch { feedback = (error as? Failure ?? .storage).message }
        refresh()
    }

    func stop(_ job: Job, cancel: Bool) {
        guard selected?.id == job.id else { return }
        do {
            try runner.stop(job, cancel: cancel)
            if cancel { drafts[job.id] = nil }
            feedback = nil
            refresh()
        } catch { feedback = (error as? Failure ?? .storage).message }
    }

    func perform(_ tool: Tool, for job: Job) {
        guard selected?.id == job.id else { return }
        do {
            _ = try store.local(tool: tool, id: job.id, text: tool == .append ? drafts[job.id] : nil,
                                readVersion: job.currentReadVersion)
            if tool == .append { drafts[job.id] = nil }
            if tool == .finish { schedule() }
            feedback = nil
            refresh()
        } catch {
            if tool == .read { refresh() }
            feedback = (error as? Failure ?? .storage).message
        }
    }
}
