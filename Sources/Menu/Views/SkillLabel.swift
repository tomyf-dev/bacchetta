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
