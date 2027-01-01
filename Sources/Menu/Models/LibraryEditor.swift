import Bridge
import Engine
import SwiftUI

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
        confirmingDelete = false
        error = nil
        do { items = try store.libraryItems() }
        catch { items = []; self.error = (error as? Failure ?? .storage).message }
    }

    func edit(_ item: Engine.LibraryItem? = nil) {
        original = item
        error = nil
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
}
