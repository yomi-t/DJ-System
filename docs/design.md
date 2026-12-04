# DJ-System 本実装の設計（ドラフト）

> 前提: [requirements.md](./requirements.md) の要件と、`claude/spike-playback` ブランチでの実機検証の結果。
> 決まったことは 10 章にまとめた。

## 1. 全体構成

```mermaid
flowchart LR
    subgraph Car[車内]
        iOS["iOS アプリ（ホスト）<br/>ApplicationMusicPlayer"]
        Web["Web 版（ゲスト・ホスト）<br/>Next.js"]
    end
    subgraph CF[Cloudflare]
        Front["web Worker<br/>Next.js（OpenNext）"]
        API["api Worker<br/>HTTP ルーティング / 検索プロキシ / JWT 発行"]
        DO[("Room Durable Object<br/>1ルーム = 1オブジェクト<br/>SQLite に保存")]
    end
    AM[Apple Music API]
    Web -->|ページ| Front
    Web -->|"HTTP（参加・検索）"| API
    Web <-->|WebSocket| DO
    iOS <-->|WebSocket| DO
    API --> DO
    API -->|カタログ検索| AM
    iOS -->|MusicKit| AM
```

| 部品 | 役割 |
|---|---|
| web Worker | Next.js の画面。データは持たない |
| api Worker | `/api/*` の受付。ルームの Durable Object へ転送。Apple Music の検索をプロキシする |
| Room Durable Object | ルームの状態の**唯一の正**。キュー、参加者、操作履歴、再生履歴を SQLite に持つ。WebSocket を束ねる（Hibernation API） |
| iOS アプリ | 再生担当。サーバーのキューをプレイヤーへ反映し、「何が再生され始めたか」をサーバーへ報告する |

### D1 は使わない（MVP）

要件の技術構成では D1 を挙げていたが、MVP では不要にできる。

- ルームの特定は、URL に入れたルーム ID から `idFromName(roomId)` で Durable Object を引けば済む（全体の索引がいらない）
- ホストが持つルームの一覧は、iOS アプリの端末内に保存する
- 横断的な検索や集計が必要になったら D1 を足す

### ドメイン

独自ドメインがあるので、Web と API を同じドメインに置く。`<ドメイン>/api/*` を api Worker、それ以外を web Worker へ振り分ける（Workers のルート設定）。同じドメインなので CORS の設定はいらない。

## 2. 識別と認証

| 誰 | 持つもの | 保存場所 |
|---|---|---|
| ホスト（iOS） | `hostToken`（ルーム作成時に発行、256bit のランダム値） | iOS のキーチェーン |
| 参加者（Web） | `memberId` と `memberToken`（参加時に発行） | ブラウザの localStorage（ルームごと） |
| 招待リンク | `inviteKey`（ランダム値。再発行で差し替え） | URL の中 |

- サーバーにはトークンのハッシュ（SHA-256）だけを保存する
- 招待リンク: `https://<web>/r/{roomId}/{inviteKey}`。参加すると `memberToken` を保存し、`/r/{roomId}` へ移る
- 参加者も招待リンクを共有できるよう、`snapshot` に今の `inviteUrl` を入れて渡す。再発行したら `update` で新しい URL を全員に配る（参加者が手元に持っている古いリンクを共有してしまわないように）。サーバーは `inviteKey` を平文でも持つ必要があるので、ハッシュではなくそのまま保存する（URL に載せて配るものなので秘密度は低い）
- リンクの再発行: `inviteKey` を差し替える。古いリンクからは新しく参加できない。すでに参加している人はそのまま操作できる（締め出さない）
- ホストは iOS アプリから、ゲストと同じ操作（追加、並べ替え、削除、再生操作）を `hostToken` で行う。ホストもルーム作成時に `members` に `role = host` で登録し、「誰が追加したか」にはホストのニックネームを出す
- Web 版でホストが参加した場合は、ふつうの参加者として扱う（ブロックやリンク再発行は iOS アプリだけ）
- ブロック: その参加者の `memberToken` を無効にし、接続中の WebSocket を閉じる。ニックネーム方式なので完全ではない（要件 7 の通り）
- ルーム作成の回数制限: **1台の端末につき1日10個まで**
  - 端末の識別: iOS アプリが初回起動時にランダムな `deviceId` を作り、キーチェーンに保存する（アプリを消しても残る）。ルーム作成時に送る
  - 数え方: `deviceId` ごとの回数を、回数制限用の Durable Object（`RateLimiter`、キー = `deviceId`）に日付ごとに数える（日本時間の0時で切り替え）

