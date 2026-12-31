import Bridge

extension Tool {
    var definition: [String: Any] {
        let id = "元のチャットで取得したタスクID。対象が曖昧ならユーザーに内容で確認し、送らない。"
        let key = "操作ごとに新しい一意の依頼キー（英数字と - . : _、160バイト以内）。同一操作でのみ再利用。"
        let text = "本文（UTF-8で8192バイト以内）。秘密や認証情報は含めない。"
        let description: String
        let fields: [String: String]
        let required: [String]
        switch self {
        case .create:
            description = "ローカル模擬担当に依頼し、完了を待たず受付とIDを返す。実作業、外部送信なし。"
            fields = ["agent": "模擬担当 mock のみ", "key": key, "text": text,
                      "seconds": "作業秒数を文字列で指定。既定30、1〜3600、0は明示的な完了まで待機。"]
            required = ["agent", "key", "text"]
        case .list:
            description = "このチャットの依頼、進捗、未読を新しい順に返す。next があれば続きあり。"
            fields = ["before": "前ページの next の値"]
            required = []
        case .detail:
            description = "このチャットの依頼と追記を順に読み、進捗と模擬結果を取得する。既読にはしない。"
            fields = ["id": id]
            required = ["id"]
        case .append:
            description = "指定した未完了の会話だけに追記。送信待ち・受付と、完了時の回答への反映は別。"
            fields = ["id": id, "key": key, "text": text]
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
        if self == .create { properties["agent"]?["enum"] = ["mock"] }
        let schema: [String: Any] = [
            "type": "object", "properties": properties, "required": required, "additionalProperties": false,
        ]
        return ["name": rawValue, "description": description, "inputSchema": schema]
    }
}
