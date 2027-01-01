package struct XResult: Codable, Sendable {
    package enum Status: String, Codable, Sendable {
        case verified, empty, noVerifiedPosts, unconfirmed, failed

        package var label: String {
            switch self {
            case .verified: "投稿を確認"
            case .empty: "該当なし"
            case .noVerifiedPosts: "投稿未確認"
            case .unconfirmed: "実行未確認"
            case .failed: "検索失敗"
            }
        }

        package var title: String {
            switch self {
            case .verified: "条件に合う投稿を確認"
            case .empty: "該当なし（検索結果が明示的に0件）"
            case .noVerifiedPosts: "検索完了・条件に合う投稿を確認できない"
            case .unconfirmed: "検索の実行を確認できない"
            case .failed: "検索失敗"
            }
        }
    }
    package let status: Status
    package let posts: [XPost]
    package let detail: String
    var summary: String { status.title + "。" + detail }
}
