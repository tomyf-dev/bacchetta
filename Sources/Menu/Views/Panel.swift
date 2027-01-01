import Bridge
import Engine
import SwiftUI

struct Panel: View {
    @Bindable var model: MenuModel

    enum Filter: String, CaseIterable {
        case all = "すべて"
        case active = "進行中"
        case unread = "未読"
    }

    private var rows: [Entry] {
        model.entries.filter {
            switch model.filter {
            case .all: true
            case .active: ![.completed, .cancelled].contains($0.task.status) || $0.task.waiting == true
            case .unread: $0.task.unread
            }
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                if model.showingConnection {
                    Button { model.showingConnection = false } label: { Label("一覧", systemImage: "chevron.left") }
                    Text("Codex 連携").bold()
                } else if model.showingLibrary {
                    Button {
                        if model.library.editing { model.library.load() }
                        else { model.showingLibrary = false }
                    } label: {
                        Label(model.library.editing ? "キャンセル" : "一覧", systemImage: "chevron.left")
                    }
                    Text("メモリとスキル").bold()
                } else if model.settings {
                    Button { model.settings = false; model.feedback = nil } label: { Label("一覧", systemImage: "chevron.left") }
                        .disabled(model.working)
                    Text(model.reviewer.title).bold()
                } else if model.selected != nil {
                    Button { model.select(nil) } label: { Label("一覧", systemImage: "chevron.left") }
                } else {
                    Label("Bacchetta", systemImage: "wand.and.stars").font(.headline)
                }
                Spacer()
                Text("進行中 \(model.active)　未読 \(model.unread)").monospacedDigit()
            }
            if let problem = model.problem { Text(problem).foregroundStyle(.red) }
            if let installed = model.installedVersion, installed != Installation.version {
                Label("起動中は v\(Installation.version) です。作業完了後に開き直すと v\(installed) が起動します。",
                      systemImage: "arrow.clockwise").font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.showingConnection {
                ConnectionPanel(model: model)
            } else if model.showingLibrary {
                LibraryPanel(editor: model.library)
            } else if model.settings {
                AccountPanel(model: model)
            } else if let entry = model.selected, let job = model.detail {
                if let review = job.review {
                    heading(entry, job.status, job.unread)
                    if review.isSearch {
                        SearchPanel(model: model, job: job, review: review).id(job.id)
                    } else {
                        ReviewPanel(model: model, job: job, review: review).id(job.id)
                    }
                } else { conversation(entry, job) }
            } else {
                AccountSummary(model: model)
                Picker("絞り込み", selection: $model.filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue) }
                }.labelsHidden().pickerStyle(.segmented)
                if rows.isEmpty {
                    ContentUnavailableView(model.filter == .all ? "依頼はまだありません" : "該当する依頼はありません",
                                           systemImage: "tray",
                                           description: Text(model.registrations.isEmpty
                                               ? "「Codex 連携」で接続を設定し、依頼したい担当を登録してください。"
                                               : "Codex からレビューや実装、X 検索を依頼できます。"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(rows) { entry in
                                Button { model.select(entry) } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        heading(entry, entry.task.status, entry.task.unread)
                                        Text(verbatim: entry.task.title).lineLimit(2).multilineTextAlignment(.leading)
                                        if let state = entry.task.implementation {
                                            Label("実装 · " + state, systemImage: "doc.badge.gearshape")
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                        if entry.task.status == .held {
                                            Label("保留の理由を確認", systemImage: "pause.circle").font(.caption)
                                                .foregroundStyle(.secondary)
                                        } else if entry.task.waiting == true && entry.task.implementation == nil {
                                            Label("送信待ちの内容を確認", systemImage: "paperplane").font(.caption).foregroundStyle(.orange)
                                        } else if entry.task.notes > 0 && entry.task.implementation == nil {
                                            Text("追記 \(entry.task.notes) 件").font(.caption).foregroundStyle(.secondary)
                                        }
                                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            Divider()
            HStack {
                if model.showingConnection {
                    Text("Bacchetta v\(Installation.version)").foregroundStyle(.secondary)
                } else if model.showingLibrary {
                    Text("全プロジェクト共通 · この Mac に保存").foregroundStyle(.secondary)
                } else if !model.settings && model.selected == nil {
                    Button {
                        model.library.load()
                        model.showingLibrary = true
                    } label: {
                        Label("メモリとスキル", systemImage: "books.vertical")
                    }.controlSize(.small)
                    Button {
                        model.checkVersion()
                        model.copiedSetting = nil
                        model.connectionError = nil
                        model.showingConnection = true
                    } label: {
                        Label("Codex 連携", systemImage: "link")
                    }.controlSize(.small)
                } else {
                    Text("依頼は担当ごとに確認して送信").foregroundStyle(.secondary)
                }
                Spacer()
                Button("終了") { NSApplication.shared.terminate(nil) }
            }.font(.caption)
        }
        .padding(16)
        .frame(width: 460, height: 610)
        .onAppear { model.refresh(); model.checkVersion() }
    }

    private func heading(_ entry: Entry, _ status: Phase, _ unread: Bool) -> some View {
        HStack {
            if unread { Image(systemName: "circle.fill").foregroundStyle(.blue).accessibilityLabel("未読") }
            Text("\(entry.task.agent == "mock" ? "模擬" : entry.task.agent) · チャット \(entry.chat)").bold()
            Text(Date(timeIntervalSince1970: entry.task.created), format: .dateTime.month().day().hour().minute().second())
            Spacer()
            HStack(spacing: 3) {
                if status == .completed, let search = entry.task.searchStatus {
                    let checked = search == .verified || search == .empty
                    Image(systemName: checked ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(checked ? Color.green : Color.orange)
                    Text(search.label)
                } else {
                    if status == .completed { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                    if status == .held { Image(systemName: "pause.circle.fill").foregroundStyle(.orange) }
                    Text(entry.task.manual && status == .running ? "作業中・手動" : status.rawValue)
                }
            }.fontWeight(.medium).fixedSize()
        }.font(.caption).monospacedDigit()
    }

    @ViewBuilder private func conversation(_ entry: Entry, _ job: Job) -> some View {
        heading(entry, job.status, job.unread)
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(job.messages.indices, id: \.self) { index in
                    let state = job.status == .queued ? "送信待ち" : job.status == .running ? "受付済み" : "反映済み"
                    SkillLabel(job: job, number: index + 1)
                    message(index == 0 ? "依頼" : "追記 \(index) ・ \(state)", job.messages[index])
                }
                if let result = job.result { message("模擬担当からの結果", result) }
            }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }
        if let feedback = model.feedback { Text(feedback).foregroundStyle(.red) }
        if job.status == .completed {
            if job.unread { Button("既読にする") { model.perform(.read, for: job) } }
        } else {
            TextField("この会話に追記", text: Binding(
                get: { model.drafts[job.id] ?? "" },
                set: { model.drafts[job.id] = $0 }
            ), axis: .vertical)
                .lineLimit(1...4).textFieldStyle(.roundedBorder)
            HStack {
                if job.status == .running {
                    Button("模擬完了") { model.perform(.finish, for: job) }
                }
                Spacer()
                Button("追記する") { model.perform(.append, for: job) }
                    .disabled((model.drafts[job.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func message(_ label: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        }
    }
}
