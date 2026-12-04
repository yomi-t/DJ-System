# ディレクトリ構成

> 方針
> - **作業する人（サブエージェント）ごとにディレクトリが分かれるようにする。** 同じファイルを複数の人が同時に触らないことが、並列作業の前提。
> - 3つ（server / web / iOS）の約束事は `protocol/` に1か所だけ書く。

## 1. リポジトリ全体

```
DJ-System/
├─ package.json            npm workspaces（protocol, server, web）。一番上で npm install を1回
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
   └─ ui.md                UI の決まりごと
```

### npm workspaces

- 一番上の `package.json` に `"workspaces": ["protocol", "server", "web"]` を書く
- `web/package-lock.json` は消し、一番上の `package-lock.json` 1つにまとめる
- server と web は `"@dj/protocol": "*"` を依存に書き、`import { ... } from "@dj/protocol"` で読む
- 各ディレクトリでのコマンドは `npm run <script> -w web` のように一番上から実行できる
- Cloudflare へのデプロイ（wrangler、OpenNext）は各ディレクトリから行う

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
│  │  ├─ rooms.ts          POST /api/rooms, /join, /invite、GET /preview（参加画面用）
│  │  ├─ search.ts         GET /api/rooms/:id/search
│  │  └─ ws.ts             GET /api/rooms/:id/ws → RoomDO へ
│  ├─ room/
│  │  ├─ RoomDO.ts         Durable Object 本体。受け取ったメッセージを下のモジュールへ振り分けるだけ
│  │  ├─ db.ts             SQLite のテーブル作成と移行、よく使う SQL
│  │  ├─ queue.ts          追加・並べ替え・削除（純粋な関数。テストしやすくする）
│  │  ├─ members.ts        参加、ブロック（再入室は防がない）、トークン照合、招待リンクの配布
│  │  ├─ player.ts         player.started / ended / state の反映、再生操作（再生・一時停止・スキップ・前の曲）の中継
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

Next.js（App Router）。ルームは1画面にまとめ、検索・共有・メンバー・履歴はシートで出す（ページは分けない）。WebSocket はルームの `layout.tsx` で持つ。

```
web/
├─ package.json
├─ next.config.ts
├─ open-next.config.ts
├─ wrangler.jsonc          web Worker。/api/* 以外を受け持つ
└─ src/
   ├─ app/
   │  ├─ layout.tsx        Murecho の読み込み、テーマ
   │  ├─ globals.css       デザインの決まりごと（CSS 変数、Tailwind のテーマ）
   │  ├─ page.tsx          トップ（サービスの説明。参加はリンクから）
   │  └─ r/[roomId]/
   │     ├─ [inviteKey]/page.tsx   参加（preview を表示、ニックネーム入力）
   │     ├─ layout.tsx     RoomProvider（WebSocket）
   │     └─ page.tsx       ルーム（再生中 + キュー + 曲を追加）。シートの開閉もここ
   ├─ features/            機能ごとの部品
   │  ├─ room/             RoomProvider, useRoom, 接続状態、偽サーバー（mock.ts）
   │  ├─ player/           NowPlaying（回るレコード）、PlayerControls（前・再生/一時停止・次）、ProgressBar
   │  ├─ queue/            QueueList, QueueItem（ドラッグで並べ替え、スワイプで削除）
   │  ├─ search/           SearchSheet（検索欄、結果、追加の知らせ）
   │  ├─ share/            ShareSheet（QR、リンクを共有・コピー）
   │  ├─ members/          MemberStack（右上のアイコンの連なり）、MembersSheet（一覧のみ）
   │  ├─ history/          HistorySheet（再生 / 操作の切り替え）
   │  └─ join/             JoinForm, RoomPreview
   ├─ components/ui/       Disc（レコード）, Sheet, Button, IconButton, Toast, Artwork, Avatar
   └─ lib/
      ├─ api.ts            HTTP（preview、参加、検索）
      ├─ socket.ts         再接続つき WebSocket（ping、clientOpId、送信中の管理）
      ├─ session.ts        localStorage（ルームごとの memberId / memberToken）
      ├─ artwork.ts        アートワーク URL のひな形を埋める、上部の面の色を取る
      └─ format.ts         時間表示など
```

- データの扱いは `features/room` と `lib/` だけに集め、画面の部品は `useRoom()` から受け取って表示するだけにする（UI と通信を別の人が並行して作れるように）
- 開発中は `lib/socket.ts` を偽のサーバー（`features/room/mock.ts`。fixtures を流す）に差し替えられるようにする

## 5. DJDriveIOS/

