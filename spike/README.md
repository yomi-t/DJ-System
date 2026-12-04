# 技術検証（スパイク）: 再生まわり

## 目的

「ドライブ用 DJ」アプリの設計前提を、**実機の iPhone** で確かめる。

| # | 確かめたいこと |
|---|---|
| 1 | マップを前面にしたまま（本アプリがバックグラウンド）で、`ApplicationMusicPlayer` の再生が 30 分以上続くか |
| 2 | バックグラウンドで再生中も WebSocket を受信でき、ゲストが追加した曲がキューに入るか |
| 3 | ステーション再生中に曲が追加されたとき、今の曲を切らずに、終わった直後にその曲へ切り替えられるか |
| 4 | CarPlay / ロック画面の Now Playing に曲名・アートワークが出て、再生/一時停止/スキップが効くか |
| 5 | プレイヤーのキューを編集（挿入・並べ替え・削除）して、サーバー側キューを反映できるか |

要件は [docs/requirements.md](../docs/requirements.md) の 4.7 / 4.9 / 5 を参照。

## 構成

- `DJDriveIOS/DJDriveIOS/Spike/` … 検証用の iOS コード（`ContentView` は Queue / Search / Log / Settings のタブ）
  - `SpikeLogger.swift` … ログ（画面 + `Documents/spike-log.txt` に追記。Log タブの共有ボタンで書き出し）
  - `PlayerController.swift` … 自前キュー、プレイヤーキューへのミラー、ステーション、リモートコマンド
  - `WebSocketClient.swift` … WebSocket（自動再接続・20 秒 ping）
  - `AuthModel.swift` / `SpikeServices.swift` / 各 View
- `spike/ws-server/` … 検証用の WebSocket 中継サーバー（Cloudflare Worker + Durable Object）

## セットアップ

### iOS アプリ

1. Mac で `DJDriveIOS/DJDriveIOS.xcodeproj` を Xcode で開く。
2. `DJDriveIOS/Config/Local.xcconfig.example` を `Local.xcconfig` にコピーし、`DEVELOPMENT_TEAM`（Team ID）を書く（Git 管理外）。
3. Apple Developer ポータルで、この App ID（Bundle ID）の **App Services で MusicKit を有効化**する（Certificates, Identifiers & Profiles > Identifiers）。
   MusicKit を有効にした直後は反映に数分かかることがある。
4. **Apple Music に加入している Apple ID でサインインした実機の iPhone** を接続して実行する（シミュレーターでは再生の検証にならない）。
5. 初回起動で Apple Music へのアクセス許可を求められるので許可する。Settings タブで `authorized` と `canPlayCatalogContent = true` を確認。
6. （ビルドが通らない場合は、後述の「VERIFY 一覧」と「プロジェクト設定の注意」を参照）

### サーバー

```sh
cd spike/ws-server
npm i
npx wrangler login
npx wrangler deploy        # 表示された https://dj-spike-ws.<account>.workers.dev をメモ
```

- アプリの Settings タブの WebSocket URL に `wss://dj-spike-ws.<account>.workers.dev/ws` を入れて「接続」。
  「起動時に自動接続」をオンにすると便利。
- ゲスト役のスマホ（または PC）のブラウザで `https://dj-spike-ws.<account>.workers.dev/` を開くと、曲ID を送るフォームが出る。
- 曲IDは Search タブの検索結果に `id:` として表示される（`https://music.apple.com/jp/song/.../<ID>` の末尾の数字でも可）。
- ローカル確認: `npx wrangler dev` → `ws://localhost:8787/ws`（実機からは Mac の IP を指定）。
- コマンドラインで追加: `curl -X POST https://<host>/add -H 'content-type: application/json' -d '{"songId":"<ID>","addedBy":"taro"}'`

## ログの見方

Log タブに `時刻 [カテゴリ] 内容` で出る。主なカテゴリ:

| カテゴリ | 内容 |
|---|---|
| `scene` | scenePhase の変化（active / inactive / background） |
| `player` | playbackStatus の変化、play/pause/skip の要求 |
| `entry` | 現在エントリの変化（曲名・曲ID・モード） |
| `queue` | 追加・並べ替え・削除、プレイヤーへの反映結果、`MIRROR OK / MISMATCH` |
| `station` | ステーション開始、切り替え予約、`SWITCH DONE ... actual - predictedEnd = ±x.xxs`（切り替え精度） |
| `ws` | 接続・切断・受信・ping・再接続 |
| `heartbeat` | 60 秒ごと。`gap` が 60 を大きく超えたらタイマーが止まっていた（サスペンドされていた）印 |
| `remote` | Now Playing 情報の有無、リモートコマンド受信（手動ハンドラ ON のときのみ） |
| `error` | 失敗 |

ドライブ後は Log タブ右上の共有ボタンから `spike-log.txt` を AirDrop などで取り出す。

## テストチェックリスト

