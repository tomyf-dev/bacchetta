import Engine
import SwiftUI

struct ReviewPanel: View {
    @Bindable var model: MenuModel
    let job: Job
    let review: Review

    var body: some View {
        let account = review.registration
        let registration = model.registrations[account.reviewer]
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
            Text(account.choice + " · 資料のみ · 編集・実行・外部ツールなし")
            if let root = account.root { Text(verbatim: root).foregroundStyle(.secondary) }
            Text(account.reviewer == .codex
                 ? "作業用の ChatGPT に送信し、通常の一覧と別に履歴を保存します。Codex が実行環境の情報を加える場合があります。"
                 : account.reviewer == .claude
                 ? "Claude Code がログインメールや専用作業フォルダのパスを依頼に加える場合があります。"
                 : "Google に送信します。agy が会話履歴を保存し、独自のコンテキストを加える場合があります。")
                .fixedSize(horizontal: false, vertical: true)
        }.font(.caption).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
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
                    if let answer = turn.answer {
                        Label(account.reviewer.title + " · 静的レビュー", systemImage: "text.bubble").font(.headline)
                        Text(verbatim: answer).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }.frame(minHeight: 0, maxHeight: .infinity)
        if let reason = review.reason { Text(verbatim: reason).font(.callout).foregroundStyle(.orange) }
        if let feedback = model.feedback { Text(verbatim: feedback).foregroundStyle(.red) }
        if job.status != .cancelled {
            if account.id != registration?.id {
                Text("登録が解除されたため送信できません。").foregroundStyle(.orange)
            } else if job.status == .verifying {
                ProgressView("回答と履歴を照合中").controlSize(.small)
            } else if review.busy {
                ProgressView("ログイン・利用枠・実行条件を確認中").controlSize(.small)
            } else if let pending = review.pending {
                Button(job.sessionID == nil ? "依頼 #\(pending.number) の内容を確認して送信" :
                        "追記 #\(pending.number) を確認して\(review.active ? "送信" : "再開")") {
                    model.approve(job)
                }.buttonStyle(.borderedProminent)
            } else {
                HStack {
                    TextField("追記・質問への回答", text: Binding(
                        get: { model.drafts[job.id] ?? "" }, set: { model.drafts[job.id] = $0 }
                    ), axis: .vertical).lineLimit(1...3).textFieldStyle(.roundedBorder)
                    Button(review.active ? "送信" : "再開して送信") {
                        model.approve(job, message: model.drafts[job.id])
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
            if review.active { Button("一時停止") { model.stop(job, cancel: false) } }
            if job.status != .cancelled {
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
