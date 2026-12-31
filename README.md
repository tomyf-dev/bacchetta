# Bacchetta

macOS のメニューバーから、Codex のチャットごとに依頼の進捗、会話、未読の結果を確認できます。[仕様書](docs/specification.md) の段階1です。担当は **ローカルの模擬担当 `mock` のみ**。本文と追記を確認用に返します。実際のレビュー、ファイル操作、アカウント登録、外部エージェントの呼び出しは行いません。

## ビルドと試験

macOS 14 以降、Swift 6 と Swift Testing を含む Xcode または Command Line Tools が必要です。外部パッケージはありません。

```sh
swift build
swift test
sh scripts/bundle.sh
/usr/bin/python3 -I -B scripts/smoke.py
```

`.build/Bacchetta.app` に本体と CLI が入ります。署名は手元で実行するためのアドホック署名です。最後のコマンドは Python 3.9 以降の標準ライブラリで、専用の一時領域に本体を画面なしで起動します。実際の CLI、標準入出力、Unix ソケット、SQLite を通して同時依頼、再送、逆順完了、権限、切断、再起動を確認します。Codex やログインは不要です。

## Codex から試す

通常はアプリを開くと `~/.bacchetta/` に保存します。初回の検証には、次のように専用の保存先を作り、このターミナルを開いたままにしてください。

```sh
app="$PWD/.build/Bacchetta.app"
lab=$(mktemp -d /private/tmp/bacchetta.XXXXXXXX)
printf 'command = "%s/Contents/Helpers/bacchetta"\nenv = { BACCHETTA_HOME = "%s" }\n' "$app" "$lab"
BACCHETTA_HOME="$lab" "$app/Contents/MacOS/BacchettaMenu"
```

自分で管理する空の検証用プロジェクトだけを使います。[Codex の MCP 設定](https://developers.openai.com/codex/mcp/)に従い、信頼済みのプロジェクト直下の `.codex/config.toml` に次の表を追加します。下の2行は上のコマンドが表示した値に置き換えてください。通常の保存先を使う場合は `env` 行を省きます。自動登録はありません。

```toml
[mcp_servers.bacchetta]
command = "<アプリの絶対パス>/Contents/Helpers/bacchetta"
env = { BACCHETTA_HOME = "<専用の保存先>" }
```

設定を読み直し、同じプロジェクトで新しいチャットを2つ開きます。実際の Codex では通常のモデル利用が発生します。架空の内容だけを使ってください。

- A で「Bacchetta の模擬担当に『案Aの確認』を頼んで。手動完了で、受付後は待たずに戻って」
- B でも「Bacchetta の模擬担当に『案Bの確認』を頼んで。手動完了で、受付後は待たずに戻って」
- A で「案Aの依頼にだけ『旧形式も確認』と追記して」
- メニューで「作業中・手動」の2件を確認し、案B、案A の順で開いて「模擬完了」を押します。A で「結果を読んで既読にして」と頼み、B だけが未読で残ることを確認します。

解除時は追加した表だけを削除して設定を読み直し、メニューの「終了」で本体を止めます。履歴は残ります。不要な検証用フォルダは終了後に場所を確認して削除してください。個人の設定や保存先を Git に含めないでください。

## 連携の範囲

- [stdio MCP](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports) の `create_task`（既定30秒、`seconds` が文字列 `"0"` なら手動）、`list_tasks`、`get_task`、`append_task`、`mark_read`、`finish_mock` を使います。ID と依頼キーは Codex が扱います。追記は完了前のみ、既読化は明示操作です。手動待機は再起動後も続きます。
- 信頼するローカル Codex からの各 `tools/call` の `params._meta.threadId` で元のチャットを識別します。欠落時や別チャット、分岐先からの個別操作は拒否します。通信断で成否が不明なら再送せず、まず一覧と会話を確認してください。
- ソケットの両端で macOS のユーザーを照合します。同じユーザーで動く他のプロセスのなりすましは防げません。保存先は本人専用の短い絶対パス（ディレクトリ 0700、DB とソケット 0600）を使います。SQLite の履歴は平文です。機密情報や認証情報を入力しないでください。