共通の準備: 実機・Apple Music 加入・サーバーデプロイ済み・WebSocket 接続済み。Search タブで曲を 5〜10 曲以上キューに入れておく。
画面スリープ無効化（Settings）はオンにしてもよいが、1 と 2 は**画面ロックした状態**でも一度試す。

### 質問1: マップ前面で 30 分以上再生が続くか

1. Search タブで曲を 10 曲以上追加（30 分以上になる量）。Queue タブの ▶ で再生開始。
2. Settings の「起動時に自動接続」をオンにして WebSocket 接続しておく（質問2 と同時に検証できる）。
3. ホームに戻り、Apple マップを開いてルート案内を開始（本アプリはバックグラウンドへ）。
4. 30 分以上（実走が理想。難しければ停車でマップ前面のまま放置）再生させる。途中で画面ロックも試す。
5. アプリに戻り Log タブを確認:
   - `scene` が `active -> inactive -> background` になっているか
   - `player` の `playbackStatus` が `playing` のまま続いたか（`paused/interrupted/stopped` が出ていないか）
   - `entry` が曲の長さどおりに進んでいるか
   - `heartbeat` が 60 秒おきに途切れず出ているか（途切れ = アプリは動いていなかったが再生は続いた、という切り分けになる）
   - マップの音声案内で一時的に `interrupted` になり、その後 `playing` に戻るか（戻らなければ記録）

### 質問2: バックグラウンドで WebSocket を受信できるか

1. 質問1 の再生中（アプリはバックグラウンド）に、別端末のブラウザでサーバーの `/` を開き、曲IDを送る。
2. 数秒以内に曲が追加されたか、アプリに戻って Log を確認:
   - `ws` に `recv: {"type":"add",...}` が **送信した時刻付近で**記録されているか（戻ったときにまとめて出ていないか）
   - `queue` に `add ...` と `player.queue.insert(.tail) OK`、`MIRROR OK` が出ているか
   - `ws` の `ping ok` が 20 秒おきに出ていたか。`receive error` / `reconnect` が出ていないか
3. 再生を **一時停止して** 5〜10 分放置してから同様に送信し、一時停止中はどうなるか（接続が切れる・再接続の時刻）も記録する。
4. 機内モード等で数十秒切断 → 復帰して自動再接続されるかも見る（バックオフが `reconnect in Ns` で出る）。

### 質問3: ステーション再生中の追加 → 現在曲の終了直後に切り替え

1. キューに 1 曲だけ入れて再生し、その曲を終わらせる（スキップでも可。最後の曲が終わると自動でステーション開始。または Queue タブの「今すぐステーション開始」）。
2. `station` ログに `start requested ... seed=...` と `station playing` が出て、Queue タブに `STATION MODE` と表示されることを確認。
3. ステーションの曲が流れ始めたら、できれば**曲の途中（残り 30 秒以上）**でブラウザから曲を追加する。
4. `station` ログに `switch scheduled: current track remaining ~NN s` が出る。**今の曲が最後まで流れ、その直後に追加曲が始まるか**を耳で確認。
5. `SWITCH DONE via ... actual - predictedEnd = ±x.xx s` を記録（0 に近いほど良い）。`switch MISSED` が出たら案A は不成立。
6. Settings の「ステーション→キュー切替」を **B: 曲末尾で差し替え** にして 1〜5 を繰り返し、精度を比較する。
7. 切り替え後、ステーションの後続曲がキューの後ろに混ざって流れていないか確認（`MIRROR OK` / `dump` で確認）。

### 質問4: CarPlay / Now Playing / リモートコマンド

1. 再生中にロック画面と、コントロールセンターの Now Playing を見る: 曲名・アーティスト・アートワークが出るか。
2. CarPlay（または車のオーディオに Bluetooth 接続）で Now Playing に曲名・アートワークが出るか。
3. 車のボタン/CarPlay 画面で **一時停止 → 再生 → 次の曲** を操作し、実際に効くか、Log の `player` / `entry` に反映されるか確認。
4. Log の `remote` 行（`MPNowPlayingInfoCenter title=nil` など）を記録。`nil` でも 1〜3 が OK なら問題なし。
5. 3 が効かない場合のみ、Settings で「リモートコマンドを手動処理」をオンにして再試行。`remote: command received: ...` が出るか見る。
   （手動ハンドラ ON で Now Playing 情報の表示が崩れる場合は、OFF に戻して結果を記録）

### 質問5: プレイヤーキューの編集

1. 5 曲以上をキューに入れて再生開始。
2. Queue タブで **追加**（再生中に追加）→ `insert(.tail) OK` と `MIRROR OK` を確認。
3. 編集ボタンから **並べ替え** → `rebuild(partial) OK` と `MIRROR OK`、現在曲が途切れないこと、次に流れる曲が並べ替え後の順になっていることを確認。
4. スワイプで **削除** → 同様に確認。削除した曲が流れないこと。
5. 「プレイヤーキューをログに出力」で `player.queue.entries` と自前キューを見比べる。
6. Settings の「並べ替え/削除の反映」を **全再構築** にして 3〜4 を繰り返し、途切れの有無（`restored to Ns in M ms`）を比較。
7. 重複追加（同じ曲を 2 回）・連続して素早い並べ替え・再生中の最後の曲を削除、も試す。

