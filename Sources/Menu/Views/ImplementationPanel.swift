import Engine
import SwiftUI

struct ImplementationPanel: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var model: MenuModel
    let job: Job
    let order: WorkOrder
    let result: WorkResult

    var body: some View {
        let account = job.review?.registration
        let current = account.flatMap { model.registrations[$0.reviewer] }
        let enabled = job.status == .completed && job.review?.turns.last?.work == result
            && account?.id == current?.id && account?.root == current?.root
            && !result.applied && result.warning == nil && result.testState != .running
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(result.label == "作業コピー" ? "元には未反映" : result.label,
                          systemImage: result.warning != nil ? "exclamationmark.triangle" : result.applied ? "checkmark.circle" : "doc.on.doc").bold()
                    Spacer()
                    Text("テスト " + result.testState.rawValue).fontWeight(.medium)
                        .foregroundStyle(result.testState == .failed ? removed : Color.secondary)
                }
                if result.requested {
                    Text("元へ反映する前に差分とテスト結果を確認してください。").foregroundStyle(.orange)
                }
                if let message = result.warning {
                    Text(verbatim: message).foregroundStyle(.red)
                } else if !result.conflicts.isEmpty {
                    Label("依頼後に変更があったため、今回の反映を中止しました。", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text(verbatim: result.conflicts.joined(separator: "\n")).font(.body.monospaced())
                    Text("最新の内容で作業するには、改めて実装を依頼してください。")
                        .font(.caption).foregroundStyle(.secondary)
                } else if job.review?.turns.last?.id != result.revision {
                    Text("前回の回答です。以降の指示はこの差分に含まれません。").foregroundStyle(.orange)
                }
                Text(verbatim: result.summary)
                if !result.changed.isEmpty {
                    Text("依頼時点からの差分 · \(result.changed.count) 件").font(.caption).foregroundStyle(.secondary)
                    ScrollView(.horizontal) {
                        Text(diff).font(.system(.callout, design: .monospaced)).fixedSize().lineSpacing(3)
                            .padding(10)
                    }.background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
                Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow {
                        Text("テスト").foregroundStyle(.secondary)
                        Text(verbatim: (order.test.map { $0 + " · " } ?? "") + result.testDetail)
                    }
                    GridRow {
                        Text("未確認").foregroundStyle(.secondary)
                        Text(verbatim: result.unverified.isEmpty ? "担当からの申告なし" : result.unverified.joined(separator: "\n"))
                    }
                    GridRow {
                        Text("完了条件").foregroundStyle(.secondary)
                        Text(verbatim: order.criteria)
                    }
                }.font(.callout)
            }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }.frame(maxHeight: .infinity)
        Group {
            if enabled {
                HStack {
                    if order.test != nil {
                        Button(result.testState == .unrun ? "テストを実行…" : "再テスト…") {
                            model.decision = MenuModel.Decision(snapshot: job, apply: false)
                        }
                    }
                    Spacer()
                    if result.canApply {
                        Button("元に反映…") { model.decision = MenuModel.Decision(snapshot: job, apply: true) }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .confirmationDialog(model.decision?.apply == true ? "元のファイルに反映しますか？" : "作業コピーでテストしますか？",
                            isPresented: Binding(get: { model.decision != nil }, set: { if !$0 { model.decision = nil } }),
                            titleVisibility: .visible, presenting: model.decision) { choice in
                Button(choice.apply ? "この差分を反映" : "テストを実行") {
                    model.confirm(choice.snapshot, apply: choice.apply)
                }
                Button("戻る", role: .cancel) {}
            } message: { choice in
                if choice.apply {
                    Text(verbatim: "テスト " + result.testState.rawValue + "\n" + (account?.root ?? "") + "\n"
                         + result.changed.joined(separator: "\n") + "\n競合があれば反映しません。")
                } else {
                    Text(verbatim: (order.test ?? "") + "\n変更したコードも実行されます。内容と提供元を信頼できる場合だけ実行してください。\n確認できるのは終了コードだけです。テストの関数が呼ばれたかと件数は確認できません。")
                }
            }
    }

    private var added: Color { scheme == .dark ? .green : Color(red: 0.02, green: 0.39, blue: 0.19) }
    private var removed: Color { scheme == .dark ? .red : Color(red: 0.68, green: 0.11, blue: 0.10) }

    private var diff: AttributedString {
        if result.diff.utf8.count > 32_768 { return AttributedString(result.diff) }
        var output = AttributedString()
        for row in result.diff.dropLast(result.diff.hasSuffix("\n") ? 1 : 0).components(separatedBy: "\n") {
            var line = AttributedString(row + "\n")
            if row.hasPrefix("+") { line.foregroundColor = added }
            if row.hasPrefix("-") { line.foregroundColor = removed }
            if row.hasPrefix("@@") { line.foregroundColor = .secondary }
            output.append(line)
        }
        return output
    }
}
