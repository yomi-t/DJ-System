# 検証アプリの処理フロー（PlayerController）

対象: `DJDriveIOS/DJDriveIOS/Spike/PlayerController.swift`

- **自前キュー**: `nowPlaying`（再生中）/ `upcoming`（これから）/ `played`（再生済み）。正しい状態として扱う
- **プレイヤーのキュー**: `ApplicationMusicPlayer.shared.queue`。実際に音を鳴らす。自前キューを写して合わせる
- **mode**: `idle`（未再生）/ `queue`（自前キューを再生中）/ `station`（ステーション再生中）

## 1. 全体像

```mermaid
flowchart LR
    Web[Web フォーム] -->|POST /add| DO[Durable Object]
    DO -->|WebSocket| WS[WebSocketClient]
    WS -->|曲ID| ADD["add(songID:)<br/>Apple Music から曲情報を取得"]
    UI[検索タブ] --> ADD2["add(song)"]
    ADD --> ADD2
    ADD2 --> OQ[(自前キュー)]
    OQ -->|写す| PQ[(プレイヤーのキュー)]
    PQ -->|状態・現在の曲の変化<br/>Combine + 0.25秒ポーリング| OBS["observe()"]
    OBS --> OQ
```

## 2. 状態（mode）の遷移

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> queue: ▶ 再生（upcoming に曲あり）
    idle --> station: ▶ 再生（upcoming が空）
    queue --> station: 自前の曲が尽きて<br/>ステーションの曲が始まった
    queue --> station: 予備: キュー終了を検知して<br/>ステーションを開始
    station --> queue: 追加曲が始まった<br/>（SWITCH DONE）
```

## 3. 曲を追加したとき

```mermaid
flowchart TD
    A["add(song)"] --> B[upcoming に追加]
    B --> C{mode}
    C -->|idle| D[何もしない<br/>▶ 再生でまとめて積む]
    C -->|queue| E{現在の曲の後ろに<br/>ステーションの曲がある?}
    E -->|ない| F[プレイヤーのキュー末尾に追加]
    E -->|ある| G[現在の曲より後ろを作り直す<br/>追加曲を先に、ステーションは後ろ]
    C -->|station| H[切り替えを予約<br/>→ 5. へ]
    F --> V[0.4秒後に MIRROR チェック]
    G --> V
```

## 4. 現在の曲が変わったとき

```mermaid
flowchart TD
    A[現在の曲が変わった] --> B{mode}
    B -->|idle| Z[何もしない]
    B -->|queue| C{upcoming が空 かつ<br/>自前の曲ではない?}
    C -->|はい| D[ステーションが始まった<br/>mode = station]
    C -->|いいえ| E[upcoming の先頭を<br/>nowPlaying に進める]
    E --> F{upcoming が空?<br/>= 最後の曲が始まった}
    F -->|いいえ| Z2[おわり]
    F -->|はい| G["appendStationIfNeeded()"]
    G --> H{後ろで前のステーションが<br/>曲を足し続けている?}
    H -->|はい| I[積まない]
    H -->|いいえ| J[当日の曲からランダムに1曲選び<br/>そのステーションを末尾に積む]
    J --> K[最後の曲が終わると<br/>iOS がそのままステーションへ]
    B -->|station| L{切り替え予約あり?}
    L -->|なし| M[ステーションの曲としてログ]
    L -->|あり・追加曲が始まった| N[SWITCH DONE<br/>mode = queue]
    L -->|あり・ステーションの次の曲が始まった| O[切り替え失敗<br/>その場でキューを差し替える]
```

## 5. ステーション再生中に曲が追加されたとき

```mermaid
sequenceDiagram
    participant G as ゲスト
    participant App as PlayerController
    participant P as プレイヤー
    G->>App: 曲を追加
    App->>App: 切り替えを予約<br/>（今の曲の終了時刻を予測）
    alt 方式A: 直後に差し込む（初期設定）
        App->>P: 今の曲の後ろを消して、追加曲を積む
        Note over P: ステーションは後ろに曲を補充し続ける
        P-->>App: 今の曲が終わり、追加曲が始まる
        App->>App: SWITCH DONE（予測とのズレを記録）<br/>mode = queue
    else 方式B: 終わる直前に差し替える
        loop 0.25秒ごと
            App->>P: 再生位置を確認
        end
        App->>P: 残り0.5秒でキューごと差し替えて再生
        App->>App: SWITCH DONE / mode = queue
    end
    Note over P: 追加曲が終わると、<br/>後ろのステーションがまた続きを流す
```

## 6. 並べ替え・削除

```mermaid
flowchart TD
    A[並べ替え / 削除] --> B[upcoming を更新]
    B --> C["enqueueMirror<br/>（プレイヤーへの変更を1つずつ順番に実行）"]
    C --> D{設定: 反映方式}
    D -->|部分| E[現在の曲より後ろを消して<br/>upcoming を入れ直す]
    D -->|全体| F[キュー全体を作り直して<br/>再生位置を戻す]
    E --> G{upcoming が空?}
    F --> G
    G -->|はい| H[ステーションを積み直す]
    G -->|いいえ| I[0.4秒後に MIRROR チェック]
    H --> I
```

## 7. 予備: キュー終了の判定（checkQueueExhausted）

ステーションを先に積めなかったときだけ働く。

```mermaid
flowchart TD
    A[0.25秒ごと] --> B{mode = queue かつ upcoming が空<br/>かつ nowPlaying あり<br/>かつ ステーション未積み?}
    B -->|いいえ| Z[何もしない]
    B -->|はい| C{再生中?}
    C -->|はい| D[一度再生された印を付ける<br/>終わり2秒前なら、その印も付ける]
    C -->|いいえ| E{一度再生された?}
    E -->|いいえ| Z2["何もしない<br/>（再生開始直後の一瞬の「停止」を<br/>終了と誤判定しないため）"]
    E -->|はい| F{停止 / 現在の曲なし /<br/>終わり近くまで再生後に停止?}
    F -->|はい| G[ステーションを開始<br/>mode = station]
    F -->|いいえ| Z3[何もしない]
```
