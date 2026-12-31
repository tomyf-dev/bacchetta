import Engine
import SwiftUI

struct AccountSummary: View {
    @Bindable var model: MenuModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Claude Code", systemImage: "person.crop.circle").bold()
                Spacer()
                if model.registration != nil {
                    Button(model.working ? "確認中…" : "利用枠を更新") { model.checkUsage() }.disabled(model.working)
                }
                Button(model.registration == nil ? "登録する" : "設定") { model.openSettings() }
            }
            if let account = model.registration {
                Text(verbatim: account.login.label).lineLimit(1).truncationMode(.middle)
                Text(account.choice).foregroundStyle(.secondary)
                if let failure = model.usageFailure {
                    Text("取得失敗 · " + failure).foregroundStyle(.orange)
                }
                if let usage = model.usage {
                    HStack {
                        Text(usage.extraDisabled ? "追加利用オフ" : "追加利用オフを確認できません")
                            .foregroundStyle(usage.extraDisabled ? Color.secondary : Color.orange)
                        Spacer()
                        Text(usage.checked, format: .dateTime.month().day().hour().minute().second())
                        Text("確認")
                    }
                    ForEach(usage.limits.indices.prefix(4), id: \.self) { i in
                        LimitRow(limit: usage.limits[i])
                    }
                    if usage.limits.count > 4 { Text("すべての枠は設定で確認できます") }
                } else if model.usageFailure == nil { Text("利用枠は未取得です").foregroundStyle(.secondary) }
            } else { Text("未登録 · 設計案のレビューには CLI の登録が必要です。").foregroundStyle(.secondary) }
        }.font(.caption).padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct LimitRow: View {
    let limit: Limit
    var body: some View {
        HStack(spacing: 5) {
            Text(verbatim: limit.title)
            Spacer()
            if let left = limit.remaining {
                Text(left > 0 && left < 0.1 ? "残り 0.1% 未満" : "残り \(left.formatted(.number.precision(.fractionLength(0...1))))%")
                    .bold().foregroundStyle(left == 0 ? Color.red : Color.primary)
            } else { Text("残量不明") }
            if let date = limit.reset {
                Text(date, format: .dateTime.month().day().hour().minute())
                Text("リセット")
            } else { Text("リセット不明") }
        }.monospacedDigit()
    }
}

struct AccountPanel: View {
    @Bindable var model: MenuModel


    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("公式 CLI とログイン").font(.headline)
                if model.registration == nil {
                    Text("Claude Code 2.1.354 にログインし、which claude の結果を貼り付けます。")
                    HStack {
                        TextField("CLI の絶対パス", text: $model.binary)
                            .onChange(of: model.binary) { model.login = nil }
                        Button(model.working ? "確認中…" : "ログインを確認") { model.inspect() }
                            .disabled(model.binary.isEmpty || model.working)
                    }
                }
                if let login = model.login {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: login.label).bold()
                        Text(verbatim: login.binary).font(.caption).foregroundStyle(.secondary)
                    }.textSelection(.enabled)
                    Divider()
                    Text("新しいレビューの設定").font(.headline)
                    Picker("モデル", selection: $model.model) {
                        ForEach(Model.allCases, id: \.self) { Text($0.title) }
                    }.onChange(of: model.model) { model.effort = model.model.efforts.isEmpty ? "" : "medium" }
                    if model.model.efforts.isEmpty { Text("エフォート非対応") }
                    else {
                        Picker("エフォート", selection: $model.effort) {
                            ForEach(model.model.efforts, id: \.self) { Text($0) }
                        }
                    }
                    Text("契約と組織の許可が必要です。共通枠・対象の個別枠の上限や設定の不一致は保留し、別モデルや追加利用に切り替えません。")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("資料フォルダの絶対パス（任意）", text: $model.root)
                    Text("空欄なら設計案のみ。指定すると、すべての連携チャットがこの中の指定ファイルを依頼時に保存できます。差分には Git のルートを指定します。外部送信には毎回確認が必要です。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        if model.registration != nil {
                            Button("登録解除", role: .destructive) { model.removing = true }
                                .confirmationDialog("履歴は残り、以前のタスクは再開できなくなります。", isPresented: $model.removing) {
                                    Button("解除する", role: .destructive) { model.save(remove: true) }
                                }
                        }
                        Spacer()
                        Button(model.registration == nil ? "このアカウントで登録" : "新規依頼の設定を保存") {
                            model.save()
                        }.buttonStyle(.borderedProminent)
                    }.disabled(model.working)
                    if let usage = model.usage {
                        Divider()
                        Text("利用枠").font(.headline)
                        ForEach(usage.limits.indices, id: \.self) { i in LimitRow(limit: usage.limits[i]) }
                    }
                }
                if let feedback = model.feedback { Text(feedback).foregroundStyle(.red) }
            }.textFieldStyle(.roundedBorder).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
