# skydive-local-bridge

この Mac で起動中の OpenAI Skydive に短い依頼を渡す自作 Swift CLI です。公式連携ではありません。**実際に送信するのは `run` と `send` だけです。** Skydive は画面を見て操作でき、送信は利用枠を消費します。

## ビルドとテスト

Apple の Swift コンパイラと macOS 標準の SQLite を使います。プロジェクト直下で実行してください。テストは合成 UI・合成 DB を使用し、実機には送信しません。

```sh
mkdir -p .build
swiftc Sources/*.swift -o .build/skydive-bridge
swiftc Sources/{Automation,Bridge,Launcher,Mac,Store,Tickets}.swift Tests/*.swift -o .build/bridge-tests
.build/bridge-tests
```

## Codex・Grok Bot・Orca から使う

同じ Mac でローカル実行できる場合の共通例です。ボットでは実行ファイルと引数を固定し、本文をシェル展開せず標準入力に直接渡して閉じます。まず送信せずに確認します。

```sh
bridge="$PWD/.build/skydive-bridge"
"$bridge" status
"$bridge" store-check
printf '%s\n' 'テスト項目を3つ挙げて' | "$bridge" preview --show-text
"$bridge" id
```

- `status` は起動中のアプリの署名と実行元のアクセシビリティ権限、`store-check` はタスク DB の形式と空き状態を確認します。どちらも入力欄は操作しません。`preview` は通常バイト数だけ、`--show-text` 指定時だけ本文も返します。
- `check --after-5s` は手動で選んだ空欄の確認、`printf '%s\n' '依頼文' | "$bridge" draft --after-5s` は下書きのみです。5秒以内に Launcher を前面にし「Control computer」欄をクリックします。オプション省略時は即時判定です。

### 1件を送って確認する

`id` の JSON に含まれる UUID を保存し、下の変数に入れてください。Skydive Launcher を表示し、欄を空にして、他の操作を止めます。**次の例は1件を実送信します。** フォーカス操作や Enter は不要です。

```sh
request_id='ここを発行済みUUIDに置換'
printf '%s\n' 'ほかのアプリの操作、ファイルの参照や変更、外部通信をせず、文字列 PICO- に計算 246+137 の答えを続けた文字列だけを返してください。' | "$bridge" run "$request_id"
```

`run` は送信後約90秒待ちます。受領だけを先に確認する場合は同じ呼び出しの `run` を `send` に替えます（約5秒）。ID 省略時は自動発行しますが、出力を失っても追跡できるよう事前発行を推奨します。再照会は下のどちらかを使います。

```sh
"$bridge" result "$request_id"  # 即時、送信なし
"$bridge" wait "$request_id"    # 最大約90秒、送信なし
```

- JSON 1行で `sendAttempted`（CLI の送信試行）、`accepted`（DB 照合）、`completed`（終了）を区別します。**省略された項目は不明です。** `busy` や `unknown_id` では未送信と判断できません。`duplicate_id` や DB エラーでは、記録が読めれば最後に確認した状態を返します。手動送信なら CLI の試行が false でも受領済みの場合があります。**返答として扱うのは `code=result` の `text` だけです。** 上の例の期待値は `PICO-383` です。
- 終了値は 0 正常、2 入力、3 権限、4 起動数・署名、5 画面・競合、6 操作結果不明、7 旧 reply 未対応、8 DB・ID・照合、9 未確定・タイムアウト・タスク失敗です。`timeout` はタスクを停止しません。自動再送せず、元の ID または `pendingID` を `result` で再照会してください。

### 下書きが残ったとき

送信前に条件が変わると、目印付きの文面を残して停止します。Enter を押さず、まず同じ ID で `result` を確認してください。`withheld` は CLI が送信を試みず、その時点で一致する記録もない状態です。手動でも送っていないことを確認し、続行しない場合は、ご自身で今回の `[Bridge UUID]` と全文が一致する下書きだけを取り除いてください。別の下書きや照合用の記録は削除しないでください。

自動送信用の下書きごとに Skydive の PID と起動時刻を保存し、送信直前まで照合します。再起動を検知した場合や、旧版で作った下書きをそのまま送ろうとした場合は `process_changed` で停止します。`result` と `wait` は引き続き使えます。該当行がないだけでは未受領と断定できないため、受領と終了が不明なときは `accepted` と `completed` を省略します。

旧版の `withheld` で CLI も本人も送信していない場合のみ、本人が該当文だけを消して空欄に戻せば、同じ ID と元の本文で `run ID` または `run --return ID` を使えます。元と同じ DB と最大 ID、該当記録なし、競合なしが必要です。空欄への新規入力と全文の読み戻しが成功してから新しい下書きのプロセス情報を保存します。送信済みか不明なら実行しないでください。

### 明示的に Return を選ぶ場合

