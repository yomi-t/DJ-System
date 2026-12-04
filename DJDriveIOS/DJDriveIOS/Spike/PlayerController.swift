//
//  PlayerController.swift
//  技術検証の中心。自前キュー（真実の源）と ApplicationMusicPlayer を同期する。
//
//  ■ 基本方針「upcoming 全体を確定させる」
//   プレイヤーのキューの「現在のエントリより後ろ」を、upcoming 全体と同じ並びにする。
//     現在 → upcoming[0] → upcoming[1] → … → （upcoming が空ならステーション）
//   決めるのはアプリ、曲の切り替えを実行するのは iOS。
//   先に積んでおくので、アプリがバックグラウンドでサスペンドされても、受け取り済みの曲はすべて
//   ギャップレスに流れる。CarPlay / ロック画面の「次へ」でも何曲でも進める。
//   （以前は「次の1曲だけ」積んでいたが、サスペンド中に1曲先までしか進めないので全体にした）
//
//  ■ 後ろを決め直す（syncNext）タイミングとルール
//   - 現在エントリが変わったとき（自前の状態を更新した後）
//   - 曲が追加された / 並べ替えられた / 削除されたとき
//   ルール: 後ろの先頭 upcoming.count 個が upcoming と一致していれば何もしない（その後ろにステーションの曲が
//   続いていてもよい）。一致しなければ後ろを全部消して upcoming 全体を積み直す。
//   プレイヤーへの変更は enqueueMirror のチェーンで1つずつ直列に実行する。
//
//  ■ ステーション
//   upcoming が空のとき、当日追加された曲（songsToday）からランダムに種を選び、そのステーションを次として積む。
//   ステーション再生中・積んである間に曲が追加されたら、後続エントリを消して追加曲を次として積み直す
//   （= 追加曲がステーションに置き換わって次になる）。
//
//  ■ 実機で分かったこと（重要）
//   ステーションは、後続エントリを消しても再生成して補充し続ける。
//   なので「後続を消して自前の曲を積んだ」直後でも、自前の曲の「後ろ」にステーションの曲が現れることがある。
//   それは「次」より先なので無視してよい。その自前の曲が始まって upcoming が空なら、残っているステーションの曲が
//   そのまま続く（"station (kept)"）。後続が何も無いときだけ、新しくランダムな種でステーションを取得する。
//
//  ■ 状態の対応関係
//   upcoming  : まだ再生していない自前キュー（真実の源）
//   nowPlaying: 自前キュー由来で再生中の曲（ステーション再生中は nil）
//   played    : 再生済み
//
//  ■ フォールバック
//   iOS 任せの切り替えが失敗してキューが空のまま止まったときだけ、checkQueueExhausted が拾って再開する。
//
//  Now Playing / リモートコマンド（質問4）:
//   ApplicationMusicPlayer は自分で Now Playing 情報とリモートコマンドを扱うはずなので、
//   既定では MPRemoteCommandCenter を触らない。確認用に設定画面から手動ハンドラを有効化できる。
//

import Foundation
import Observation
import Combine
import MusicKit
import MediaPlayer  // MPNowPlayingInfoCenter / MPRemoteCommandCenter 用。MediaPlayer にも MusicPlayer という名前があるため、MusicKit 側は MusicKit.MusicPlayer と明示する
import SwiftUI

enum PlaybackMode: String {
    case idle      // まだ何も再生していない
    case queue     // 自前キューを再生中
    case station   // ステーション再生中
}

struct QueueItem: Identifiable, Equatable {
    let id = UUID()
    let song: Song
    let addedBy: String
    static func == (l: QueueItem, r: QueueItem) -> Bool { l.id == r.id }
}

@MainActor
@Observable
final class PlayerController {
    // MARK: 画面用の状態
    private(set) var upcoming: [QueueItem] = []
    private(set) var nowPlaying: QueueItem?
    private(set) var played: [QueueItem] = []
    private(set) var mode: PlaybackMode = .idle
    private(set) var status: MusicKit.MusicPlayer.PlaybackStatus = .stopped
    private(set) var entryTitle: String = "-"
    private(set) var entrySubtitle: String = ""
    private(set) var entryArtwork: Artwork?
    private(set) var stationSeedTitle: String?

