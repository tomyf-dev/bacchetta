import Engine
import SwiftUI

struct AccountSummary: View {
    @Bindable var model: MenuModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Reviewer.allCases, id: \.self) { kind in
                if kind != .claude { Divider() }
                row(kind)
            }
        }
        .font(.caption).controlSize(.small).padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private func row(_ kind: Reviewer) -> some View {
        let account = model.registrations[kind]
        let expanded = model.showingLimits == kind
        let checking = model.checking.contains(kind)
        let usage = model.reports[kind]
        HStack {
            if let account {
                Button { model.showingLimits = expanded ? nil : kind } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").frame(width: 10)
                        Text(kind.title).bold()
                        Text(account.choice).foregroundStyle(.secondary).lineLimit(1)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help("利用枠を表示").accessibilityHint("クリックして利用枠を表示")
                Spacer()
                Button(checking ? "確認中…" : "利用枠を更新") {
                    model.showingLimits = kind
                    model.checkUsage(kind)
                }.disabled(checking)
            } else {
                Text(kind.title).bold()
                Spacer()
                Text("未登録").foregroundStyle(.secondary)
            }
            Button(account == nil ? "登録する" : "設定") { model.openSettings(kind) }
        }
        if let account {
            if let failure = model.usageFailures[kind], usage == nil {
                Text("取得失敗 · " + failure).foregroundStyle(.orange).lineLimit(2).help(failure)
            }
            if expanded {
                Text(verbatim: account.login.label).lineLimit(1).truncationMode(.middle)
                if let usage {
                    HStack {
                        Text(kind == .grok
                             ? (usage.extraDisabled ? "自動チャージは手動確認" : "支払い設定を確認してください")
                             : (usage.extraDisabled ? "追加利用オフ" : "追加利用オフを確認できません"))
                            .foregroundStyle(usage.extraDisabled ? Color.secondary : Color.orange)
                        Spacer()
                        Text(usage.checked, format: .dateTime.month().day().hour().minute().second())
                        Text("確認")
                    }
                    ForEach(usage.limits.indices.prefix(4), id: \.self) { i in
                        LimitRow(limit: usage.limits[i])
                    }
                    if usage.limits.count > 4 { Text("すべての枠は設定で確認できます") }
                } else if model.usageFailures[kind] == nil {
                    Text("利用枠は未取得です").foregroundStyle(.secondary)
                }
            }
        }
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
                    switch model.reviewer {
                    case .claude: Text("Claude Code 2.1.354 にログインし、which claude の結果を貼り付けます。")
                    case .agy: Text("Antigravity CLI 1.6.7 で Google にログインし、which agy の結果を貼り付けます。確認時に本文のない会話を開き、プランを照合します。")
                    case .grok: Text("Grok Build 1.0.122 で xAI にログインし、which grok の結果を貼り付けます。登録後、同じログインで週次枠を照会します。API キーは使いません。")
                    }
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
                    Text(model.reviewer == .grok ? "新しい X 検索の設定" : "新しいレビューの設定").font(.headline)
                    Picker("モデル", selection: $model.model) {
                        ForEach(model.reviewer.models, id: \.self) { Text($0.title) }
                    }.onChange(of: model.model) { model.effort = model.model.efforts.isEmpty ? "" : "medium" }
                    if model.model.efforts.isEmpty { Text("エフォート非対応") }
                    else {
                        Picker("エフォート", selection: $model.effort) {
                            ForEach(model.model.efforts, id: \.self) { Text($0) }
                        }
                    }
                    if model.reviewer == .grok {
                        Text("検索条件だけを送ります。週次枠の上限、追加クレジット残高、設定の不一致や不明点があるときは保留します。自動チャージは検索前にご確認ください。")
                            .font(.callout)
                        if let url = URL(string: "https://grok.com/dashboard/billing") {
                            Link("Grok の支払い設定を開く", destination: url)
                        }
                    } else {
                        Text(model.reviewer == .agy
                             ? "Gemini の通常枠を使います。設定の不一致や上限到達時は保留し、別のモデルや追加クレジットに切り替えません。"
                             : "共通枠・対象の個別枠の上限や設定の不一致は保留し、別のモデルや追加利用に切り替えません。")
                            .font(.caption).foregroundStyle(.secondary)
                        TextField("資料フォルダの絶対パス（任意）", text: $model.root)
                        Text("空欄なら設計案のみ。指定すると、すべての連携チャットがこの中の指定ファイルを依頼時に保存できます。差分には Git のルートを指定します。2人に同じ資料を渡す場合は両方に同じフォルダを指定します。外部送信には毎回確認が必要です。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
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
                    }.disabled(model.working || model.checking.contains(model.reviewer))
                    if let usage = model.usage {
                        Divider()
                        HStack {
                            Text("利用枠").font(.headline)
                            Spacer()
                            Text(usage.checked, format: .dateTime.month().day().hour().minute().second())
                            Text("確認")
                        }.font(.caption)
                        ForEach(usage.limits.indices, id: \.self) { i in LimitRow(limit: usage.limits[i]) }
                    }
                }
                if let feedback = model.feedback { Text(feedback).foregroundStyle(.red) }
            }.textFieldStyle(.roundedBorder).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
