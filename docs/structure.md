# ディレクトリ構成

> 方針
> - **作業する人（サブエージェント）ごとにディレクトリが分かれるようにする。** 同じファイルを複数の人が同時に触らないことが、並列作業の前提。
> - 3つ（server / web / iOS）の約束事は `protocol/` に1か所だけ書く。

## 1. リポジトリ全体

```
DJ-System/
├─ package.json            npm workspaces（protocol, server, web）
├─ package-lock.json       全体で1つ
├─ protocol/               通信の約束事（型、検証、サンプル JSON）
├─ server/                 api Worker + Durable Object
├─ web/                    Next.js（OpenNext で Cloudflare へ）
├─ DJDriveIOS/             iOS アプリ
├─ design/                 UI のモック、デザインの決まりごと（色・文字・余白）
├─ spike/                  （検証用。claude/spike-playback にだけある）
└─ docs/
   ├─ requirements.md
   ├─ design.md            設計
   ├─ structure.md         この文書
   ├─ plan.md              作業計画（並列の分け方）
   └─ ui.md                UI の決まりごと（これから一緒に決める）
```

## 2. protocol/（通信の約束事）

```
protocol/
├─ package.json            name: "@dj/protocol"
├─ src/
│  ├─ index.ts             まとめて export
│  ├─ models.ts            Room, Member, QueueItem, Play, PlayerState などの型
│  ├─ messages.ts          WebSocket のメッセージ（client→server / server→client）
│  ├─ http.ts              HTTP の入出力（ルーム作成、参加、検索など）
│  ├─ errors.ts            エラーコードの一覧（player_offline, blocked, rate_limited …）
│  └─ schema.ts            Zod のスキーマ（サーバーで受け取った値の検証に使う）
└─ fixtures/               サンプル JSON（メッセージ1種類につき1ファイル）
   ├─ snapshot.json
   ├─ update.queue.json
   ├─ player.started.queue.json
   ├─ player.started.station.json
   └─ …
```

- **fixtures が3者の共通テストになる。** server と web はスキーマで検証し、iOS は `Codable` で読み書きできるかをテストする。どれかの側で形がずれたら、テストで分かる
- TypeScript の型は Zod のスキーマから作る（`z.infer`）。二重に書かない
- iOS の `Codable` は手で書く（`DJDriveIOS/DJDriveIOS/Core/Protocol/`）

## 3. server/

```
server/
├─ package.json
├─ wrangler.jsonc          Worker、Durable Object（RoomDO, RateLimiterDO）、ルート
├─ tsconfig.json
├─ vitest.config.ts        @cloudflare/vitest-pool-workers
├─ .dev.vars.example       APPLE_TEAM_ID / APPLE_KEY_ID / APPLE_PRIVATE_KEY の見本（本物は .dev.vars。gitignore）
├─ src/
│  ├─ index.ts             Worker の入口。/api/* を振り分ける
│  ├─ env.ts               Env の型（バインディング、シークレット）
│  ├─ routes/
│  │  ├─ rooms.ts          POST /api/rooms, /join, /invite
│  │  ├─ search.ts         GET /api/rooms/:id/search
│  │  └─ ws.ts             GET /api/rooms/:id/ws → RoomDO へ
│  ├─ room/
│  │  ├─ RoomDO.ts         Durable Object 本体。受け取ったメッセージを下のモジュールへ振り分けるだけ
│  │  ├─ db.ts             SQLite のテーブル作成と移行、よく使う SQL
│  │  ├─ queue.ts          追加・並べ替え・削除（純粋な関数。テストしやすくする）
│  │  ├─ members.ts        参加、ブロック、トークン照合
│  │  ├─ player.ts         player.started / ended / state の反映、再生操作の中継
│  │  ├─ history.ts        操作履歴と再生履歴
│  │  ├─ snapshot.ts       snapshot / update の組み立て
│  │  └─ sockets.ts        WebSocket の認証状態（attachment）、一斉送信
│  ├─ ratelimit/
│  │  └─ RateLimiterDO.ts  端末ごとのルーム作成数（1日10個）
│  ├─ applemusic/
│  │  ├─ token.ts          開発者トークン（ES256 JWT）
│  │  └─ catalog.ts        検索、曲情報の取得、キャッシュ
│  └─ lib/
│     ├─ crypto.ts         トークン生成、SHA-256
│     ├─ ids.ts            ULID
│     └─ http.ts           JSON の返し方、エラー
└─ test/
   ├─ queue.test.ts        純粋な関数のテスト
   ├─ room.test.ts         Durable Object を動かすテスト（WebSocket 込み）
   ├─ protocol.test.ts     fixtures がスキーマに通るか
   └─ helpers.ts
```

## 4. web/

Next.js（App Router）。ルームの画面は `layout.tsx` で WebSocket を持ち、タブを切り替えても接続を張り直さない。

