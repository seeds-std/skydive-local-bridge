# skydive-local-bridge

この Mac で起動中の OpenAI Skydive に短い依頼を下書きする自作 CLI です。**公式連携ではありません。送信は画面で内容と対象を確認し、ご自身で行ってください。** 返答と依頼を安全に対応付けられる UI 情報は確認できず、返答取得は未対応です。

## ビルドとテスト

macOS と Apple の Swift コンパイラが必要です。プロジェクト直下で実行します。パッケージの取得はありません。

```sh
mkdir -p .build
swiftc Sources/*.swift -o .build/skydive-bridge
swiftc Sources/Bridge.swift Sources/Mac.swift Tests/Tests.swift -o .build/bridge-tests
.build/bridge-tests
```

## Codex・Grok Bot・Orca から使う

同じ Mac 上でローカルコマンドを実行できる場合の共通例です。ボットの設定変更は不要です。各行は個別に実行してください。

```sh
bridge="$PWD/.build/skydive-bridge"
"$bridge" status
printf '%s\n' 'テスト項目を3つ挙げて' | "$bridge" preview --show-text
"$bridge" check --after-5s
printf '%s\n' 'テスト項目を3つ挙げて' | "$bridge" draft --after-5s
```

- `status` はアクセシビリティ権限の有無と起動中のアプリの署名を確認します。画面は読みません。`preview` は UI に接続せず、通常はバイト数だけ、`--show-text` 指定時だけ本文も返します。
- `check` は対象が空欄かを読み取り、`draft` だけが書き込みます。`--after-5s` を付けた場合は実行後5秒以内に Skydive Launcher を前面にし、空の「Control computer」欄を自分でクリックしてください。省略時は即時判定です。結果が出るまで他の操作を控えてください。
- 入力は標準入力から UTF-8 の1行、最大1024バイト。末尾の改行1つを除き、空白だけの文、制御文字、複数行は拒否します。ボットでは実行ファイルと引数を固定し、本文をシェルに展開せず標準入力に直接渡して閉じます。CLI は本文を保存しません。シェル履歴やボットの記録には注意してください。

出力は JSON 1行です。例 `{"bytes":9,"code":"draft_verified","ok":true,"retry":false}`。終了値は 0 成功、2 引数・入力、3 権限なし、4 起動数・署名、5 欄の不一致・既存入力・競合等、6 書き込みや出力の結果不明、7 返答取得未対応です。**自動再試行は禁止です。** `write_uncertain`、タイムアウト、出力欠落時は既に入力された可能性があるため画面で確認してください。`draft_verified` は欄の値を照合できたことだけを示します。

## 権限と限界

- `check` と `draft` には実行元のアクセシビリティ権限が必要です。権限は Skydive 専用に限定されず、実行元ごとに判定が異なる場合があります。CLI は許可を要求・変更しません。広い権限を渡したくない場合は `preview` までにしてください。
- 起動中の1プロセスに対して Apple Developer ID、Team ID `2DC432GLL2`、署名識別子 `com.openai.sky.dive` をオフラインで検証します。オンライン失効確認はしません。前面のダイアログ、フォーカス、欄の所属・階層・説明・プレースホルダー、書込可否、空文字と文字数ゼロを確認します。属性不足や UI 変更時は中止します。
- 下書き直前に再確認して `AXValue` を1回だけ設定します。同じ実行ファイルの並行書き込みを防ぎますが、確認と書き込みは不可分ではなく、手入力や別コピーとの競合は残ります。キー送信、クリップボード、常駐、通信、外部 CLI、非公開 API、DB・ログ・認証情報の参照は使いません。Skydive 自体の保存・同期動作は制御できません。
- 実機では Launcher の表示と署名を確認しました。欄の全属性の一致、実入力、送信、各ボットからの起動は未検証です。テストは合成 UI を使います。
