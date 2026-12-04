//
//  PlayerController.swift
//  技術検証の中心。自前キュー（真実の源）を ApplicationMusicPlayer のキューへミラーし、
//  キューが空になったらステーションへ、ステーション中に曲が追加されたら現在曲の終了後に切り替える。
//
//  ■ ステーション切り替えの方針（質問3）
//   ステーションのトラックは先が見えない（キューに全曲が並ばない）ため、「今の曲が終わった瞬間」を
//   自分で検知して差し替えるのは難しい。候補:
//    A) ステーション再生中に曲が追加されたら、player.queue.insert(_, position: .tail) で
//       現在エントリの直後に積む（ステーション先読み分は削除）。OS 側が曲間を処理するので
//       途切れ・切断が最小のはず。→ 既定。
//    B) 再生位置(playbackTime)と曲長を 0.25 秒間隔でポーリングし、残り約 0.5 秒で queue を差し替え。
//       アプリが動いていることが前提で精度は ±0.5 秒程度。曲長が取れなければ「次の曲が始まった瞬間」に差し替え。
//    C) 現在エントリが変わった瞬間に差し替え（B のフォールバック。次曲の頭が数百 ms 流れる）。
//   どれで切り替わったか、予測終了時刻とのズレ（秒）を [station] ログに出す。
//
//  ■ キューが空になったときのステーション開始
//   「最後の曲が終わった」ことをアプリで検知してから始める方式は、
//    - 終了時に MusicKit がキュー先頭に戻って paused になる等、状態が読みにくい
//    - 再生が止まるとバックグラウンドのアプリはすぐサスペンドされ、検知処理自体が動かない
//   ため不安定だった。そこで「自前キューの最後の曲が始まった時点で、プレイヤーのキュー末尾に
//   ステーションを先に積んでおく」方式にした（曲間の切り替えは OS が行うのでアプリが止まっていても続く）。
//   曲の追加・並べ替え・削除で後続を積み直すときは、ステーションも一度外し、自前キューが空なら再度末尾に積む。
//   旧来の「終了検知 → startStation」はフォールバックとして残している。
//
//  ■ 状態の対応関係
//   upcoming  : まだ再生していない自前キュー（真実の源）。ここと「プレイヤーの現在エントリより後ろ」を一致させる
//   nowPlaying: 自前キュー由来で再生中の曲（ステーション再生中は nil）
//   played    : 再生済み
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
    private(set) var pendingStationSwitch = false

    // ApplicationMusicPlayer は Sendable ではないため、MainActor から play() などの async メソッドを呼ぶと
    // Swift 6 ではデータ競合エラーになる。参照は不変の共有インスタンスで、本クラス(MainActor)からしか触らないので検査を外す。
    @ObservationIgnored nonisolated(unsafe) private let player = ApplicationMusicPlayer.shared
    @ObservationIgnored private let logger: SpikeLogger

    /// 当日に追加された全曲（ステーションの種選び用。メモリのみ）
    @ObservationIgnored private var songsToday: [Song] = []

    @ObservationIgnored private var lastEntryID: String?
    @ObservationIgnored private var lastStatus: MusicKit.MusicPlayer.PlaybackStatus?
    @ObservationIgnored private var suppressAdvance = false
    @ObservationIgnored private var isStartingStation = false
    /// プレイヤーのキュー末尾にステーションを積んである（自前キューの曲はもう無い）
    @ObservationIgnored private var stationAppended = false
    @ObservationIgnored private var isAppendingStation = false
    /// 最後の曲の末尾付近まで再生したのを見た（フォールバックの終了検知用）
    @ObservationIgnored private var sawNearEndOfLast = false
    /// 現在の自前曲が一度でも playing になったか（読み込み直後の stopped を「終了」と誤判定しないため）
    @ObservationIgnored private var hasPlayedCurrent = false
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var mirrorChain: Task<Void, Never>?

    // ステーション切り替えの精度計測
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
        checkQueueExhausted()
        checkNearEndSwitch()
    }

    private func handleEntryChange(_ entry: ApplicationMusicPlayer.Queue.Entry?, source: String) {
        logger.log("entry", "current -> '\(entry?.title ?? "nil")' songID=\(songID(of: entry)?.rawValue ?? "?") mode=\(mode.rawValue) via \(source)")
        logNowPlayingInfo()
        guard let entry, !suppressAdvance else { return }

        switch mode {
        case .idle:
            break
        case .queue:
            if upcoming.isEmpty, !isOurs(entry) {
                // 自前キューの曲が尽きて、ステーションのトラックが始まった。
                //  - 先積みしたステーション（stationAppended）
                //  - 以前のステーションがキュー末尾で曲を供給し続けている（実機ログで確認: 後続を消しても再生成される）
                if let np = nowPlaying { played.append(np) }
                nowPlaying = nil
                let how = stationAppended ? "pre-appended" : "previous station still feeding"
                stationAppended = false
                mode = .station
                logger.log("station", "STATION STARTED (\(how)) with '\(entry.title)' seed='\(stationSeedTitle ?? "?")'")
                return
            }
            advanceOurQueue(to: entry)
        case .station:
            if pendingStationSwitch, let first = upcoming.first, songID(of: entry) == first.song.id {
                // 案A が効いた: ステーション曲の直後に自前の曲が始まった
                finishStationSwitch(via: "insertAfterCurrent (entry changed to our song)")
                advanceOurQueue(to: entry)
                Task {
                    self.enqueueMirror("post-station rebuild") {
                        await self.rebuildUpcomingInPlayer()
                    }
                }
            } else if pendingStationSwitch {
                // 自前の曲ではないエントリが始まった = 案A は効かなかった（ステーションの次曲が始まってしまった）
                let note = SpikeSettings.stationStrategy == .insertAfterCurrent
                    ? "switch MISSED (insert had no effect)" : "duration unknown or late; switching on entry change (next track head may leak)"
                logger.log("station", "\(note): station advanced to '\(entry.title)'. replacing queue now")
                Task { await self.replaceQueueWithUpcomingAndPlay(reason: "fallback after missed insert") }
            } else {
                logger.log("station", "station track: '\(entry.title)' (\(entry.subtitle ?? ""))")
            }
        }
    }

    /// プレイヤーの現在エントリに合わせて自前キューの先頭を進める。
    private func advanceOurQueue(to entry: ApplicationMusicPlayer.Queue.Entry) {
        guard let id = songID(of: entry) else {
            // VERIFY: entry.item が .song でない（nil 等）場合、曲IDで突き合わせできない。タイトルで代用する。
            if let first = upcoming.first, first.song.title == entry.title {
                promote(at: 0)
            } else {
                logger.log("queue", "advance: entry has no song id and title doesn't match upcoming.first")
            }
            return
        }
        if let first = upcoming.first, first.song.id == id {
            promote(at: 0)
        } else if let np = nowPlaying, np.song.id == id {
            // 同じ曲のまま（entry ID だけ変わった）
        } else if let idx = upcoming.firstIndex(where: { $0.song.id == id }) {
            logger.log("queue", "advance: player skipped \(idx) of our items (desync?) -> promoting index \(idx)")
            promote(at: idx)
        } else {
            logger.log("queue", "advance: DESYNC. player current songID \(id.rawValue) not in our upcoming")
        }
    }

    private func promote(at index: Int) {
        if let np = nowPlaying { played.append(np) }
        for skipped in upcoming[..<index] { played.append(skipped) }
        nowPlaying = upcoming[index]
        upcoming.removeSubrange(0...index)
        mode = .queue
        sawNearEndOfLast = false
        hasPlayedCurrent = false
        logger.log("queue", "now playing (ours): '\(nowPlaying!.song.title)' added by \(nowPlaying!.addedBy); upcoming=\(upcoming.count)")
        if upcoming.isEmpty {
            enqueueMirror("append station after last song") { await self.appendStationIfNeeded() }
        }
    }

    private func entriesAfterCurrent() -> [ApplicationMusicPlayer.Queue.Entry] {
        let all = Array(player.queue.entries)
        guard let cur = player.queue.currentEntry,
              let idx = all.firstIndex(where: { $0.id == cur.id }) else { return [] }
        return Array(all.dropFirst(idx + 1))
    }

    /// entry が自前キュー（再生中 or これから）の曲かどうか
    private func isOurs(_ entry: ApplicationMusicPlayer.Queue.Entry) -> Bool {
        guard let id = songID(of: entry) else {
            // ステーション供給トラックは item が取れない可能性がある。タイトルで代用。
            return nowPlaying?.song.title == entry.title || upcoming.contains { $0.song.title == entry.title }
        }
        return nowPlaying?.song.id == id || upcoming.contains { $0.song.id == id }
    }

    /// 自前キューが空のとき、プレイヤーのキュー末尾にステーションを積む。
    private func appendStationIfNeeded() async {
        guard mode == .queue, upcoming.isEmpty, !stationAppended, !isAppendingStation else { return }
        guard let seed = songsToday.randomElement() else {
            logger.log("station", "append: no songs today to seed a station")
            return
        }
        isAppendingStation = true
        defer { isAppendingStation = false }
        do {
            guard let station = try await fetchStation(for: seed) else {
                logger.log("error", "append: no station for seed '\(seed.title)'")
                return
            }
            // 取得中に曲が追加されていたら積まない
            guard mode == .queue, upcoming.isEmpty else {
                logger.log("station", "append: cancelled (queue changed while fetching)")
                return
            }
            // 以前のステーションが末尾で曲を供給し続けているなら、新しく積まない（積むとその後ろに並ぶだけ）
            let trailing = entriesAfterCurrent()
            if !trailing.isEmpty, !trailing.contains(where: isOurs) {
                stationAppended = true
                logger.log("station", "append: skipped. previous station still feeding (\(trailing.map(\.title)))")
                return
            }
            // VERIFY: Station（PlayableMusicItem）を queue.insert(_:position: .tail) で積めると仮定。
            //         失敗する場合は下のフォールバック（終了検知 → startStation）に任せる。
            try await player.queue.insert(station, position: .tail)
            stationAppended = true
            stationSeedTitle = seed.title
            logger.log("station", "appended station '\(station.name)' (seed='\(seed.title)') to player queue tail")
        } catch {
            logger.log("error", "append station failed: \(error) -> will rely on end detection fallback")
        }
    }

    // MARK: - 追加 / 並べ替え / 削除

    func add(_ song: Song, addedBy: String) {
        let item = QueueItem(song: song, addedBy: addedBy)
        upcoming.append(item)
        songsToday.append(song)
        logger.log("queue", "add '\(song.title)' by \(addedBy) (mode=\(mode.rawValue), upcoming=\(upcoming.count))")

        switch mode {
        case .idle:
            break // 再生開始時にまとめてプレイヤーへ積む
        case .queue where stationAppended || entriesAfterCurrent().contains(where: { !isOurs($0) }):
            // 末尾にステーション（またはそのトラック）があるので、tail に積むとその後ろになってしまう。積み直す。
            enqueueMirror("rebuild (remove appended station) for '\(song.title)'") { await self.rebuildUpcomingInPlayer() }
        case .queue:
            // VERIFY: queue.insert(_:position:) と位置 .tail / .afterCurrentEntry（MusicPlayer.Queue.EntryInsertionPosition）が存在する前提。
            //         型名 ApplicationMusicPlayer.Queue.Entry（本ファイル全体で使用）も要確認。コンパイルが通らなければ MusicPlayer.Queue.Entry に直す。
            enqueueMirror("insert tail '\(song.title)'") {
                do {
                    try await self.player.queue.insert(song, position: .tail)
                    self.logger.log("queue", "player.queue.insert(.tail) OK")
                } catch {
                    self.logger.log("error", "player.queue.insert(.tail) failed: \(error)")
                }
                await self.verifyMirror()
            }
        case .station:
            scheduleStationSwitch()
        }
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
        enqueueMirror("rebuild after reorder") { await self.rebuildUpcomingInPlayer() }
    }

    func delete(at offsets: IndexSet) {
        let names = offsets.map { upcoming[$0].song.title }
        upcoming.remove(atOffsets: offsets)
        logger.log("queue", "delete \(names)")
        enqueueMirror("rebuild after delete") { await self.rebuildUpcomingInPlayer() }
    }

    /// プレイヤーへの変更は順番に1つずつ実行する（並べ替え連打で競合しないように）。
    private func enqueueMirror(_ label: String, _ work: @escaping @MainActor () async -> Void) {
        let prev = mirrorChain
        mirrorChain = Task {
            await prev?.value
            await work()
        }
    }

    /// 「現在エントリより後ろ」を自前の upcoming と一致させる。
    private func rebuildUpcomingInPlayer() async {
        guard mode != .idle else { return }
        // 後続を消して積み直すので、末尾のステーションも消える
        stationAppended = false
        defer {
            if mode == .queue, upcoming.isEmpty {
                enqueueMirror("re-append station after rebuild") { await self.appendStationIfNeeded() }
            }
        }
        let songs = upcoming.map(\.song)
        let started = Date()
        switch SpikeSettings.rebuildMode {
        case .partial:
            let all = Array(player.queue.entries)
            guard let current = player.queue.currentEntry,
                  let idx = all.firstIndex(where: { $0.id == current.id }) else {
                logger.log("error", "rebuild(partial): current entry not found in player.queue.entries (count=\(all.count))")
                return
            }
            if idx + 1 < all.count {
                // VERIFY: entries は RangeReplaceableCollection で Int 添字、removeSubrange で後続を削除できると仮定。
                //         動かない/反映されない場合は設定で「全再構築」を使う。
                player.queue.entries.removeSubrange((idx + 1)..<all.count)
            }
            do {
                if !songs.isEmpty {
                    try await player.queue.insert(songs, position: .tail)
                }
                logger.log("queue", "rebuild(partial) OK: removed \(max(0, all.count - idx - 1)), inserted \(songs.count) in \(ms(since: started)) ms")
            } catch {
                logger.log("error", "rebuild(partial) insert failed: \(error)")
            }
        case .full:
            guard let cur = currentSong() else {
                logger.log("error", "rebuild(full): current song unknown")
                return
            }
            let position = player.playbackTime
            let wasPlaying = player.state.playbackStatus == .playing
            suppressAdvance = true
            defer { suppressAdvance = false }
            player.queue = ApplicationMusicPlayer.Queue(for: [cur] + songs, startingAt: cur)
            do {
                try await player.prepareToPlay()
                player.playbackTime = position  // VERIFY: prepareToPlay 後に playbackTime を設定して seek できるか
                if wasPlaying { try await player.play() }
                logger.log("queue", "rebuild(full) OK: restored to \(String(format: "%.1f", position))s in \(ms(since: started)) ms")
            } catch {
                logger.log("error", "rebuild(full) failed: \(error)")
            }
        }
        await verifyMirror()
    }

    /// プレイヤーの「現在エントリより後ろ」と upcoming のタイトル列を比較してログに出す。
    private func verifyMirror() async {
        try? await Task.sleep(for: .milliseconds(400))
        guard mode == .queue || (mode == .station && pendingStationSwitch) else { return }
        let all = Array(player.queue.entries)
        let currentIdx = player.queue.currentEntry.flatMap { cur in all.firstIndex(where: { $0.id == cur.id }) } ?? -1
        let actual = all.dropFirst(currentIdx + 1).map(\.title)
        let expected = upcoming.map { $0.song.title }
        // 自前キューの後ろにステーションのトラックが続くのは正常（ステーションは消しても再生成される）
        if actual.prefix(expected.count).elementsEqual(expected) {
            let tail = actual.count - expected.count
            logger.log("queue", "MIRROR OK (\(expected.count) upcoming\(tail > 0 ? " + \(tail) station entries" : ""))")
        } else {
            logger.log("queue", "MIRROR MISMATCH expected=\(expected) actual=\(Array(actual))")
        }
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
                if upcoming.isEmpty {
                    await startStation(reason: "play pressed with empty queue")
                    return
                }
                suppressAdvance = false
                player.queue = ApplicationMusicPlayer.Queue(for: upcoming.map(\.song))
                mode = .queue
                logger.log("queue", "loaded \(upcoming.count) songs into player.queue")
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

    // MARK: - ステーション

    /// フォールバック: ステーションを先に積めなかった場合に、キュー終了を検知してステーションを始める。
    private func checkQueueExhausted() {
        guard mode == .queue, upcoming.isEmpty, nowPlaying != nil, !stationAppended, !isStartingStation else { return }
        let st = player.state.playbackStatus
        if st == .playing {
            hasPlayedCurrent = true
            if let dur = currentSong()?.duration, player.playbackTime >= dur - 2.0 { sawNearEndOfLast = true }
            return
        }
        // 実機ログで、キュー読み込み直後の一瞬 stopped のまま entry が変わり、ここで誤ってステーションを始めて
        // 1曲目を潰していた（"Queue was interrupted by another queue"）。一度再生されるまでは判定しない。
        guard hasPlayedCurrent else { return }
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
            sawNearEndOfLast = false
            Task { await startStation(reason: "queue exhausted (\(reason), status=\(describe(st)))") }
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
            stationAppended = false
            pendingStationSwitch = false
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

    private func scheduleStationSwitch() {
        guard !pendingStationSwitch else {
            // 既に切り替え予約済み。案A なら後続の曲も積み直す。
            if SpikeSettings.stationStrategy == .insertAfterCurrent {
                enqueueMirror("station: rebuild with more songs") { await self.rebuildUpcomingInPlayer() }
            }
            return
        }
        pendingStationSwitch = true
        switchRequestedAt = Date()
        if let dur = currentSong()?.duration {
            let remaining = max(0, dur - player.playbackTime)
            predictedStationEnd = Date().addingTimeInterval(remaining)
            logger.log("station", "switch scheduled: current track remaining ~\(String(format: "%.1f", remaining))s strategy=\(SpikeSettings.stationStrategy.rawValue)")
        } else {
            predictedStationEnd = nil
            logger.log("station", "switch scheduled: duration unknown (entry.item not a song?) strategy=\(SpikeSettings.stationStrategy.rawValue)")
        }
        if SpikeSettings.stationStrategy == .insertAfterCurrent {
            enqueueMirror("station: insert after current") { await self.rebuildUpcomingInPlayer() }
        }
        // replaceNearEnd の場合は checkNearEndSwitch() が監視する
    }

    private func checkNearEndSwitch() {
        guard mode == .station, pendingStationSwitch, SpikeSettings.stationStrategy == .replaceNearEnd else { return }
        guard let dur = currentSong()?.duration else { return } // 不明なら entry 変更時のフォールバックに任せる
        if player.playbackTime >= dur - 0.5 {
            Task { await self.replaceQueueWithUpcomingAndPlay(reason: "near end of station track") }
        }
    }

    @ObservationIgnored private var isReplacing = false
    private func replaceQueueWithUpcomingAndPlay(reason: String) async {
        guard !isReplacing, !upcoming.isEmpty else { return }
        isReplacing = true
        defer { isReplacing = false }
        let songs = upcoming.map(\.song)
        player.queue = ApplicationMusicPlayer.Queue(for: songs)
        do {
            try await player.play()
            // entry 変更の監視側が先に切り替え完了を記録している場合があるので二重に記録しない
            if pendingStationSwitch { finishStationSwitch(via: "replaceQueue (\(reason))") }
            observe("replace") // nowPlaying を進める
        } catch {
            logger.log("error", "replaceQueue failed: \(error)")
        }
    }

    private func finishStationSwitch(via: String) {
        let now = Date()
        var msg = "SWITCH DONE via \(via)."
        if let predicted = predictedStationEnd {
            msg += " actual - predictedEnd = \(String(format: "%+.2f", now.timeIntervalSince(predicted)))s"
        }
        if let req = switchRequestedAt {
            msg += " (request->switch \(String(format: "%.1f", now.timeIntervalSince(req)))s)"
        }
        logger.log("station", msg)
        pendingStationSwitch = false
        switchRequestedAt = nil
        predictedStationEnd = nil
        stationSeedTitle = nil
        mode = .queue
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
