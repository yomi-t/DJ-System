# 検証アプリの処理フロー（PlayerController）

対象: `DJDriveIOS/DJDriveIOS/Spike/PlayerController.swift`

- **自前キュー**: `nowPlaying`（再生中）/ `upcoming`（これから）/ `played`（再生済み）。正しい状態として扱う
- **プレイヤーのキュー**: `ApplicationMusicPlayer.shared.queue`。実際に音を鳴らす
- **mode**: `idle`（未再生）/ `queue`（自前の曲を再生中）/ `station`（ステーション再生中）
- **基本ルール「upcoming 全体を確定させる」**: プレイヤーのキューの「現在より後ろ」を upcoming 全体と同じ並びにする。
  upcoming が空ならステーション。
  決めるのはアプリ、切り替えを実行するのは iOS。先に積んでおくので、アプリがバックグラウンドでサスペンドされても、受け取り済みの曲はすべて途切れず流れる。

## 1. 全体像

```mermaid
flowchart LR
    Web[Web フォーム] -->|POST /add| DO[Durable Object]
    DO -->|WebSocket| WS[WebSocketClient]
    WS -->|曲ID| ADD["add(songID:)<br/>Apple Music から曲情報を取得"]
    UI[検索タブ] --> ADD2["add(song)"]
    ADD --> ADD2
    ADD2 --> OQ[(自前キュー)]
    OQ -->|"後ろを決め直す syncNext()"| PQ[(プレイヤーのキュー<br/>現在 + upcoming 全体<br/>空ならステーション)]
    PQ -->|状態・現在の曲の変化<br/>Combine + 0.25秒ポーリング| OBS["observe()"]
    OBS -->|現在の曲が変わった| OQ
```

## 2. 状態（mode）の遷移

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> queue: ▶ 再生（upcoming に曲あり）
    idle --> station: ▶ 再生（upcoming が空）
    queue --> station: 次に積んであったステーションの曲が始まった
    station --> queue: 次に積んだ自前の曲が始まった（SWITCH DONE）
    queue --> queue: 自前の曲が次の自前の曲へ
    queue --> station: 予備: 止まったので<br/>ステーションを開始
```

## 3. 追加 / 並べ替え / 削除

```mermaid
flowchart TD
    A["add / move / delete"] --> B[upcoming を更新]
    B --> C{"mode = station かつ<br/>upcoming が空だった?"}
    C -->|はい 追加のとき| D[今のトラックの残り時間から<br/>終了予測時刻を記録]
    C -->|いいえ| E["syncNext()"]
    D --> E
    E --> F["enqueueMirror<br/>（プレイヤーへの変更は1つずつ順番に）"]
    F --> G["次を決める（5. へ）<br/>upcoming の先頭が変わらなければ何もしない"]
```

## 4. 現在の曲が変わったとき

```mermaid
flowchart TD
    A[現在の曲が変わった] --> B{新しい曲は}
    B -->|upcoming の先頭| C["promote<br/>nowPlaying を played へ<br/>先頭を nowPlaying に<br/>mode = queue"]
    B -->|upcoming の2番目以降| D["ずれを記録して<br/>その位置を promote"]
    B -->|今の nowPlaying と同じ曲| E[何もしない]
    B -->|どれでもない| F["ステーションの曲<br/>nowPlaying を played へ<br/>nowPlaying = nil / mode = station"]
    C --> G{"mode が station から<br/>queue になった?"}
    D --> G
    E --> H["syncNext()"]
    F --> H
    G -->|はい| I["SWITCH DONE をログ<br/>追加から何秒後か<br/>actual - predictedEnd"]
    G -->|いいえ| H
    I --> H
```

## 5. 現在より後ろを決める（syncNext）

```mermaid
flowchart TD
    A["syncNext()"] --> A0{"mode = idle または<br/>現在のエントリなし?"}
    A0 -->|はい| Z[何もしない]
    A0 -->|いいえ| B{upcoming に曲がある?}
    B -->|はい| C{"現在より後ろの先頭 N 曲が<br/>upcoming と同じ並び?<br/>N = upcoming の曲数"}
    C -->|はい| Z1["何もしない<br/>その後ろのステーションの曲は気にしない"]
    C -->|いいえ| D[現在より後ろを全部消す]
    D --> E["upcoming 全体を末尾に積む<br/>UPCOMING SET"]
    E --> E2["ステーションが後ろを補充し直すことがある<br/>upcoming より後ろなので問題ない"]
    B -->|いいえ| F{"直後が、upcoming から<br/>削除された自前の曲?"}
    F -->|はい| F2[後続を消す]
    F -->|いいえ| G
    F2 --> G{後ろにエントリが残っている?}
    G -->|はい| H["そのまま使う<br/>NEXT = station (kept)"]
    G -->|いいえ| H2{mode = station?}
    H2 -->|はい| H3["現在のステーションが供給する<br/>何もしない"]
    H2 -->|いいえ| I[当日の曲からランダムに種を選ぶ]
    I --> J[ステーションを取得]
    J --> K{"まだ upcoming は空で<br/>後ろも空?"}
    K -->|いいえ| Z2[積まない]
    K -->|はい| L["ステーションを末尾に積む<br/>NEXT = station 名 seed=種"]
    E2 --> M["player after current の一覧をログ"]
    H --> M
    L --> M
```

## 6. ステーション再生中に曲が追加されたとき

```mermaid
sequenceDiagram
    participant G as ゲスト
    participant App as PlayerController
    participant P as プレイヤー
    G->>App: 曲を追加
    App->>App: upcoming に追加<br/>今のトラックの残りから終了時刻を予測
    App->>P: 後続（ステーションの先読み）を全部消す
    App->>P: upcoming 全体（追加曲を含む）を末尾に積む
    Note over P: ステーションは後ろに曲を補充し直すことがある
    P-->>App: 今のトラックが終わり、追加曲が始まる
    App->>App: promote / SWITCH DONE（予測とのズレを記録）<br/>mode = queue
    App->>P: 次を決め直す（upcoming が空なら残りのステーションの曲が続く）
```

## 7. 予備: 止まったときの再開（checkQueueExhausted）

iOS 任せの切り替えが失敗して、後ろに何も無いまま止まったときだけ働く。

```mermaid
flowchart TD
    A[0.25秒ごと] --> B{"mode が idle ではない<br/>かつ 再開処理中ではない?"}
    B -->|いいえ| Z[何もしない]
    B -->|はい| C{再生中?}
    C -->|はい| D[一度再生された印を付ける<br/>終わり2秒前なら、その印も付ける]
    C -->|いいえ| E{一度再生された?}
    E -->|いいえ| Z2["何もしない<br/>（再生開始直後の一瞬の「停止」を<br/>終了と誤判定しないため）"]
    E -->|はい| E2{現在の曲の後ろにエントリがある?}
    E2 -->|はい| Z3[何もしない<br/>iOS が進める]
    E2 -->|いいえ| F{"停止 / 現在の曲なし /<br/>終わり近くまで再生後に停止?"}
    F -->|いいえ| Z4[何もしない]
    F -->|はい| G{upcoming に曲がある?}
    G -->|はい| H["upcoming の先頭を再生"]
    G -->|いいえ| I["startStation<br/>mode = station"]
```
