//
//  QueueView.swift
//  再生中表示・操作ボタン・キュー一覧（並べ替え / 削除）
//

import SwiftUI
import MusicKit

struct QueueView: View {
    @Environment(PlayerController.self) private var player
    @Environment(WebSocketClient.self) private var socket

    var body: some View {
        NavigationStack {
            List {
                Section("Now Playing") {
                    HStack(spacing: 12) {
                        if let art = player.entryArtwork {
                            ArtworkImage(art, width: 56)
                                .cornerRadius(6)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(player.entryTitle).font(.headline)
                            Text(player.entrySubtitle).font(.subheadline).foregroundStyle(.secondary)
                            Text(modeText).font(.caption).foregroundStyle(player.mode == .station ? .orange : .secondary)
                        }
                    }
                    HStack(spacing: 24) {
                        Button { Task { await player.togglePlayPause() } } label: {
                            Image(systemName: player.status == .playing ? "pause.fill" : "play.fill")
                        }
                        Button { Task { await player.skipToNext() } } label: {
                            Image(systemName: "forward.fill")
                        }
                        Spacer()
                        Text("ws: \(socket.state)").font(.caption2)
                    }
                    .font(.title2)
                    .buttonStyle(.borderless)
                    Button("今すぐステーション開始（テスト）") { Task { await player.startStation(reason: "manual button") } }
                        .font(.footnote)
                    Button("プレイヤーキューをログに出力") { player.dumpPlayerQueue() }
                        .font(.footnote)
                }

                Section("Upcoming（長押しで並べ替え / スワイプで削除）") {
                    if player.upcoming.isEmpty {
                        Text("空").foregroundStyle(.secondary)
                    }
                    ForEach(player.upcoming) { item in
                        VStack(alignment: .leading) {
                            Text(item.song.title)
                            Text("\(item.song.artistName) / by \(item.addedBy)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .onMove { player.move(from: $0, to: $1) }
                    .onDelete { player.delete(at: $0) }
                }
            }
            .navigationTitle("Queue")
            .toolbar { EditButton() }
        }
    }

    private var modeText: String {
        switch player.mode {
        case .idle: return "idle"
        case .queue: return "queue（status: \(player.status)）"
        case .station:
            let seed = player.stationSeedTitle.map { "「\($0)」" } ?? ""
            return "STATION MODE \(seed)\(player.pendingStationSwitch ? " / 切り替え予約済み" : "")"
        }
    }
}
