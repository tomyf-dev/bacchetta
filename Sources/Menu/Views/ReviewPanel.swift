import Engine
import SwiftUI

struct ReviewPanel: View {
    @Bindable var model: MenuModel
    let job: Job
    let review: Review

    var body: some View {
        let account = review.registration
        let registration = model.registrations[account.reviewer]
        let order = review.order
        let result = review.latestWork
        let showingWork = result != nil && !model.showHistory
        let runningTest = result?.testState == .running
        if let other = model.entries.first(where: { $0.id == review.peerID && $0.task.peerID == job.id }) {
            Button { model.select(other) } label: {
                HStack {
                    Label("同時に依頼した \(other.task.agent)", systemImage: "rectangle.2.swap")
                    Spacer()
                    Text(other.task.status.rawValue)
                    Image(systemName: "chevron.right")
                }.font(.caption)
            }.buttonStyle(.borderless)
        }
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: account.login.label).bold()
            Text(account.choice + (order == nil ? " · 資料のみ · 編集・実行・外部ツールなし" : " · 実装 · 指定した作業コピーのみ"))
            if let root = account.root {
                Text(verbatim: root).lineLimit(2).truncationMode(.middle).foregroundStyle(.secondary)
            }
            if !showingWork {
                Text(account.reviewer == .codex
                     ? "作業用の ChatGPT に送信し、通常の一覧と別に履歴を保存します。Codex が実行環境の情報を加える場合があります。"
                     : account.reviewer == .claude
                     ? "Claude Code がログインメールや専用作業フォルダのパスを依頼に加える場合があります。"
                     : "Google に送信します。agy が会話履歴を保存し、独自のコンテキストを加える場合があります。")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.font(.caption).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        if result != nil {
            Picker("実装の詳細", selection: $model.showHistory) {
                Text("変更とテスト").tag(false)
                Text("依頼と会話").tag(true)
            }.labelsHidden().pickerStyle(.segmented)
        }
        if showingWork, let order, let result {
            ImplementationPanel(model: model, job: job, order: order, result: result)
                .id(result.revision)
        } else {
            conversation(account, registration)
        }
        controls(account, registration, showingWork, runningTest)
    }

    private func conversation(_ account: Registration, _ registration: Registration?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if review.order != nil {
                    Label("送信後も元のファイルは変わりません。テストと反映は別々に確認します。",
                          systemImage: "doc.on.doc").font(.callout)
                }
                DisclosureGroup("Bacchetta が加える指示", isExpanded: $model.expanded) {
                    Text(verbatim: review.instruction).font(.callout).padding(8)
                }
                ForEach(review.turns) { turn in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(turn.number == 1 ? "Bacchetta からの送信内容" : "Bacchetta からの追記").bold()
                            Spacer()
                            Text(turn.delivery.rawValue).font(.caption)
                                .foregroundStyle(turn.delivery == .pending ? Color.orange : Color.secondary)
                        }
                        SkillLabel(job: job, number: turn.number)
                        if turn.delivery != .discarded {
                            Text(verbatim: turn.prompt).fixedSize(horizontal: false, vertical: true)
                            if let root = account.root {
                                ForEach(turn.materials.indices, id: \.self) { i in
                                    Comparison(model: model, key: "\(turn.id)-\(i)", material: turn.materials[i], root: root, home: model.store.home,
                                               enabled: registration?.root == root && registration?.id == account.id)
                                }
                            }
                        }
                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                    if let work = turn.work {
                        Label(account.reviewer.title + " · 実装案", systemImage: "text.bubble").font(.headline)
                        Text(verbatim: work.summary)
                        DisclosureGroup("この回答の差分とテスト") {
                            Text(verbatim: work.testState.rawValue + " · " + work.testDetail)
                            Text(verbatim: work.diff).font(.system(.caption, design: .monospaced))
                        }
                    } else if let answer = turn.answer,
                              review.order == nil || answer.hasPrefix("質問：") {
                        Label(account.reviewer.title + (review.order == nil ? " · 静的レビュー" : " · 質問"), systemImage: "text.bubble").font(.headline)
                        Text(verbatim: answer).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }.frame(minHeight: 0, maxHeight: .infinity)
    }

