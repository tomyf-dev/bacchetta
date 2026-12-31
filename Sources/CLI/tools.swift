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
            description = "指定担当に依頼し即時にIDを返す。claude・agy・codex は資料のみの静的レビュー。設計案だけでも可。2人に同じ依頼をする場合は request_reviews を使う。送信はメニューで利用者が承認。mock はローカル模擬専用。"
            fields = ["agent": "claude（登録済みの Claude Code）、agy（登録済みの Antigravity）、codex（作業用の別会話）または mock", "key": key, "text": text,
                      "files": files, "diff": diff, "seconds": "mock 限定。作業秒数を文字列で指定。既定30、1〜3600、0は明示的な完了まで待機。"]
            required = ["agent", "key", "text"]
        case .search:
            description = "登録済みの Grok で公開 X 投稿を検索するタスクを作る。検索条件だけを渡し、メニューでの承認前は送信しない。結果は get_task で取得。裏付けのある該当なしと、確認できない場合を区別する。"
            fields = ["key": key, "query": "検索語の AND 検索。空白区切り、フレーズは半角二重引用符。from:投稿者、since:YYYY-MM-DD（含む）、until:YYYY-MM-DD（含まない）を各1つまで。UTC。例 from:OpenAI Codex since:2025-05-01。検索条件以外の指示・履歴・ファイルは禁止。"]
            required = ["key", "query"]
        case .pair:
            description = "登録した2人に同じ設計案・指定資料・差分を依頼。資料を一度だけ取得し担当別のIDを即時に返す。メニューで個別に承認。各IDで結果と保留理由を確認し、回答は担当別に扱う。"
            fields = ["key": key, "text": text, "files": files, "diff": diff,
                      "agents": "依頼先の組。省略時は claude,agy。作業用の Codex を含めるときは明示する。"]
            required = ["key", "text"]
        case .list:
            description = "このチャットの依頼、進捗、未読を新しい順に返す。next があれば続きあり。"
            fields = ["before": "前ページの next の値"]
            required = []
        case .detail:
            description = "このチャットの依頼と追記を順に読み、質問と回答、進捗・根拠・未確認範囲を確認する。X検索は history[].search の status と detail を確認し、posts の照合済みURL・投稿者・日時・抜粋を根拠にする。empty 以外は0件と断定しない。資料原文はメニューのみ。既読にはしない。"
            fields = ["id": id]
            required = ["id"]
        case .append:
            description = "指定した会話だけに追記・質問回答。Grok の場合は text に変更後の検索条件全体だけを指定し、files と diff は禁止。担当ごとに毎回メニューで承認。mock は完了前のみ。送信待ち・受付と、完了時の回答への反映は別。"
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
        if self == .create { properties["agent"]?["enum"] = ["mock", "claude", "agy", "codex"] }
        if self == .pair { properties["agents"]?["enum"] = ["claude,agy", "claude,codex", "agy,codex"] }
        let schema: [String: Any] = [
            "type": "object", "properties": properties, "required": required, "additionalProperties": false,
        ]
        return ["name": rawValue, "description": description, "inputSchema": schema]
    }
}
