//
//  LogView.swift
//  ログ表示・共有（Documents/spike-log.txt をそのまま共有シートへ）
//

import SwiftUI

struct LogView: View {
    @Environment(SpikeLogger.self) private var logger
    @State private var confirmClear = false

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(logger.lines.enumerated()), id: \.offset) { i, line in
                            Text(line)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(color(for: line))
                                .textSelection(.enabled)
                                .id(i)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: logger.lines.count) { _, n in
                    if n > 0 { proxy.scrollTo(n - 1, anchor: .bottom) }
                }
            }
            .navigationTitle("Log")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Clear", role: .destructive) { confirmClear = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: logger.fileURL)
                }
            }
            .confirmationDialog("ログ（ファイルも）を削除しますか？", isPresented: $confirmClear) {
                Button("削除", role: .destructive) { logger.clear() }
            }
        }
    }

    private func color(for line: String) -> Color {
        if line.contains("[error]") { return .red }
        if line.contains("[station]") { return .orange }
        if line.contains("[heartbeat]") { return .gray }
        if line.contains("[scene]") { return .blue }
        return .primary
    }
}
