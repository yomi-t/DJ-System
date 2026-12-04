# 作業計画（サブエージェントで並列に進める）

## 1. 考え方

- **最初に約束事（`protocol/`）を固める。** これさえ決まれば、server・web・iOS は互いの完成を待たずに作れる
- **担当ごとにディレクトリを分ける**（[structure.md](./structure.md)）。同じファイルを2人が触らない
- **UI は通信の仕組みと切り離す。** 通信やデータの層は UI が決まる前に作り始め、画面は UI が決まってから作る
- 各サブエージェントは自分専用の作業コピー（git worktree）で作業し、終わったら私（メイン）が確認して開発ブランチへまとめる
- 私（メイン）の仕事: 約束事を書く、作業を割り振る、出てきたものを確認してまとめる、つなぎ合わせて試す

## 2. 段階と並列の分け方

```mermaid
flowchart LR
    P0["0. 土台（メイン）<br/>protocol/ と fixtures<br/>workspaces、空のディレクトリ"]
    UI["UI を一緒に決める<br/>（ユーザーとメイン）<br/>docs/ui.md、モック"]
    A["A server"]
    B["B iOS 再生エンジン"]
    C["C iOS 通信と状態"]
    D["D web 通信と状態"]
    E["E web 画面"]
    F["F iOS 画面"]
    I["結合（メイン）<br/>本番相当へデプロイ"]
    T["実機・実車の確認<br/>（ユーザー）"]
    P0 --> A & B & C & D
    UI --> E & F
    D --> E
    C --> F
    B --> F
    A --> I
    E --> I
    F --> I
    I --> T
```

| 段階 | 担当 | 内容 | 触るディレクトリ | 確かめ方 |
|---|---|---|---|---|
| 0 | メイン | protocol の型・スキーマ・fixtures、npm workspaces、各ディレクトリの空の土台、依存パッケージを先に入れる | `protocol/` ほか全体（最初だけ） | 型チェックが通る |
| 1 | A | server 全部（ルーム作成、参加、WebSocket、キュー操作、再生の報告、ブロック、リンク再発行、作成数の制限、検索プロキシ、JWT） | `server/` | vitest（Durable Object を動かすテスト）|
| 1 | B | iOS 再生エンジン（検証版の移植。`PlayerDriving` で抽象化し、偽プレイヤーでテスト） | `DJDriveIOS/.../Player/`, `Tests/Player/` | ユーザーが Xcode でテストを実行 |
| 1 | C | iOS 通信と状態（APIClient、RoomConnection、Outbox、Keychain、LocalStore、RoomStore、Codable） | `DJDriveIOS/.../Core/`, `Room/`, `Tests/Protocol/`, `Tests/Room/` | 同上 |
| 1 | D | web 通信と状態（socket、session、api、RoomProvider / useRoom、偽サーバー） | `web/src/lib/`, `web/src/features/room/` | vitest、型チェック |
| 1 | メイン + ユーザー | UI を決める（並行して） | `docs/ui.md`, `design/` | ユーザーが OK |
| 2 | E | web 画面（参加、キュー、検索、履歴、再生中） | `web/src/app/`, `web/src/features/*`（room 以外）, `components/ui/` | 偽サーバーで動かしてスクリーンショット |
| 2 | F | iOS 画面（ルーム一覧、再生中、キュー、検索、QR、参加者、履歴、保存）と App/ | `DJDriveIOS/.../Features/`, `DesignSystem/`, `App/`, `Music/` | ユーザーが実機で |
| 3 | メイン | 結合、Cloudflare へデプロイ、通しで試す | 全体（不具合の修正） | 実機と Web で一通り |
| 4 | ユーザー | 実車での確認（長時間、マップを前面、CarPlay、トンネル） | — | 要件 5 章 |

- 段階 1 は **4つ同時**（A・B・C・D）。段階 2 は **2つ同時**（E・F）。E と F は UI が決まり次第、段階 1 の残りを待たずに始められる（D・C の公開する形は段階 0 で決めておく）
- iOS は、このクラウド環境では Xcode でビルドもテストもできない。B・C・F の結果はユーザーにビルドしてもらって確かめる。そのため iOS の担当には「コンパイルが通ることを特に注意して、小さく書く」ことを指示する
- サブエージェントのモデル: 実装は Sonnet。私（メイン）が割り振りと確認をする

## 3. ぶつかりやすいところ

| 場所 | 対策 |
|---|---|
| `package-lock.json`（全体で1つ） | 段階 0 で必要なパッケージをまとめて入れておく。途中で足したら、まとめるときに私が作り直す |
| `protocol/` | 段階 1 以降は私だけが直す。担当が変えたいときは報告してもらう |
| iOS の `Core/Protocol/` | C が書く。B・F は読むだけ |
| `project.xcproj` | フォルダー参照なので触らない。設定の変更が必要なら報告してもらう |
| シークレット | `.dev.vars`、`.p8` はコミットしない。gitignore を段階 0 で用意 |