## 結果記入欄

| # | 項目 | 結果（OK / NG / 条件付き） | メモ |
|---|---|---|---|
| 1 | マップ前面で 30 分以上再生継続 | | |
| 1 | 音声案内後の再生復帰 | | |
| 2 | BG 中の WebSocket 受信（再生中） | | |
| 2 | 一時停止中の WebSocket（何分で切れるか） | | |
| 2 | 切断後の自動再接続 | | |
| 3 | 案A: 現在曲の直後に切り替え（ズレ ± 秒） | | |
| 3 | 案B: 曲末尾で差し替え（ズレ ± 秒） | | |
| 3 | ステーション後続曲の混入 | | |
| 4 | CarPlay/ロック画面に曲名・アートワーク | | |
| 4 | 車のボタンで再生/一時停止/スキップ | | |
| 4 | 手動リモートコマンドの要否 | | |
| 5 | 末尾への挿入 | | |
| 5 | 並べ替え（部分 / 全再構築） | | |
| 5 | 削除（部分 / 全再構築） | | |

## プロジェクト設定の注意（修正はしていない）

`project.xcproj` に `{ "kind": "folder", "path": "Config", "target-membership": [ "DJDriveIOS" ] }` があり、`Config/` がアプリターゲットのメンバーになっている。
`INFOPLIST_FILE` で参照している `DJDriveIOS-Info.plist` がリソースとしても Copy され、`Multiple commands produce ... Info.plist` のエラーになる可能性がある。
ビルドで出た場合は `Config/` のターゲットメンバーシップを外す（または Info.plist を除外する）こと。

## VERIFY 一覧（コンパイル/挙動の前提。Mac が無い環境で書いたため未検証）

| 場所 | 前提 | 外れたときの代替 |
|---|---|---|
| `PlayerController` 全体 | 型名 `ApplicationMusicPlayer.Queue.Entry` が存在する | `MusicPlayer.Queue.Entry` に置換 |
| `PlayerController.add` | `player.queue.insert(_:position: .tail)`（`insert` は Song 単体/配列の両方、`.tail` / `.afterCurrentEntry`） | キューを `Queue(for:)` で作り直す（全再構築） |
| `PlayerController.startObserving` | `player.state` / `player.queue` の `objectWillChange` で変化を拾える。キュー差し替えで sink が切れる可能性 | 0.25 秒ポーリング併用済み |
| `PlayerController.songID(of:)` | `Entry.item` が `.song(Song)`。ステーション供給曲では nil で `transientItem` に入る可能性 | 曲IDが取れない場合はタイトルで突き合わせ（曲長も取れず案B は entry 変化時に差し替え） |
| `rebuildUpcomingInPlayer` (partial) | `player.queue.entries` が `RangeReplaceableCollection`・Int 添字で `removeSubrange` により後続を削除できる | Settings で「全再構築」 |
| `rebuildUpcomingInPlayer` (full) | `prepareToPlay()` 後に `playbackTime` を設定して seek できる | seek できなければ曲頭から再生になる（ログで確認） |
| `checkQueueExhausted` | 最後の曲が終わったとき `.stopped`、または `.paused` で末尾に留まる | 「今すぐステーション開始」ボタンで手動確認 |
| `fetchStation` | `song.with([.station]).station` で曲のステーションが取れる | REST `/v1/catalog/{sf}/songs/{id}?include=station` を実装済み（応答形も VERIFY） |
| `fetchStation` | `MusicDataRequest.currentCountryCode` が非 Optional の async throws な String | Optional なら `guard let` に変更 |
| `logNowPlayingInfo` | MusicKit は Now Playing を別プロセスで公開し、自プロセスの `MPNowPlayingInfoCenter` は nil | nil でも CarPlay 表示が出れば問題なし |
| `setManualRemoteCommands` | 通常は不要（ApplicationMusicPlayer が処理）。必要な場合のみ手動ハンドラ | Settings でトグル |
| ステーション切り替え案A | ステーション再生中でも `.tail` 挿入が現在曲の後に入り、先読み分を `removeSubrange` で消せる | 案B（曲末尾差し替え）、それも不可なら entry 変化時の差し替え（頭が少し漏れる） |
| `WebSocketClient` | `sendPing` と受信成功で接続済みを判定（delegate 不使用）。バックグラウンド再生中はソケットが維持される | 質問2 の結果次第で、サーバー側から曲を事前に積む（保険）運用を強める |
| 並行性 | `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` 前提。Timer / Combine のコールバックで警告が出る可能性 | `Task { @MainActor in }` 経由にしてあるが、警告/エラーが出たら調整 |
