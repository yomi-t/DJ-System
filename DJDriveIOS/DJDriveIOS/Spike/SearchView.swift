//
//  SearchView.swift
//  Apple Music カタログ検索（ストアフロントは自動）と、曲ID直接追加。
//

import SwiftUI
import MusicKit

struct SearchView: View {
    @Environment(PlayerController.self) private var player
    @Environment(SpikeLogger.self) private var logger
    @State private var term = ""
    @State private var results: [Song] = []
    @State private var searching = false
    @State private var songIDText = ""

    var body: some View {
        NavigationStack {
            List {
                Section("曲IDで追加（WebSocket 経由の add と同じ処理）") {
                    HStack {
                        TextField("Apple Music の曲ID", text: $songIDText)
                            .keyboardType(.numberPad)
                        Button("追加") {
                            let id = songIDText.trimmingCharacters(in: .whitespaces)
                            guard !id.isEmpty else { return }
                            Task { await player.add(songID: id, addedBy: "host-id") }
                        }
                    }
                }
                Section("検索結果") {
                    ForEach(results) { song in
                        Button {
                            player.add(song, addedBy: "host")
                        } label: {
                            HStack {
                                if let art = song.artwork { ArtworkImage(art, width: 40).cornerRadius(4) }
                                VStack(alignment: .leading) {
                                    Text(song.title)
                                    Text("\(song.artistName)  (id: \(song.id.rawValue))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "plus.circle")
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Search")
            .searchable(text: $term, prompt: "曲名・アーティスト")
            .onSubmit(of: .search) { Task { await search() } }
            .overlay { if searching { ProgressView() } }
        }
    }

    private func search() async {
        let t = term.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        searching = true
        defer { searching = false }
        do {
            var request = MusicCatalogSearchRequest(term: t, types: [Song.self])
            request.limit = 25
            let response = try await request.response()
            results = Array(response.songs)
            logger.log("search", "'\(t)' -> \(results.count) songs")
        } catch {
            logger.log("error", "search '\(t)' failed: \(error)")
        }
    }
}
