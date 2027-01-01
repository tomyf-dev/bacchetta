import Bridge
import SwiftUI

struct ConnectionPanel: View {
    @Bindable var model: MenuModel

    var body: some View {
        if let installation = model.installation, model.installedVersion != nil {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("同梱 CLI", systemImage: "terminal").font(.headline)
                        Text(verbatim: installation.command)
                            .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        if installation.homebrew {
                            Text("Homebrew で更新してもこのパスを使えます。").foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    section("チャットから依頼する", .mcp, "MCP 設定をコピー",
                            "Codex の config.toml に追加します。すでに bacchetta がある場合は、その設定だけを置き換えます。")
                    section("メモリとスキルを入力時に共有する（任意）", .hooks, "フック設定をコピー",
                            "hooks.json の各イベントに追加し、Codex で内容を確認して承認します。")
                    Divider()
                    Text("コピーした設定にはこの Mac のパスが含まれます。公開せず、既存の設定を残して統合してください。").foregroundStyle(.secondary)
                    if let error = model.connectionError { Text(verbatim: error).foregroundStyle(.red) }
                }
                .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ContentUnavailableView("同梱 CLI を確認できません", systemImage: "link.badge.plus",
                                   description: Text("インストール先の Bacchetta.app を開き直してください。"))
        }
    }

    private func section(_ title: String, _ kind: Installation.Setting, _ button: String, _ hint: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(hint).fixedSize(horizontal: false, vertical: true)
            Button(model.copiedSetting == kind ? "コピーしました" : button) {
                model.copiedSetting = nil
                do {
                    guard let installation = model.installation else { throw Failure("同梱 CLI を確認できません。") }
                    let value = try installation.settings(kind)
                    let pasteboard = NSPasteboard.general
                    pasteboard.prepareForNewContents(with: .currentHostOnly)
                    guard pasteboard.setString(value, forType: .string) else { throw Failure("コピーできませんでした。") }
                    model.copiedSetting = kind
                    model.connectionError = nil
                } catch { model.connectionError = (error as? Failure ?? .storage).message }
            }
        }
    }
}