    // ApplicationMusicPlayer は Sendable ではないため、MainActor から play() などの async メソッドを呼ぶと
    // Swift 6 ではデータ競合エラーになる。参照は不変の共有インスタンスで、本クラス(MainActor)からしか触らないので検査を外す。
    @ObservationIgnored nonisolated(unsafe) private let player = ApplicationMusicPlayer.shared
    @ObservationIgnored private let logger: SpikeLogger

    /// 当日に追加された全曲（ステーションの種選び用。メモリのみ）
    @ObservationIgnored private var songsToday: [Song] = []

    @ObservationIgnored private var lastEntryID: String?
    @ObservationIgnored private var lastStatus: MusicKit.MusicPlayer.PlaybackStatus?
    @ObservationIgnored private var isStartingStation = false
    @ObservationIgnored private var isRecovering = false
    /// プレイヤーの「現在より後ろ」の先頭に自分で積んだ自前の曲（先頭から順に。曲IDで記録）。
    /// promote のたびに先頭から消す。upcoming が全部削除されたとき、プレイヤーに残った分を見つけるために使う。
    /// 注: 実機で Entry.id は安定しないことが分かった（積んだときの ID と、再生が始まったときの ID が違う）。
    ///     ID で見分けると自前の曲を「ステーションの曲」と誤認し、同じ曲を延々と積み直していたため、曲ID + 並び順で見分ける。
    @ObservationIgnored private var insertedOurs: [MusicItemID] = []
    /// 当日すでに流れた曲（自前の曲 + ステーションの曲）の曲ID。ステーションが同じ曲を流したら飛ばすために使う。
    /// 実機で、曲から作ったステーションは1曲目がその曲自身になり、さっき流れた曲がもう一度流れていた。
    @ObservationIgnored private var playedSongIDs: Set<MusicItemID> = []
    /// 連続して自動スキップした回数。ステーションが同じ曲ばかり返すときに無限にスキップしないための上限用。
    @ObservationIgnored private var consecutiveAutoSkips = 0
    private let maxConsecutiveAutoSkips = 5
    /// 直前の observe で見た再生位置。同じ曲のエントリ変更が「同じ曲の再生し直し」か「ID が変わっただけ」かを見分ける。
    @ObservationIgnored private var lastPlaybackTime: TimeInterval = 0
    /// 最後の曲の末尾付近まで再生したのを見た（フォールバックの終了検知用）
    @ObservationIgnored private var sawNearEndOfLast = false
    /// 現在のエントリが一度でも playing になったか（読み込み直後の stopped を「終了」と誤判定しないため）
    @ObservationIgnored private var hasPlayedCurrent = false
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var mirrorChain: Task<Void, Never>?

    // ステーション → 自前の曲の切り替えタイミング計測
    @ObservationIgnored private var switchRequestedAt: Date?
    @ObservationIgnored private var predictedStationEnd: Date?

    init(logger: SpikeLogger) {
        self.logger = logger
        status = player.state.playbackStatus
        startObserving()
    }

    // MARK: - 監視