    @ViewBuilder private func controls(_ account: Registration, _ registration: Registration?,
                                       _ showingWork: Bool, _ runningTest: Bool) -> some View {
        let implementation = review.order != nil
        let closed = job.status == .cancelled || review.latestWork?.applied == true || review.latestWork?.warning != nil
        if let reason = review.reason { Text(verbatim: reason).font(.callout).foregroundStyle(.orange) }
        if let feedback = model.feedback { Text(verbatim: feedback).foregroundStyle(.red) }
        if !closed {
            if account.id != registration?.id || (implementation && registration?.root != account.root) {
                Text("登録または許可フォルダが変わったため操作できません。").foregroundStyle(.orange)
            } else if job.status == .verifying {
                ProgressView(runningTest ? "テスト実行中" : "回答と履歴を照合中").controlSize(.small)
            } else if review.busy {
                ProgressView("ログイン・利用枠・実行条件を確認中").controlSize(.small)
            } else if let pending = review.pending, implementation && (showingWork || review.active) {
                Text("追記 #\(pending.number) は送信待ちです。前の回答後に「依頼と会話」で確認してください。")
                    .font(.callout).foregroundStyle(.orange)
            } else if let pending = review.pending {
                Button(job.sessionID == nil ? (implementation ? "変更範囲を確認して実装を依頼" : "依頼 #\(pending.number) の内容を確認して送信") :
                        "追記 #\(pending.number) を確認して\(review.active ? "送信" : "再開")") {
                    model.approve(job)
                }.buttonStyle(.borderedProminent)
            } else if !showingWork {
                HStack {
                    TextField("追記・質問への回答", text: Binding(
                        get: { model.drafts[job.id] ?? "" }, set: { model.drafts[job.id] = $0 }
                    ), axis: .vertical).lineLimit(1...3).textFieldStyle(.roundedBorder)
                    Button(implementation ? "追記を準備" : review.active ? "送信" : "再開して送信") {
                        if implementation { model.perform(.append, for: job) }
                        else { model.approve(job, message: model.drafts[job.id]) }
                    }.buttonStyle(.borderedProminent)
                        .disabled((model.drafts[job.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if review.canResume && [.paused, .held].contains(job.status) {
                    Button("「\(Runner.continuation)」を送信して再開") {
                        model.approve(job, message: Runner.continuation)
                    }
                }
            }
        }
        HStack {
            if job.unread { Button("既読にする") { model.perform(.read, for: job) } }
            Spacer()
            if review.active { Button(runningTest ? "テストを停止" : "一時停止") { model.stop(job, cancel: false) } }
            if !closed {
                Button("取消", role: .destructive) { model.cancelling = true }
                    .confirmationDialog("実行を停止し、未送信分を破棄します。回答は残ります。", isPresented: $model.cancelling) {
                        Button("取り消す", role: .destructive) { model.stop(job, cancel: true) }
                    }
            }
        }
    }
}

private struct Comparison: View {
    @Bindable var model: MenuModel
    let key: String
    let material: Engine.Material
    let root: String
    let home: String
    let enabled: Bool
    private func compare() {
        guard enabled else { return }
        model.comparisons[key] = nil
        Task {
            model.comparisons[key] = await Task.detached { [material, root, home] in
                material.comparison(root: root, home: home)
            }.value
        }
    }

    var body: some View {
        HStack {
            Text(verbatim: material.path).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(enabled ? model.comparisons[key] ?? "比較中…" : "許可解除済み")
            if enabled { Button("再比較") { compare() } }
        }.font(.caption).foregroundStyle(.secondary)
            .onAppear { compare() }
    }
}
