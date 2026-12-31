import Bridge

extension Tool {
    var definition: [String: Any] {
        let id = "元のチャットで取得したタスクID。対象が曖昧ならユーザーに内容で確認し、送らない。"
        let key = "操作ごとに新しい一意の依頼キー（英数字と - . : _、160バイト以内）。同一操作でのみ再利用。"
        let text = "本文（UTF-8で8192バイト以内）。秘密や認証情報は含めない。"
        let files = "利用者が許可したフォルダ内の資料。相対ファイル名を改行区切りで明示。不要なら省略。"
        let diff = "未コミット差分を渡す相対ファイル名を改行区切りで明示。新規も個別指定。不要なら省略。"
        let description: String
        let fields: [String: String]
        let required: [String]
        switch self {
        case .agents:
            description = "登録済みの担当、モデル・エフォートと直近の利用可否を確認。依頼前に参照。利用枠照会や外部通信なし。"
            fields = [:]
            required = []
        case .create:
            description = "指定担当に依頼し即時にIDを返す。claude・agy は設計案のみでも可。両方に同じ依頼をする場合は request_reviews を使う。送信はメニューで利用者が承認。mock はローカル模擬専用。"
            fields = ["agent": "claude（登録済みの Claude Code）、agy（登録済みの Antigravity）または mock", "key": key, "text": text,
                      "files": files, "diff": diff, "seconds": "mock 限定。作業秒数を文字列で指定。既定30、1〜3600、0は明示的な完了まで待機。"]
            required = ["agent", "key", "text"]
        case .pair:
            description = "Claude Code と Antigravity の両方に同じ設計案・指定資料・差分を依頼。資料を一度だけ取得し担当別のIDを即時に返す。メニューで個別に承認。各IDで結果と保留理由を確認し、回答は担当別に扱う。"
            fields = ["key": key, "text": text, "files": files, "diff": diff]
            required = ["key", "text"]
        case .list:
            description = "このチャットの依頼、進捗、未読を新しい順に返す。next があれば続きあり。"
            fields = ["before": "前ページの next の値"]
            required = []
        case .detail:
            description = "このチャットの依頼と追記を順に読み、質問と回答、進捗・根拠・未確認範囲を確認する。資料原文はメニューのみ。既読にはしない。"
            fields = ["id": id]
            required = ["id"]
        case .append:
            description = "指定した会話だけに追記・質問回答。レビューは担当ごとに毎回メニューで承認。mock は完了前のみ。送信待ち・受付と、完了時の回答への反映は別。"
            fields = ["id": id, "key": key, "text": text, "files": files, "diff": diff]
            required = ["id", "key", "text"]
        case .read:
            description = "このチャットの指定タスクの完了結果を確認後に既読にする。"
            fields = ["id": id]
            required = ["id"]
        case .finish:
            description = "ユーザーの明示的な指示がある場合のみ、指定した作業中タスクを模擬完了する。"
            fields = ["id": id]
            required = ["id"]
        }
        var properties = fields.mapValues { ["type": "string", "description": $0] as [String: Any] }
        if self == .create { properties["agent"]?["enum"] = ["mock", "claude", "agy"] }
        let schema: [String: Any] = [
            "type": "object", "properties": properties, "required": required, "additionalProperties": false,
        ]
        return ["name": rawValue, "description": description, "inputSchema": schema]
    }
}