    private func startObserving() {
        // ApplicationMusicPlayer の state / queue は Apple 側の ObservableObject なので、ここだけ Combine で購読する。
        // （自前の型は @Observable を使う）
        // objectWillChange は「変更の直前」に呼ばれるので、次の RunLoop で値を読む。
        player.state.objectWillChange
            .sink { [weak self] _ in Task { @MainActor in self?.observe("state") } }
            .store(in: &cancellables)
        player.queue.objectWillChange
            .sink { [weak self] _ in Task { @MainActor in self?.observe("queue") } }
            .store(in: &cancellables)
        // VERIFY: player.queue は差し替え時に別インスタンスになる可能性があり、その場合 sink が切れる。
        //         保険として 0.25 秒ポーリングも併用（バックグラウンドで再生中は動き続けるはず。止まれば logger の時刻の飛びで分かる）。
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.observe("poll") }
        }
    }

    private func observe(_ source: String) {
        let st = player.state.playbackStatus
        if st != lastStatus {
            logger.log("player", "playbackStatus \(describe(lastStatus)) -> \(describe(st)) (via \(source), mode=\(mode.rawValue))")
            lastStatus = st
            status = st
        }
        let entry = player.queue.currentEntry
        let entryID = entry.map { "\($0.id)" }
        if entryID != lastEntryID {
            lastEntryID = entryID
            entryTitle = entry?.title ?? "-"
            entrySubtitle = entry?.subtitle ?? ""
            entryArtwork = entry?.artwork
            handleEntryChange(entry, source: source)
        }
        lastPlaybackTime = player.playbackTime
        checkQueueExhausted()
    }

    // MARK: - 現在エントリが変わったとき

    private func handleEntryChange(_ entry: ApplicationMusicPlayer.Queue.Entry?, source: String) {
        logger.log("entry", "current -> '\(entry?.title ?? "nil")' songID=\(songID(of: entry)?.rawValue ?? "?") mode=\(mode.rawValue) via \(source)")
        logNowPlayingInfo()
        guard let entry else { return }

        hasPlayedCurrent = false
        sawNearEndOfLast = false
        let modeBefore = mode

        if let first = upcoming.first, matches(entry, song: first.song) {
            promote(at: 0)
        } else if let idx = upcoming.firstIndex(where: { matches(entry, song: $0.song) }) {
            logger.log("queue", "advance: player skipped \(idx) of our items (desync?) -> promoting index \(idx)")
            promote(at: idx)
        } else if let np = nowPlaying, matches(entry, song: np.song),
                  !(lastPlaybackTime > 5 && player.playbackTime < 3) {
            // 同じ曲のまま（entry ID だけ変わった）。何もしない
            // 実機で、キューを変更すると再生中の曲のエントリIDが変わり、エントリ変更として届くことがある（再生位置は続いている）。
        } else {
            // ここに来るのは「自前の曲ではない」か、「さっきまで流れていた自前の曲が頭から流れ直した」場合。
            // 後者は実機で確認: 種の曲から作ったステーションの1曲目が種の曲そのもので、同じ曲が2回続いた（14:34:42）。
            // どちらもステーションのトラックとして扱い、下の重複判定でスキップする。
            // 自前の曲ではない = ステーションのトラック
            if let np = nowPlaying { played.append(np) }
            nowPlaying = nil
            if mode != .station {
                mode = .station
                logger.log("station", "STATION STARTED with '\(entry.title)' seed='\(stationSeedTitle ?? "?")' (from \(modeBefore.rawValue))")
            } else {
                logger.log("station", "station track: '\(entry.title)' (\(entry.subtitle ?? ""))")
            }
            // ステーションが、当日すでに流れた曲 / これから流れる自前の曲と同じ曲を流したら飛ばす。
            // （種の曲から始まるケースもこれで飛ばせる）
            if let id = songID(of: entry) {
                let isDuplicate = playedSongIDs.contains(id) || songsToday.contains { $0.id == id }
                if isDuplicate, consecutiveAutoSkips < maxConsecutiveAutoSkips {
                    consecutiveAutoSkips += 1
                    logger.log("station", "DUP SKIP (\(consecutiveAutoSkips)/\(maxConsecutiveAutoSkips)): '\(entry.title)' already played or queued today. skipping to next")
                    enqueueMirror("skip duplicate station track") {
                        do {
                            try await self.player.skipToNextEntry()
                        } catch {
                            self.logger.log("error", "dup skip failed: \(error)")
                        }
                    }
                    return  // 次のエントリ変更で改めて処理する
                }
                if isDuplicate {
                    logger.log("station", "DUP SKIP limit reached. playing '\(entry.title)' anyway")
                }
                playedSongIDs.insert(id)
            }
            consecutiveAutoSkips = 0
        }

        if modeBefore == .station, mode == .queue {
            finishStationSwitch()
        }
        syncNext(reason: "entry changed")
    }

    private func promote(at index: Int) {
        if let np = nowPlaying { played.append(np) }
        for skipped in upcoming[..<index] { played.append(skipped) }
        nowPlaying = upcoming[index]
        insertedOurs.removeFirst(min(index + 1, insertedOurs.count))
        playedSongIDs.insert(upcoming[index].song.id)
        consecutiveAutoSkips = 0
        upcoming.removeSubrange(0...index)
        mode = .queue
        stationSeedTitle = nil
        logger.log("queue", "now playing (ours): '\(nowPlaying!.song.title)' added by \(nowPlaying!.addedBy); upcoming=\(upcoming.count)")
    }

    /// ステーション → 自前の曲に切り替わったとき。追加時に記録した予測終了時刻とのズレを出す。
    private func finishStationSwitch() {
        let now = Date()
        var msg = "SWITCH DONE."
        if let req = switchRequestedAt {
            msg += " added \(String(format: "%.1f", now.timeIntervalSince(req)))s ago."
        }
        if let predicted = predictedStationEnd {
            msg += " actual - predictedEnd = \(String(format: "%+.2f", now.timeIntervalSince(predicted)))s"
        }
        logger.log("station", msg)
        switchRequestedAt = nil
        predictedStationEnd = nil
    }

    // MARK: - 追加 / 並べ替え / 削除

    func add(_ song: Song, addedBy: String) {
        let wasEmpty = upcoming.isEmpty
        let item = QueueItem(song: song, addedBy: addedBy)
        upcoming.append(item)
        songsToday.append(song)
        logger.log("queue", "add '\(song.title)' by \(addedBy) (mode=\(mode.rawValue), upcoming=\(upcoming.count))")

        // ステーション再生中に最初の曲が追加されたら、切り替えの精度計測用に「今のトラックの残り」を記録する
        if mode == .station, wasEmpty {
            switchRequestedAt = Date()
            if let dur = currentSong()?.duration {
                let remaining = max(0, dur - player.playbackTime)
                predictedStationEnd = Date().addingTimeInterval(remaining)
                logger.log("station", "added during station: current track remaining ~\(String(format: "%.1f", remaining))s")
            } else {
                predictedStationEnd = nil
                logger.log("station", "added during station: duration unknown (entry.item not a song?)")
            }
        }
        syncNext(reason: "add")
    }

    /// WebSocket から曲IDだけが来たとき用。カタログから取得して追加する。
    func add(songID: String, addedBy: String) async {
        do {
            let request = MusicCatalogResourceRequest<Song>(matching: \.id, equalTo: MusicItemID(songID))
            let response = try await request.response()
            guard let song = response.items.first else {
                logger.log("error", "song id \(songID) not found in catalog")
                return
            }
            add(song, addedBy: addedBy)
        } catch {
            logger.log("error", "fetch song \(songID) failed: \(error)")
        }
    }

    func move(from source: IndexSet, to destination: Int) {
        upcoming.move(fromOffsets: source, toOffset: destination)
        logger.log("queue", "reorder -> \(upcoming.map { $0.song.title }.joined(separator: " | "))")
        syncNext(reason: "reorder")
    }

    func delete(at offsets: IndexSet) {
        let names = offsets.map { upcoming[$0].song.title }
        upcoming.remove(atOffsets: offsets)
        logger.log("queue", "delete \(names)")
        if upcoming.isEmpty {
            // 追加曲が無くなったので、切り替え計測はやり直し
            switchRequestedAt = nil
            predictedStationEnd = nil
        }
        syncNext(reason: "delete")
    }

    /// プレイヤーへの変更は順番に1つずつ実行する（並べ替え連打で競合しないように）。
    private func enqueueMirror(_ label: String, _ work: @escaping @MainActor () async -> Void) {
        let prev = mirrorChain
        mirrorChain = Task {
            await prev?.value
            await work()
        }
    }

    // MARK: - 現在より後ろ（upcoming 全体 → ステーション）を決める

    private func syncNext(reason: String) {
        enqueueMirror("syncNext (\(reason))") {
            await self.performSyncNext(reason: reason)
        }
    }

    private func performSyncNext(reason: String) async {
        guard mode != .idle, player.queue.currentEntry != nil else { return }
        let started = Date()
        let changed = await decideNext()
        if changed {
            // ステーションは後続を再生成することがあるので、少し待ってから実際の並びを見る
            try? await Task.sleep(for: .milliseconds(400))
            logger.log("queue", "syncNext (\(reason)) changed player queue in \(ms(since: started)) ms")
        }
        logTrailing()
    }

    /// upcoming 全体（空ならステーション）をプレイヤーの「現在より後ろ」に反映する。プレイヤーのキューを変更したら true。
    private func decideNext() async -> Bool {
        let trailing = entriesAfterCurrent()

        if !upcoming.isEmpty {
            // 後ろの先頭 upcoming.count 個が upcoming と同じ並びなら、すでに確定済み
            if trailing.count >= upcoming.count,
               zip(trailing, upcoming).allSatisfy({ pair in matches(pair.0, song: pair.1.song) }) {
                return false
            }
            // 後続（古い並び・ステーションなど）を全部消して、upcoming 全体を積み直す。
            // 実機で、ステーションは消した後続を再生成する。自前の曲の「後ろ」に現れても upcoming より後なので問題ない。
            guard removeTrailingEntries() else { return false }
            let songs = upcoming.map(\.song)
            do {
                // VERIFY: queue.insert(_:position:) に曲の配列を渡せること、位置 .tail（MusicPlayer.Queue.EntryInsertionPosition）が存在する前提。
                //         型名 ApplicationMusicPlayer.Queue.Entry（本ファイル全体で使用）も要確認。コンパイルが通らなければ MusicPlayer.Queue.Entry に直す。
                try await player.queue.insert(songs, position: .tail)
                logger.log("queue", "UPCOMING SET (\(songs.count)): \(songs.map(\.title))")
                insertedOurs = songs.map(\.id)
                await waitUntilReflected(songs)
            } catch {
                logger.log("error", "UPCOMING insert failed: \(error)")
            }
            return true
        }

        // upcoming が空: 次 = ステーション
        var changed = false
        if let head = trailing.first, let firstOurs = insertedOurs.first, songID(of: head) == firstOurs {
            // upcoming は空なのに、自分で積んだ曲が後ろに残っている（削除された）。プレイヤーからも外す。
            logger.log("queue", "UPCOMING: clearing leftover ours from player (\(insertedOurs.count) songs)")
            insertedOurs = []
            if removeTrailingEntries() { changed = true }
        }
        if !entriesAfterCurrent().isEmpty {
            // ステーションのアイテム、またはステーションが供給したトラックが後ろに残っている
            logger.log("station", "NEXT = station (kept)")
            return changed
        }
        if mode == .station {
            // ステーション再生中の現在トラックが、後続を自分で供給するはず。別のステーションを重ねない。
            // VERIFY: 後続が一時的に空に見えるだけの場合を想定。本当に止まったら checkQueueExhausted が拾う。
            logger.log("station", "NEXT = station (current station is feeding; nothing to add)")
            return changed
        }
        guard let seed = songsToday.randomElement() else {
            logger.log("station", "NEXT: no songs today to seed a station")
            return changed
        }
        do {
            guard let station = try await fetchStation(for: seed) else {
                logger.log("error", "NEXT: no station for seed '\(seed.title)'")
                return changed
            }
            // 取得中に曲が追加された / 後続が増えたなら積まない（追加側の syncNext が処理する）
            guard upcoming.isEmpty, mode != .idle, entriesAfterCurrent().isEmpty else {
                logger.log("station", "NEXT: station insert cancelled (queue changed while fetching)")
                return changed
            }
            // VERIFY: Station（PlayableMusicItem）を queue.insert(_:position: .tail) で積めると仮定。
            //         失敗する場合は下のフォールバック（終了検知 → startStation）に任せる。
            try await player.queue.insert(station, position: .tail)
            stationSeedTitle = seed.title
            logger.log("station", "NEXT = station '\(station.name)' seed='\(seed.title)'")
            return true
        } catch {
            logger.log("error", "NEXT station insert failed: \(error) -> will rely on end detection fallback")
            return changed
        }
    }

    /// 現在エントリより後ろを全部消す。現在エントリが見つからなければ false。
    @discardableResult
    private func removeTrailingEntries() -> Bool {
        let all = Array(player.queue.entries)
        guard let current = player.queue.currentEntry,
              let idx = all.firstIndex(where: { $0.id == current.id }) else {
            logger.log("error", "removeTrailing: current entry not found in player.queue.entries (count=\(all.count))")
            return false
        }
        if idx + 1 < all.count {
            // VERIFY: entries は RangeReplaceableCollection で Int 添字、removeSubrange で後続を削除できると仮定。
            player.queue.entries.removeSubrange((idx + 1)..<all.count)
        }
        return true
    }

    /// 積んだ曲が entries に反映されるのを待つ（最大3秒）。
    /// 実機で、insert / キュー読み込みの直後は entries がすぐには変わらないことが分かったため。
    /// 反映を待ってから次の処理（enqueueMirror の後続）に進むので、古い状態を見て二重に積むことがなくなる。
    private func waitUntilReflected(_ songs: [Song]) async {
        let started = Date()
        while Date().timeIntervalSince(started) < 3.0 {
            let trailing = entriesAfterCurrent()
            if trailing.count >= songs.count,
               zip(trailing, songs).allSatisfy({ pair in matches(pair.0, song: pair.1) }) {
                logger.log("queue", "UPCOMING reflected in player after \(ms(since: started)) ms")
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        logger.log("error", "UPCOMING not reflected after 3000 ms: player after current = \(entriesAfterCurrent().map(\.title))")
    }

    private func entriesAfterCurrent() -> [ApplicationMusicPlayer.Queue.Entry] {
        let all = Array(player.queue.entries)
        guard let cur = player.queue.currentEntry,
              let idx = all.firstIndex(where: { $0.id == cur.id }) else { return [] }
        return Array(all.dropFirst(idx + 1))
    }

    private func logTrailing() {
        let titles = entriesAfterCurrent().prefix(8).map(\.title)
        logger.log("queue", "player after current: [\(titles.joined(separator: ", "))]")
    }

    func dumpPlayerQueue() {
        let all = Array(player.queue.entries)
        let curID = player.queue.currentEntry?.id
        let text = all.enumerated().map { i, e in
            "\(i)\(e.id == curID ? "*" : ""):\(e.title)"
        }.joined(separator: " | ")
        logger.log("queue", "player.queue.entries (\(all.count)): \(text)")
        logger.log("queue", "our state: now='\(nowPlaying?.song.title ?? "-")' upcoming=\(upcoming.map { $0.song.title })")
    }

    // MARK: - 再生操作

    func togglePlayPause() async {
        if player.state.playbackStatus == .playing {
            player.pause()
            logger.log("player", "pause() requested")
            return
        }
        do {
            if player.queue.currentEntry == nil || mode == .idle {
                guard let first = upcoming.first else {
                    await startStation(reason: "play pressed with empty queue")
                    return
                }
                // 先頭の1曲だけ読み込む。残りは、エントリ変更 → promote → syncNext が insert して反映を待つ。
                // （全曲をまとめて読み込むと entries への反映が遅れ、syncNext が不一致とみなして二重に積んでいた）
                insertedOurs = []
                player.queue = ApplicationMusicPlayer.Queue(for: [first.song])
                logger.log("queue", "loaded first song '\(first.song.title)' into player.queue (\(upcoming.count - 1) more via syncNext)")
            }
            try await player.play()
            logger.log("player", "play() requested")
        } catch {
            logger.log("error", "play failed: \(error)")
        }
    }

    func skipToNext() async {
        do {
            try await player.skipToNextEntry()
            logger.log("player", "skipToNextEntry() OK")
        } catch {
            logger.log("error", "skipToNextEntry failed: \(error)")
        }
    }

    // MARK: - フォールバック / ステーション開始

    /// フォールバック: 次を積めておらず、キューが尽きて止まってしまったときに再開する。
    private func checkQueueExhausted() {
        guard mode != .idle, !isRecovering, !isStartingStation else { return }
        let st = player.state.playbackStatus
        if st == .playing {
            hasPlayedCurrent = true
            if let dur = currentSong()?.duration, player.playbackTime >= dur - 2.0 { sawNearEndOfLast = true }
            return
        }
        // 実機ログで、キュー読み込み直後の一瞬 stopped のまま entry が変わり、ここで誤ってステーションを始めて
        // 1曲目を潰していた（"Queue was interrupted by another queue"）。一度再生されるまでは判定しない。
        guard hasPlayedCurrent else { return }
        // 後ろに次のエントリがあるなら iOS が進める。何も無いときだけ拾う。
        guard entriesAfterCurrent().isEmpty else { return }
        var reason: String?
        if st == .stopped {
            reason = "stopped"
        } else if player.queue.currentEntry == nil {
            reason = "currentEntry=nil"
        } else if sawNearEndOfLast {
            // 終了後に先頭へ戻って paused になる / 末尾で paused のまま、のどちらも拾う
            reason = "paused after reaching end of last song"
        }
        if let reason {
            hasPlayedCurrent = false
            sawNearEndOfLast = false
            Task { await recover(reason: "queue exhausted (\(reason), status=\(describe(st)))") }
        }
    }

    private func recover(reason: String) async {
        guard !isRecovering else { return }
        isRecovering = true
        defer { isRecovering = false }
        if let first = upcoming.first {
            logger.log("queue", "recover: \(reason) -> play upcoming.first '\(first.song.title)'")
            player.queue = ApplicationMusicPlayer.Queue(for: [first.song])
            do {
                try await player.play()
            } catch {
                logger.log("error", "recover play failed: \(error)")
            }
        } else {
            await startStation(reason: reason)
        }
    }

    func startStation(reason: String) async {
        guard !isStartingStation else { return }
        guard let seed = songsToday.randomElement() else {
            logger.log("station", "no songs today to seed a station (\(reason))")
            return
        }
        isStartingStation = true
        defer { isStartingStation = false }
        logger.log("station", "start requested: \(reason). seed='\(seed.title)' / \(seed.artistName)")
        do {
            guard let station = try await fetchStation(for: seed) else {
                logger.log("error", "station: no station for seed '\(seed.title)'")
                return
            }
            if let np = nowPlaying { played.append(np) }
            nowPlaying = nil
            insertedOurs = []
            stationSeedTitle = seed.title
            mode = .station
            player.queue = ApplicationMusicPlayer.Queue(for: [station])
            try await player.play()
            logger.log("station", "station playing: '\(station.name)'")
        } catch {
            logger.log("error", "startStation failed: \(error)")
        }
    }

    /// 曲 → ステーション。
    private func fetchStation(for song: Song) async throws -> Station? {
        // VERIFY: `Song.with([.station])` で Song.station が取れると仮定（PartialMusicAsyncProperty<Song>.station）。
        if let s = try? await song.with([.station]).station {
            return s
        }
        logger.log("station", "song.with([.station]) gave nil/failed. trying REST include=station")
        // フォールバック: Apple Music API を直接叩いて relationships.station を取り、Station を取得する。
        // VERIFY: /v1/catalog/{sf}/songs/{id}?include=station のレスポンス形。
        // VERIFY: currentCountryCode を String（非Optional）の async throws プロパティと仮定。
        let sf = try await MusicDataRequest.currentCountryCode
        guard let url = URL(string: "https://api.music.apple.com/v1/catalog/\(sf)/songs/\(song.id.rawValue)?include=station") else {
            return nil
        }
        let response = try await MusicDataRequest(urlRequest: URLRequest(url: url)).response()
        guard let root = try JSONSerialization.jsonObject(with: response.data) as? [String: Any],
              let data = (root["data"] as? [[String: Any]])?.first,
              let rel = data["relationships"] as? [String: Any],
              let st = rel["station"] as? [String: Any],
              let stationID = ((st["data"] as? [[String: Any]])?.first?["id"] as? String) else {
            return nil
        }
        let req = MusicCatalogResourceRequest<Station>(matching: \.id, equalTo: MusicItemID(stationID))
        return try await req.response().items.first
    }

    // MARK: - Now Playing / リモートコマンド（質問4）

    @ObservationIgnored private var remoteTokens: [(MPRemoteCommand, Any)] = []

    /// ApplicationMusicPlayer が Now Playing を公開しているか確認するためのログ。
    private func logNowPlayingInfo() {
        // VERIFY: ApplicationMusicPlayer は別プロセス(mediaplayerd 等)側で Now Playing を管理するため、
        //         自プロセスの MPNowPlayingInfoCenter.default().nowPlayingInfo は nil のままの可能性が高い。
        //         nil でも CarPlay / ロック画面に出ていれば問題なし（実機で目視確認）。
        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        let title = info?[MPMediaItemPropertyTitle] as? String
        logger.log("remote", "MPNowPlayingInfoCenter title=\(title ?? "nil") (nil is expected if MusicKit publishes it out-of-process)")
    }

    /// 手動ハンドラ。既定は無効。ApplicationMusicPlayer 任せで CarPlay/ロック画面の操作が効かない場合だけ有効にする。
    func setManualRemoteCommands(enabled: Bool) {
        let cc = MPRemoteCommandCenter.shared()
        for (cmd, token) in remoteTokens { cmd.removeTarget(token) }
        remoteTokens.removeAll()
        guard enabled else {
            logger.log("remote", "manual remote command handlers: OFF")
            return
        }
        func register(_ cmd: MPRemoteCommand, _ name: String, _ action: @escaping @MainActor () async -> Void) {
            cmd.isEnabled = true
            let token = cmd.addTarget { [weak self] _ in
                Task { @MainActor in
                    self?.logger.log("remote", "command received: \(name)")
                    await action()
                }
                return .success
            }
            remoteTokens.append((cmd, token))
        }
        register(cc.playCommand, "play") { [weak self] in try? await self?.player.play() }
        register(cc.pauseCommand, "pause") { [weak self] in self?.player.pause() }
        register(cc.togglePlayPauseCommand, "togglePlayPause") { [weak self] in await self?.togglePlayPause() }
        register(cc.nextTrackCommand, "next") { [weak self] in await self?.skipToNext() }
        logger.log("remote", "manual remote command handlers: ON")
    }

    // MARK: - ヘルパー

    private func songID(of entry: ApplicationMusicPlayer.Queue.Entry?) -> MusicItemID? {
        // VERIFY: Entry.item が MusicPlayer.Queue.Entry.Item? (.song(Song) / .musicVideo) だと仮定。
        //         ステーションが供給するトラックでは item が nil で transientItem 側に入る可能性がある。
        guard let item = entry?.item else { return nil }
        if case .song(let s) = item { return s.id }
        return nil
    }

    /// entry が指定の曲か。item が .song でなく曲IDが取れないときはタイトルで代用する。
    private func matches(_ entry: ApplicationMusicPlayer.Queue.Entry, id: MusicItemID, title: String) -> Bool {
        if let eid = songID(of: entry) { return eid == id }
        return entry.title == title
    }

    private func matches(_ entry: ApplicationMusicPlayer.Queue.Entry, song: Song) -> Bool {
        matches(entry, id: song.id, title: song.title)
    }

    private func currentSong() -> Song? {
        guard let item = player.queue.currentEntry?.item else { return nil }
        if case .song(let s) = item { return s }
        return nil
    }

    private func describe(_ s: MusicKit.MusicPlayer.PlaybackStatus?) -> String {
        guard let s else { return "nil" }
        switch s {
        case .stopped: return "stopped"
        case .playing: return "playing"
        case .paused: return "paused"
        case .interrupted: return "interrupted"
        case .seekingForward: return "seekingForward"
        case .seekingBackward: return "seekingBackward"
        @unknown default: return "unknown"
        }
    }

    private func ms(since: Date) -> Int { Int(Date().timeIntervalSince(since) * 1000) }

    /// ハートビート用の要約
    func summary() -> String {
        "mode=\(mode.rawValue) status=\(describe(status)) t=\(String(format: "%.1f", player.playbackTime)) entry='\(entryTitle)' upcoming=\(upcoming.count)"
    }
}