## 3. データモデル（Room Durable Object の SQLite）

```sql
-- ルーム（1行だけ）
room(id, name, created_at, host_token_hash, invite_key, rev)

-- 参加者
members(id, nickname, role,            -- role: host | guest
        token_hash, blocked, created_at, last_seen_at)

-- キューの曲（追加された曲はすべて残し、状態で区別する）
queue_items(id,                        -- サーバーが発行する ID（ULID）
            song_id, title, artist, artwork_url, duration_ms,
            added_by, added_at,
            position,                  -- upcoming 内の並び（整数。操作のたびに振り直す）
            status)                    -- upcoming | playing | played | removed

-- 操作履歴（誰が何をしたか。表示するだけ）
ops(seq, type, actor_id, item_id, payload_json, created_at)

-- 再生履歴（ステーションの曲も含む）
plays(id, source,                      -- queue | station
      item_id,                         -- source = queue のとき
      song_id, title, artist, artwork_url,
      station_seed_song_id,            -- source = station のとき
      started_at, ended_at,
      end_reason)                      -- finished | skipped | dup_skipped | unknown

-- 再生状態（1行だけ。iOS からの報告で更新）
player_state(status,                   -- playing | paused | stopped
             mode,                     -- idle | queue | station
             current_play_id, position_ms, reported_at,
             player_connected)
```

- `rev` はルーム全体の版数。状態が変わるたびに1増やす
- 1ルームの曲は多くても数百曲なので、並びは整数の `position` を振り直すだけで足りる
- アートワークは、Apple Music API が返す URL のひな形（`…/{w}x{h}bb.jpg`）をそのまま保存し、表示する大きさに合わせて `{w}` `{h}` を埋める。画像は Apple の配信サーバーから直接読み込み、こちらのサーバーには置かない。ステーションの曲は iOS が MusicKit の `Artwork` から URL を取り、`player.started` で送る
- 曲名やアートワークは追加時に保存しておく（毎回 Apple Music に問い合わせない）。曲の情報はサーバーが Apple Music API から取り直す（クライアントが送った値は信用しない）
- 「当日の曲」（ステーションの種、重複スキップの判定に使う）= そのルームの `queue_items` のうち `removed` 以外

## 4. 通信

### 4.1 HTTP（api Worker）

| メソッドとパス | 誰が | 内容 |
|---|---|---|
| `POST /api/rooms` | iOS | ルーム作成。`{deviceId, name, hostNickname}` → `{roomId, hostToken, inviteUrl}`。1日の上限を超えたら 429 |
| `GET /api/rooms/{id}/preview?k={inviteKey}` | Web | 参加画面用。ルーム名、ホストのニックネーム、参加人数、再生中の曲（曲名とアートワークの URL）だけを返す。`inviteKey` が正しいときだけ答える |
| `POST /api/rooms/{id}/join` | Web | `{inviteKey, nickname}` → `{memberId, memberToken}` |
| `POST /api/rooms/{id}/invite` | iOS | リンクの再発行。新しい `inviteUrl` を返す |
| `GET /api/rooms/{id}/search?term=` | Web | カタログ検索（参加者のトークンが必要。誰でも使える中継にしないため） |
| `GET /api/rooms/{id}/ws` | 両方 | WebSocket に切り替え、Durable Object へ渡す |

### 4.2 WebSocket

接続したら最初に `hello` を送って認証する。トークンを URL に入れない（ログに残るため）。認証が済むまで他のメッセージは受け付けない。

**状態はまるごと送る方式にする。** 1ルームの状態は数 KB と小さいので、差分を当てる仕組みは作らない。クライアントでの状態のずれが起きにくい。