```
web/
├─ package.json
├─ next.config.ts
├─ open-next.config.ts
├─ wrangler.jsonc          web Worker。/api/* 以外を受け持つ
└─ src/
   ├─ app/
   │  ├─ layout.tsx        フォント、テーマ
   │  ├─ globals.css       デザインの決まりごと（CSS 変数、Tailwind のテーマ）
   │  ├─ page.tsx          トップ（サービスの説明。参加はリンクから）
   │  └─ r/[roomId]/
   │     ├─ [inviteKey]/page.tsx   参加（ニックネーム入力）
   │     ├─ layout.tsx     RoomProvider（WebSocket）、上部の再生中バー、下のタブ
   │     ├─ page.tsx       キュー（再生中 + これから）
   │     ├─ search/page.tsx
   │     └─ history/page.tsx
   ├─ features/            画面の部品を機能ごとに
   │  ├─ room/             RoomProvider, useRoom, 接続状態の表示
   │  ├─ player/           NowPlaying, PlayerControls, ProgressBar（推定再生位置）
   │  ├─ queue/            QueueList, QueueItem（ドラッグ、削除）
   │  ├─ search/           SearchBox, SearchResults
   │  ├─ history/          OpsList, PlaysList
   │  └─ join/             JoinForm
   ├─ components/ui/       Button, Sheet, Toast, Artwork, MemberBadge など、機能に依らない部品
   └─ lib/
      ├─ api.ts            HTTP（参加、検索）
      ├─ socket.ts         再接続つき WebSocket（ping、clientOpId、送信中の管理）
      ├─ session.ts        localStorage（ルームごとの memberId / memberToken）
      └─ format.ts         時間表示など
```

- データの扱いは `features/room` と `lib/` だけに集め、画面の部品は `useRoom()` から受け取って表示するだけにする（UI の作り込みと通信を別の人が並行して作れるように）
- 開発中は `lib/socket.ts` を偽のサーバー（`features/room/mock.ts`。fixtures を流す）に差し替えられるようにする

## 5. DJDriveIOS/

Xcode 27 のフォルダー参照なので、ディレクトリにファイルを置けばプロジェクトに入る（`project.xcproj` を触らなくてよい）。

```
DJDriveIOS/DJDriveIOS/
├─ App/
│  ├─ DJDriveIOSApp.swift      入口
│  └─ AppModel.swift           アプリ全体の依存（各 Store、Engine）をまとめて環境に入れる
├─ Core/                       画面を持たない部品
│  ├─ Protocol/                protocol/ と同じ形の Codable（Models.swift, Messages.swift, HTTP.swift）
│  ├─ Networking/
│  │  ├─ APIClient.swift       HTTP（ルーム作成、リンク再発行）
│  │  ├─ RoomConnection.swift  WebSocket（再接続、ping、hello）
│  │  └─ Outbox.swift          送信待ちの再生の報告（ファイルに保存）
│  └─ Storage/
│     ├─ Keychain.swift        hostToken, deviceId
│     └─ LocalStore.swift      ルーム一覧、最後の snapshot
├─ Room/
│  └─ RoomStore.swift          サーバー状態の写し（@Observable）。キュー操作の送信
├─ Player/                     再生（検証版 PlayerController の後継）
│  ├─ PlayerDriving.swift      プレイヤーの抽象（protocol）
│  ├─ MusicKitPlayerDriver.swift  ApplicationMusicPlayer を包む実物
│  ├─ PlayerEngine.swift       状態と判定の中心（@Observable）
│  ├─ QueueSyncer.swift        upcoming 全体をプレイヤーへ反映
│  ├─ StationService.swift     種の選択、ステーション取得、重複スキップ
│  └─ SongResolver.swift       songId → Song（キャッシュ）
├─ Music/
│  ├─ CatalogSearch.swift      MusicKit でのカタログ検索
│  └─ PlaylistExporter.swift   プレイリスト保存
├─ Features/                   画面（SwiftUI）
│  ├─ RoomList/                ルーム一覧、新しいルーム
│  ├─ Room/                    ルームの土台（タブ、再生中）
│  ├─ Player/                  NowPlayingView, PlayerControls
│  ├─ Queue/                   QueueView, QueueRow
│  ├─ Search/                  SearchView
│  ├─ Invite/                  QR、リンク共有、再発行
│  ├─ Members/                 参加者、ブロック
│  ├─ History/                 操作履歴、再生履歴
│  └─ Playlist/                プレイリスト保存
├─ DesignSystem/               色、文字、余白、共通部品（ArtworkView, MemberBadge …）
└─ Assets.xcassets

DJDriveIOS/DJDriveIOSTests/
├─ Player/
│  ├─ FakePlayer.swift         PlayerDriving の偽物（検証で見た癖を再現: Entry.id が変わる、反映が遅れる、ステーションが補充する）
│  ├─ QueueSyncerTests.swift
│  ├─ PlayerEngineTests.swift
│  └─ StationServiceTests.swift
├─ Protocol/
│  └─ FixtureCodingTests.swift  protocol/fixtures を読んで Codable を確かめる
└─ Room/
   └─ RoomStoreTests.swift
```

- 既存の `ContentView.swift` は `Features/Room/` へ移すか、消す
- Player/ と Core/ は画面を import しない。Features/ は Player/ と Room/ の公開された状態を読むだけ