[Wangnov の macOS 版](https://github.com/Wangnov/skydive-cli/blob/main/skydive.swift) は送信キーとして Return を Skydive の PID に送ります。[OpenAI のヘルプ](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows) には文字入力欄の案内がありますが、送信キーの明記はありません。自作版の既定は引き続き Send ボタンです。別経路への自動切替はありません。

- `run --return ID` または `send --return ID` は既にフォーカスのある空欄を使い、対象 PID にだけ Return を1回送ります。フォーカスを移しません。
- `return-check ID` は CLI が送信前に止まった下書きの事前確認のみです。元の本文を標準入力から与えます。条件が合わない場合は `code` または `blockers` を確認してください。
- `run --return-existing ID` は同じ ID・標準入力、保存済み全文ハッシュ、DB 基準、未送信の下書きが一致した場合だけ、再入力せず Return で送信します。送信試行済み・不明の依頼には使えません。
- 標準の直接入力用キーボード配列、修飾キーや他の操作なし、末尾カーソル、アプリと macOS 全体のキーボードフォーカス一致、競合ダイアログなしが必要です。イベント配送は受領の証明になりません。

### Return 試行後に受領を確認できないとき

まず `result` で同じ ID を再照会します。**本人が Skydive でもその ID の未受領を確認できた場合だけ**、`"$bridge" release --confirm-not-received "$request_id"` で次の依頼を止めている保留を外せます。ボットから自動実行しないでください。排他中に、Return 試行済みの保留 ID、同じ DB、送信前と同じ最大 ID、空き状態、該当記録なしを確認します。試行不明・ボタン経由・照合不能なら解除しません。

`released` は保留解除のみです。下書きや過去の記録は消さず、送信も再送もしません。遅れて受領される可能性があるため元の ID は再利用できず、解除後も `result` で照合できます。この操作は合成データだけで検証しました。

## 権限と限界

- `check`、`draft`、`run`、`send`、`return-check` は実行元にアクセシビリティ権限が必要です。権限は Skydive 専用に限定されません。CLI は許可の要求・変更をしません。グローバルキー、クリップボード、常駐、独自の通信は使いません。
- 送信時は Apple Developer ID、Team ID `2DC432GLL2`、署名識別子 `com.openai.sky.dive` をオフライン検証し、単一の Launcher、PID、空欄、送信直前の本文、Send ボタン、DB の空き状態を確認します。入力は UTF-8 1行・1024バイト以内。自動送信は前後空白不可で、照合用指示を含め UTF-16 で800単位までです。確認と操作の間に手入力や別コピーとの競合は残ります。
- [Wangnov の公開仕様](https://github.com/Wangnov/skydive-cli#what-a-result-proves)を参考に、Skydive のローカルタスク DB（単一プロファイル、schema 4）を読み取り専用で参照します。送信前の最大 ID より新しい typed 記録で、依頼 ID、全文ハッシュ、タスクと送信の ID、成功終了、前後のランダムな目印が合った**タスクタイトル内の短文**だけを返します。通常のタイトルや会話履歴からは推測しません。内部形式変更、回答の省略、依頼文の反響や目印の欠落で取得できない場合があります。回答の正しさは保証しません。
- 実行ファイル横の `bridge-receipts/` に ID、ハッシュ、目印、照合・送信状態を保存します。本文・回答は保存しません。再照会・重複防止のため、同じビルド先を使い、このディレクトリを保持してください。Skydive 側の保存、標準出力やボットの記録には注意してください。

## この Mac での確認範囲

macOS 27.3 で、利用者が「システムとアプリの保護の上書き」に Orca Agents.app を追加した後、同じ実行元の `status` で `accessibility: true` と署名検証成功を確認しました。設定単独の効果や別の実行元での権限は未確認です。

Launcher への入力と DB の読み取りまで確認しました。入力後は最大約3秒、対象と本文を再確認しながら有効な「Send」を待ちます。待機中は再入力しません。上記の計算テストでは「Speak to Skydive」のまま切り替わらず、3.21秒で `send_unavailable` となりました。音声ボタンやキーは使わず、送信0件、同じ ID の `result` は `withheld` でした。これは CLI が送信を試みず、照合できるタスクもない状態です。送信前の停止でも入力欄に文面が残る場合があります。自動送信から結果の再照会までの成功は現時点では合成テストのみです。

同じ未送信文に対する試験用ビルドでも、以下のいずれも `send_unavailable`、送信0件でした。各試験で元の全文と末尾カーソルの一致を確認しました。

| 編集方法 | 所要時間 |
| --- | --- |
| 公開 AX API で末尾に空白を1文字追加し、その1文字を削除 | 3.57秒 |
| Skydive の PID にだけピリオドを送り、末尾の同じ文字を置換 | 3.78秒 |
| 同じ PID に空白を1文字送り、追加分だけを選択して AX で削除 | 3.56秒 |

PID 限定の編集用キーイベントは `Tests/EditProbe.swift` の試験ビルド専用です。通常版では使えません。通常版・試験版ともに、送信前に Launcher の入力グループ外も検査し、別の入力欄、進捗表示、識別できない操作先があれば停止します。

Return 経路は通常版に含まれます。実機の `return-check` では `input_method`、`keyboard_focus`、`empty_system_panel` を検出し、Return の送信試行は0件です。実機の回答は未取得です。合成テストでは「A/B」への「A」や「OKとだけ」への「OK」の照合、依頼全文の反響や他の依頼の拒否、競合中・記録不明・重複時の状態表示を確認しました。

通常版 `dff4953` で同じ計算テストを再開した際は、未試行の `withheld`、元の全文ハッシュ、同じ DB と最大 ID、空き状態、該当記録なしを確認しました。`run --return` は対象欄の AX 文字数が 0 でないため、入力前に `not_empty` で停止しました（0.10秒、終了値5）。欄の内容は読み取らず、新規入力・Return 試行とも0件です。同じ ID の `result` は `withheld`（0.02秒、終了値5）で、回答の照合には至っていません。今回の実行では入力方式・キーボードフォーカス・補助パネルの判定には進んでいません。