```
client → server
  hello          { token, role: "member" | "player", lastRev? }
  queue.add      { clientOpId, songId }
  queue.move     { clientOpId, itemId, afterItemId | null }   // null = 先頭へ
  queue.remove   { clientOpId, itemId }
  player.command { clientOpId, command: "play" | "pause" | "skip" | "previous", expectedPlayId? }
  member.block   { clientOpId, memberId, blocked }             // ホストだけ
  // ※ queue.* と player.command はホスト（iOS）も同じものを送る

  // iOS（role = player）だけ
  player.started { clientOpId, source, itemId? | track{songId,…}, seedSongId?, at }
  player.ended   { clientOpId, playId, reason, at }
  player.state   { status, mode, positionMs, at }

server → client
  snapshot  { rev, room, members, upcoming[], nowPlaying, recentPlays[], recentOps[], inviteUrl }
  update    { rev, upcoming?, nowPlaying?, members?, op? }      // 変わった部分を丸ごと
  ack       { clientOpId, ok, error? }
  command   { command, expectedPlayId?, from }                  // iOS へだけ
```

- 位置は番号ではなく「どの曲の後ろか」（`afterItemId`）で指定する。同時に誰かが並べ替えても、意図からずれにくい
- `clientOpId` はクライアントが付ける ID。サーバーは同じ ID の操作を2回実行しない（再送しても安全）
- 再接続したら `hello` → `snapshot` で全部取り直す。`update` の `rev` が飛んでいたら `snapshot` を取り直す
- 接続を保つため、クライアントは 30 秒ごとに ping を送る（Durable Object は `setWebSocketAutoResponse` で答え、起きなくて済む）

### 4.3 再生操作の流れ

```mermaid
sequenceDiagram
    participant G as Web（ゲスト）
    participant DO as Room DO
    participant P as iOS（player）
    G->>DO: player.command skip（expectedPlayId = 今の曲）
    DO->>P: command skip
    P->>P: 今の曲が expectedPlayId なら skipToNextEntry
    P->>DO: player.ended（skipped）/ player.started（次の曲）
    DO-->>G: update（nowPlaying, upcoming）
```

- `expectedPlayId` で、2人が同時にスキップしても2曲飛ばないようにする
- 前の曲に戻る（`previous`）の決まり:
  - 今の曲を3秒以上再生していたら、今の曲の頭に戻すだけ（`playbackTime = 0`）
  - 3秒未満なら、1つ前に流れた曲をもう一度流す。キューの曲でもステーションの曲でもよい。再生履歴には新しい1行として残す
  - 中断された今の曲がキューの曲なら、`upcoming` の先頭に戻す（`status = upcoming`）。ステーションの曲なら戻さない
  - iOS 側: プレイヤーのキューに前のエントリが残っていれば `skipToPreviousEntry()`、無ければ前の曲を現在位置に積み直す。検証で `Entry.id` が不安定だったので、どちらでも曲 ID と並びで照合する。**実機で確かめる項目に追加**
- iOS がつながっていないときは `ack { ok: false, error: "player_offline" }` を返し、Web に「ホストのアプリがオフライン」と出す
- iOS からの `player.started` は「事実」として必ず受け入れる。たとえばゲストが削除した直後に、その曲が iOS で始まってしまった場合も、その曲を `playing` に戻して記録する

## 5. Apple Music

### 5.1 開発者トークン（Web の検索用）

- api Worker が ES256 の JWT を作る（WebCrypto で署名）。有効期限は 12 時間程度にし、Worker のメモリに置いて使い回す
- 秘密鍵（.p8）、Team ID、Key ID は `wrangler secret` に入れる。**リポジトリには絶対に入れない**（ローカルは `.dev.vars`。gitignore 済みにする）
- iOS アプリは MusicKit が自動でトークンを用意するので、サーバーのトークンは使わない

### 5.2 検索（Web）

- `GET https://api.music.apple.com/v1/catalog/jp/search?types=songs&term=…&limit=25`
- Cache API で同じ語の結果を数分キャッシュする
- 参加者ごとに回数制限（例: 1分 30 回）
- iOS アプリの検索は MusicKit の `MusicCatalogSearchRequest` で直接行う（サーバーを通さない）。追加はサーバーへ `queue.add { songId }` を送るだけ

