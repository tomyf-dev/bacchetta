import Engine
import SwiftUI

struct SearchPanel: View {
    @Bindable var model: MenuModel
    let job: Job
    let review: Review

    var body: some View {
        let account = review.registration
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: account.login.label).bold()
            Text(account.choice + " · X 検索のみ · 資料の共有なし")
            Text("検索条件は Grok に、候補の投稿URLは X に送ります。日付は UTC で、終了日は含みません。")
                .foregroundStyle(.secondary)
        }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                DisclosureGroup("Grok に渡す共通の指示", isExpanded: $model.expanded) {
                    Text(verbatim: review.instruction).font(.callout).padding(6)
                }
                ForEach(review.turns.reversed()) { turn in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("検索条件 #\(turn.number)").bold()
                            Spacer()
                            Text(turn.delivery.rawValue).font(.caption).foregroundStyle(.secondary)
                        }
                        SkillLabel(job: job, number: turn.number)
                        if turn.delivery != .discarded {
                            Text(verbatim: turn.text).font(.system(.body, design: .monospaced))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                    if let result = turn.search {
                        Label(result.status.title,
                              systemImage: result.status == .verified ? "checkmark.circle" : "info.circle")
                            .font(.headline)
                        Text(verbatim: result.detail).font(.caption).foregroundStyle(.secondary)
                        ForEach(result.posts, id: \.url) { post in
                            Divider()
                            HStack {
                                if let url = URL(string: post.url), url.scheme == "https", url.host == "x.com" {
                                    Link(destination: url) {
                                        Label("@" + post.author, systemImage: "arrow.up.right.square")
                                    }
                                }
                                Spacer()
                                Text(verbatim: post.timestamp.replacingOccurrences(of: "T", with: " ")
                                    .replacingOccurrences(of: "Z", with: " UTC"))
                                    .monospacedDigit().font(.caption)
                            }
                            Text(verbatim: post.excerpt).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }.frame(minHeight: 0, maxHeight: .infinity)
        if let reason = review.reason { Text(verbatim: reason).font(.callout).foregroundStyle(.orange) }
        if let feedback = model.feedback { Text(verbatim: feedback).foregroundStyle(.red) }
        if job.status != .cancelled {
            if account.id != model.registrations[.grok]?.id {
                Text("登録が解除されたため送信できません。").foregroundStyle(.orange)
            } else if review.busy || job.status == .verifying {
                ProgressView(review.busy ? "通常枠とログインを確認中" : "元の投稿を照合中").controlSize(.small)
            } else if let pending = review.pending {
                if review.active {
                    Text("変更した条件は現在の検索が終わるまで送信待ちです。").font(.callout)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        if let url = URL(string: "https://grok.com/dashboard/billing") {
                            Link("Grok の支払い設定を確認", destination: url)
                        }
                        Toggle("自動チャージがオフであることを確認した", isOn: Binding(
                            get: { model.confirmedSearch == pending.id }, set: { model.confirmedSearch = $0 ? pending.id : nil }
                        ))
                    }
                    Button("条件 #\(pending.number) を週次枠で検索") {
                        model.approve(job, topUpOff: model.confirmedSearch == pending.id)
                        model.confirmedSearch = nil
                    }.buttonStyle(.borderedProminent).disabled(model.confirmedSearch != pending.id)
                }
            } else {
                HStack {
                    TextField("変更後の検索条件をすべて入力", text: Binding(
                        get: { model.drafts[job.id] ?? "" }, set: { model.drafts[job.id] = $0 }
                    )).textFieldStyle(.roundedBorder)
                    Button("条件を確認") { model.perform(.append, for: job) }
                        .disabled((model.drafts[job.id] ?? "").isEmpty)
                }
            }
        }
        HStack {
            if job.unread { Button("既読にする") { model.perform(.read, for: job) } }
            Spacer()
            if review.active { Button("一時停止") { model.stop(job, cancel: false) } }
            if job.status != .cancelled {
                Button("取消", role: .destructive) { model.cancelling = true }
                    .confirmationDialog("検索を停止し、未送信の条件を破棄します。照合済みの結果は残ります。", isPresented: $model.cancelling) {
                        Button("取り消す", role: .destructive) { model.stop(job, cancel: true) }
                    }
            }
        }
    }
}