画面を持たない部分（通信の型、通信、状態、再生エンジンの判定）は、ローカルの Swift Package `DJCore` に分ける。MusicKit・キーチェーン・SwiftUI に触る部分だけアプリに残す。

- ねらい: `DJCore` は Apple 専用の仕組みに頼らないので、Linux（このクラウド環境）でも `swift test` でテストできる。サブエージェントが自分で確かめながら書ける
- アプリは Xcode 27 のフォルダー参照なので、ディレクトリにファイルを置けばプロジェクトに入る。`DJCore` はプロジェクトにローカルパッケージとして1回だけ追加する（Xcode での作業。ユーザーにお願いする）

```
DJDriveIOS/
├─ DJDriveIOS.xcodeproj
├─ Config/                       xcconfig、Info.plist（既存）
├─ Packages/
│  └─ DJCore/
│     ├─ Package.swift           iOS 27 / macOS / Linux。外部の依存なし
│     ├─ Sources/
│     │  ├─ DJProtocol/          protocol/ と同じ形の Codable（Models, Messages, HTTP, Errors）
│     │  ├─ DJNetworking/        APIClient, RoomConnection（WebSocket、再接続、ping、hello）, Outbox
│     │  ├─ DJRoom/              RoomStore（@Observable）。サーバー状態の写し、キュー操作の送信
│     │  └─ DJPlayback/          再生エンジンの判定部分
│     │     ├─ PlayerDriving.swift     プレイヤーの抽象（MusicKit の型を使わない。曲は TrackRef で表す）
│     │     ├─ PlayerEngine.swift      状態と判定の中心（@Observable）
│     │     ├─ QueueSyncer.swift       upcoming 全体をプレイヤーへ反映
│     │     ├─ StationPolicy.swift     種の選択、重複スキップ、同じ曲の再開判定
│     │     └─ PreviousPolicy.swift    前の曲（3秒ルール）
│     └─ Tests/
│        ├─ DJProtocolTests/     protocol/fixtures を読んで Codable を確かめる
│        ├─ DJRoomTests/
│        └─ DJPlaybackTests/     FakePlayer（検証で見た癖を再現: Entry.id が変わる、反映が遅れる、ステーションが補充する）
├─ DJDriveIOS/                   アプリ本体
│  ├─ App/
│  │  ├─ DJDriveIOSApp.swift     入口
│  │  ├─ AppModel.swift          依存をまとめて環境に入れる
│  │  └─ RootTabView.swift       標準 TabView（再生中 / ルーム一覧 / 新規作成）
│  ├─ Platform/                  Apple 専用の実装（DJCore の抽象を満たす）
│  │  ├─ MusicKitPlayerDriver.swift   ApplicationMusicPlayer を包む
│  │  ├─ MusicKitStationSource.swift  ステーションの取得
│  │  ├─ SongResolver.swift      songId → Song、TrackRef への変換
│  │  ├─ CatalogSearch.swift     MusicKit でのカタログ検索
│  │  ├─ PlaylistExporter.swift  プレイリスト保存
│  │  ├─ Keychain.swift          hostToken, deviceId
│  │  └─ LocalStore.swift        ルーム一覧、最後の snapshot
│  ├─ Features/
│  │  ├─ NowPlaying/             再生中の画面（レコード、操作、キュー、曲を追加）
│  │  ├─ Queue/                  QueueList, QueueRow
│  │  ├─ Search/                 SearchSheet
│  │  ├─ Share/                  ShareSheet（QR、共有、コピー、再発行）
│  │  ├─ Members/                MemberStack, MembersSheet（ブロック）
│  │  ├─ History/                HistorySheet（再生 / 操作）
│  │  ├─ RoomList/               ルーム一覧
│  │  ├─ CreateRoom/             新規作成
│  │  └─ Playlist/               プレイリスト保存
│  ├─ DesignSystem/              色、DiscView（回るレコード）、ガラスのボタンの使い方、Avatar
│  └─ Resources/
│     ├─ Assets.xcassets
│     └─ Fonts/                  Murecho（Info.plist の UIAppFonts に登録）
├─ DJDriveIOSTests/              アプリ側のテスト（Platform の薄いテストだけ）
└─ DJDriveIOSUITests/
```

- 依存の向き: Features → DJRoom / DJPlayback、Platform → DJCore の抽象。DJCore はアプリのものを何も import しない
- 既存の `ContentView.swift` は消す
- Linux で `swift test` を動かすには、このクラウド環境に Swift を入れる必要がある（入れられるかは段階 0 で確かめる）