## 6. iOS アプリ

### 6.1 構成

```
App
├─ RoomListView / CreateRoom            ルームの一覧と作成
└─ RoomView                             再生中、操作、キュー（並べ替え・削除）、検索と追加、QR、参加者、履歴、保存
     │
     ├─ RoomStore        (@Observable)  サーバー状態の写し（snapshot / update）。rev を管理
     ├─ RoomConnection                  WebSocket。再接続（間隔を延ばしながら）、ping、未送信の報告の再送
     ├─ PlayerEngine     (@Observable)  検証版 PlayerController の後継。ApplicationMusicPlayer を持つ唯一の場所
     │    ├─ QueueSyncer                upcoming 全体をプレイヤーへ反映
     │    ├─ StationService             種の選択、ステーションの取得、重複スキップ
     │    └─ PlayerDriving (protocol)   ApplicationMusicPlayer を包む。テストでは偽物に差し替える
     ├─ SongResolver                    songId → MusicKit の Song（キャッシュ、まとめて取得）
     ├─ PlaylistExporter                MusicLibrary へプレイリストを作る
     └─ LocalStore                      ルーム一覧、最後の snapshot（ファイル）、hostToken（キーチェーン）
```

- Swift 6、`@Observable`、既定のアクター分離は MainActor（検証版と同じ設定）
- データの流れは一方向にする: サーバー → RoomStore → PlayerEngine → プレイヤー。PlayerEngine が見たこと（曲が始まった、終わった）は RoomConnection 経由でサーバーへ送り、サーバーからの `update` で RoomStore に戻ってくる
- iOS アプリ内でのキュー操作（追加、並べ替え、削除）も、Web と同じくサーバーへ送るだけにする。手元で直接書き換えず、サーバーからの `update` を待って反映する
- 電波が切れている間の iOS からのキュー操作は受け付けない（「オフラインのため操作できません」と出す）。再生の報告と違って、後から送ると他の人の操作とぶつかるため

### 6.2 PlayerEngine（検証で分かったことを引き継ぐ）

基本ルールは検証版と同じ: **プレイヤーのキューの「現在より後ろ」を upcoming 全体と同じ並びにし、upcoming が空ならステーションを積む。**

| 検証で分かったこと | 本実装での扱い |
|---|---|
| `Entry.id` は安定しない（積んだときと再生中で変わる） | エントリは曲 ID と並び順で照合する。積んだ自前の曲の並び（`insertedOurs`）を覚えておく |
| まとめて `Queue(for:)` を作ると、直後の `entries` にまだ反映されていない | 再生開始時は先頭の1曲だけを積み、残りは1曲ずつ `insert(.tail)` し、反映を待つ（最大 3 秒） |
| 読み込み直後に一瞬 `.stopped` になる | 「一度再生された」印が付くまでは、止まったと判定しない |
| ステーションは後ろを消しても補充し直す。補充は自前の曲の後ろに来る | 後ろの先頭 N 曲（N = upcoming の数）が upcoming と同じなら何もしない。その後ろのステーションの曲は気にしない |
| ステーションが種の曲から始まることがある | 当日の曲・再生済みの曲と同じ曲は自動でスキップ（連続 5 回まで）。履歴には `dup_skipped` で残す |
| 同じ曲が続けて始まった（ステーションが同じ曲を出した） | 再生位置が 5 秒以上から 3 秒未満に戻ったら、新しい再生として扱う |
| `MPNowPlayingInfoCenter` は使えない（MusicKit が別プロセスで出す） | Now Playing と CarPlay は MusicKit に任せる |
| 曲の再生中は、バックグラウンドでも WebSocket を受け取れた | バックグラウンドでも同じ処理を続ける。一時停止が長いとサスペンドされるので、前面に戻ったら再接続して `snapshot` を取り直す |

