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
