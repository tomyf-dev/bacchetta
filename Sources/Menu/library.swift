import Bridge
import Engine
import SwiftUI

struct SkillLabel: View {
    let job: Job
    let number: Int
    var body: some View {
        if let use = job.skills?.first(where: { $0.number == number }) {
            Label {
                Text(verbatim: "\(use.name) · 第\(use.ref.split(separator: ".").last ?? "")版")
            } icon: { Image(systemName: "book.closed") }
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

@MainActor @Observable
final class LibraryEditor {
    enum Tab: String, CaseIterable {
        case memory = "メモリ"
        case skills = "スキル"
    }

    let store: Store
    var tab = Tab.memory
    var items = [Engine.LibraryItem]()
    var editing = false
    var original: Engine.LibraryItem?
    var scope = Scope.common
    var text = ""
    var skill = Skill()
    var error: String?
    var confirmingDelete = false
    var copied = false

    init(store: Store) { self.store = store }

    var visible: [Engine.LibraryItem] {
        items.filter {
            switch ($0.content, tab) {
            case (.memory, .memory), (.skill, .skills): true
            default: false
            }
        }
    }

    func load() {
        editing = false
        original = nil
        text = ""
        skill = Skill()
        copied = false
        confirmingDelete = false
        error = nil
        do { items = try store.libraryItems() }
        catch { items = []; self.error = (error as? Failure ?? .storage).message }
    }

    func edit(_ item: Engine.LibraryItem? = nil) {
        original = item
        error = nil
        copied = false
        scope = .common
        text = ""
        skill = Skill()
        switch item?.content {
        case .memory(let scope, let text): tab = .memory; self.scope = scope; self.text = text
        case .skill(let skill): tab = .skills; self.skill = skill
        case nil: break
        }
        editing = true
    }

    func save(delete: Bool = false) {
        guard editing else { return }
        do {
            if delete {
                guard let original else { return }
                try store.delete(original)
            } else {
                try store.save(tab == .memory ? .memory(scope: scope, text: text) : .skill(skill), replacing: original)
            }
            load()
        } catch { self.error = (error as? Failure ?? .storage).message }
    }

    // A local, user-initiated copy. Never edit Codex configuration or trust a hook.
    func hookSettings() throws -> String {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/bacchetta").path
        guard FileManager.default.isExecutableFile(atPath: helper) else {
            throw Failure("Bacchetta.app から開いてください。")
        }
        func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let command = "/usr/bin/env " + quote("BACCHETTA_HOME=" + store.home) + " " + quote(helper) + " hook"
        let handler: [String: Any] = ["type": "command", "command": command, "timeout": 5, "additionalContextLimit": 4096]
        let config: [String: Any] = [
            "UserPromptSubmit": [["hooks": [handler]]],
            "SessionStart": [["matcher": "^(compact|fork|clear)$", "hooks": [handler]] as [String: Any]]
        ]
        let data = try JSONSerialization.data(withJSONObject: ["hooks": config], options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    func copyHooks() {
        do {
            let json = try hookSettings()
            let pasteboard = NSPasteboard.general
            pasteboard.prepareForNewContents(with: .currentHostOnly)
            guard pasteboard.setString(json, forType: .string) else { throw Failure("コピーできませんでした。") }
            copied = true
            error = nil
        } catch { self.error = (error as? Failure ?? .storage).message }
    }
}

struct LibraryPanel: View {
    @Bindable var editor: LibraryEditor

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if editor.editing { form } else { overview }
            if let error = editor.error {
                Text(verbatim: error).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var overview: some View {
        Group {
            HStack(spacing: 14) {
                Picker("種類", selection: $editor.tab) {
                    ForEach(LibraryEditor.Tab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }.labelsHidden().pickerStyle(.segmented)
                Spacer()
                Button { editor.edit() } label: { Label("追加", systemImage: "plus") }
            }
            Text(editor.tab == .memory
                 ? "依頼先の選び方や結果の受け取り方を、話題に合わせて Codex に伝えます。"
                 : "Codex に名前と用途を伝えます。必要な能力や手順は、選んだスキルだけを読み込みます。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if editor.visible.isEmpty {
                ContentUnavailableView(editor.tab.rawValue + "はありません", systemImage: "books.vertical",
                                       description: Text("「追加」から登録できます。"))
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(editor.visible) { item in
                            Button { editor.edit(item) } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 5) {
                                        switch item.content {
                                        case .memory(let scope, let text):
                                            Text(scope.label).font(.caption.bold()).foregroundStyle(.tint)
                                            Text(verbatim: text).lineLimit(3)
                                        case .skill(let skill):
                                            Text(verbatim: skill.name).fontWeight(.semibold).lineLimit(2)
                                            Text(verbatim: skill.purpose).foregroundStyle(.secondary).lineLimit(3)
                                        }
                                    }.multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                                    Text("第\(item.version)版").monospacedDigit().foregroundStyle(.secondary)
                                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }.padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            Divider()
            HStack {
                Label("Codex との連携", systemImage: "link").font(.callout.bold())
                Spacer()
                Button(editor.copied ? "コピーしました" : "フック設定をコピー") { editor.copyHooks() }
            }
            Text("パスを含む設定です。手元の hooks.json に統合し、Codex で内容を確認して承認してください。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var form: some View {
        Group {
            HStack {
                Text(editor.tab.rawValue + (editor.original == nil ? "を追加" : "を編集")).font(.headline)
                Spacer()
                if let item = editor.original { Text("第\(item.version)版").foregroundStyle(.secondary) }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if editor.tab == .memory {
                        Picker("使う場面", selection: $editor.scope) {
                            ForEach(Scope.allCases, id: \.self) { scope in Text(scope.label).tag(scope) }
                        }.pickerStyle(.segmented)
                        field("好み", "レビューは実装者以外に頼む", $editor.text, 512, lines: 4)
                    } else {
                        field("名前", "互換性レビュー", $editor.skill.name, 80)
                        field("用途", "保存形式を変更するとき", $editor.skill.purpose, 256)
                        field("必要な能力", "新旧の読み込み処理を比較できる", $editor.skill.requires, 512)
                        field("手順", "旧版のデータが開けるか確認する", $editor.skill.steps, 4096, lines: 3)
                        field("返す結果", "影響箇所、根拠と未確認の点", $editor.skill.result, 512)
                    }
                    Text("連携中の Codex に共有されます。個人情報や秘密、プロジェクト固有の情報は入力しないでください。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(2)
            }
            HStack {
                if editor.original != nil {
                    Button("削除…", role: .destructive) { editor.confirmingDelete = true }
                        .confirmationDialog(editor.tab.rawValue + "を削除しますか？", isPresented: $editor.confirmingDelete) {
                            Button("削除", role: .destructive) { editor.save(delete: true) }
                            Button("キャンセル", role: .cancel) {}
                        } message: {
                            Text("次の依頼から使われなくなります。過去の会話とタスクの履歴は残ります。")
                        }
                }
                Spacer()
                Button("保存") { editor.save() }.buttonStyle(.borderedProminent)
            }
        }
    }

    private func field(_ title: String, _ example: String, _ binding: Binding<String>, _ limit: Int, lines: Int = 1) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).fontWeight(.medium)
                Spacer()
                Text("\(binding.wrappedValue.utf8.count) / \(limit) B").font(.caption).monospacedDigit()
                    .foregroundStyle(binding.wrappedValue.utf8.count > limit ? Color.red : Color.secondary)
            }
            TextField(example, text: binding, axis: .vertical).lineLimit(lines...max(lines, 8)).textFieldStyle(.roundedBorder)
        }
    }
}