- upcoming に同じ曲が2回入っていても、並びで照合するので区別できる（重複追加を許可しているため）
- 検証版では `ApplicationMusicPlayer.shared` を `nonisolated(unsafe)` で持っていた。本実装では `PlayerDriving` の中に閉じ込め、外からは触らない
- `PlayerDriving` を介すので、「後ろを決め直す」「現在の曲が変わったときの判定」「重複スキップ」は偽のプレイヤーで単体テストを書ける（検証で何度も直した部分なので、テストで固める）

### 6.3 オフライン

- プレイヤーには upcoming 全体を積んであるので、電波が切れても受け取り済みの曲は流れ続ける（要件 5）
- 切れている間の `player.started` / `player.ended` は手元の送信待ちに溜め、つながったら順に送る（`clientOpId` があるので重複しない）
- アプリが落ちて起き直したときは、保存してある最後の `snapshot` で画面を出し、つながったら取り直す
- 切れている間にサーバー側でキューが変わっていたら、再接続後の `snapshot` で `syncNext` をやり直す

### 6.4 プレイリスト保存

- `MusicLibrary.shared.createPlaylist(name:description:items:)` を使う
- 対象: そのルームの `queue_items` のうち `played` / `playing` / `upcoming`（追加順ではなく、再生された順 → これからの順）。ステーションの曲は含めない
- 名前の初期値: `DJ 2026/12/04 <ルーム名>`。保存前に変えられる

### 6.5 CarPlay（最低限）

- ApplicationMusicPlayer の Now Playing がそのまま CarPlay に出るはず。車のボタン（一時停止、スキップ）は iOS がプレイヤーへ直接伝える
- 車のボタンでスキップされたときも、PlayerEngine は「現在の曲が変わった」として扱うので、追加の処理はいらない
- 実車で確かめる（まだ未確認）

## 7. Web 版

### 7.1 画面

| パス | 画面 |
|---|---|
| `/r/[roomId]/[inviteKey]` | 参加（ニックネームを入力）。参加済みならそのまま進む |
| `/r/[roomId]` | ルーム。下のタブで切り替える |

ルーム画面:

- **再生中**: 曲名、アーティスト、アートワーク、進み具合（iOS の報告から推定）、追加した人。ステーションのときは「ステーション再生中（種: ○○）」と出す。再生 / 一時停止 / スキップのボタン
- **キュー**: upcoming の一覧（追加した人つき）。ドラッグで並べ替え、スワイプか ⋯ で削除。末尾に「曲を追加」
- **検索**: 検索欄と結果。タップで追加（追加したことを小さく知らせる）
- **履歴**: 操作履歴（誰が何をしたか）と再生履歴（ステーションの曲は印つき）
- 上部に接続状態（つながっていない、ホストのアプリがオフライン）

### 7.2 実装

- 画面はほぼクライアントコンポーネント。サーバー側でデータを取ることはほとんどない
- WebSocket は1つのフック（`useRoom`）にまとめ、`snapshot` / `update` をそのまま状態に入れる。楽観的な先回り表示はしない（返事は速いので、送信中の印を出すだけ）
- このリポジトリの Next.js 16.5 は以前と仕様が違うところがあるため、書く前に `web/node_modules/next/dist/docs/` を読む（`web/AGENTS.md` の通り）

## 8. リポジトリ構成

[structure.md](./structure.md) にまとめた。

- メッセージの型は `protocol/`（`@dj/protocol`）に置き、server と web から読み込む。iOS 側は同じ形の `Codable` を手で書き、`protocol/fixtures/` のサンプル JSON でテストする
- テスト: server は `@cloudflare/vitest-pool-workers` で Durable Object を動かして試す。iOS は PlayerEngine を偽プレイヤーで単体テストする

## 9. 進め方

[plan.md](./plan.md) にまとめた（サブエージェントで並列に進める）。

## 10. 決まったこと

| 項目 | 決定 |
|---|---|
| ドメイン | 独自ドメインで、Web と API を同じドメインに置く |
| リンクの再発行 | 既存の参加者は締め出さない |
| ルーム作成の乱用対策 | 1台の端末につき1日10個まで（IP ごとの制限と App Attest は入れない） |
| iOS アプリでのキュー操作 | 検索と追加、並べ替え、削除ができる |
| 元に戻す | 作らない（操作履歴の表示は残す） |
