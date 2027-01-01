import Bridge
import Foundation

package struct Login: Codable, Equatable, Sendable {
    package let binary: String
    package let email: String
    package let organization: String
    package let plan: String
    package var label: String {
        (organization.hasPrefix("g1-") || organization.hasPrefix("grok-") || organization.hasPrefix("codex-")) ? "\(email) · \(plan)" : "\(email) · \(plan) · \(organization.prefix(8))"
    }
}

package struct Registration: Codable, Equatable, Sendable {
    package let id: UUID
    package let login: Login
    package var model: Model
    package var effort: String
    package var root: String?
    package var reviewer: Reviewer { model.reviewer }
    package var choice: String { model.title + " · " + (effort.isEmpty ? "エフォート非対応" : effort) }

    package init(login: Login, model: Model, effort: String, root: String?) {
        self.id = UUID()
        self.login = login
        self.model = model
        self.effort = effort
        self.root = root
    }

    func validate() throws {
        guard model.efforts.isEmpty ? effort.isEmpty : model.efforts.contains(effort) else {
            throw Failure("エフォートがモデルに対応していません。")
        }
        if reviewer == .grok && root != nil { throw Failure.invalid }
        if let root { try Material.validateRoot(root) }
    }

    // The CLI can add account and machine context to its own request. Redact
    // echoes before writing either the turn or the denormalized latest result.
    func redacted(_ text: String, home: String, task: String) -> String {
        let paths = [home + "/review-" + task, home + "/codex/work/" + task, root,
                     login.binary, home, NSHomeDirectory()]
        var value = text
        for item in [login.email, login.organization] + paths.compactMap({ $0 }) where item.count > 2 {
            let forms = [item, item.replacingOccurrences(of: "/", with: "\\/"),
                         item.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? item,
                         item.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item]
            for form in Set(forms) {
                value = value.replacingOccurrences(of: form, with: "［非表示］", options: [.caseInsensitive, .literal])
            }
        }
        return value.replacingOccurrences(of: #"/[Uu]sers/[^/\s"'<>]+"#, with: "［非表示］",
                                          options: .regularExpression)
    }

    func sameAccount(_ other: Registration?) -> Bool {
        reviewer == other?.reviewer && id == other?.id && login == other?.login
    }
}
