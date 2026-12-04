//
//  SpikeLogger.swift
//  技術検証用のイベントログ。メモリ上の配列 + Documents/spike-log.txt への追記。
//  アプリが再起動・強制終了されてもファイルに残るので、ドライブ後に共有ボタンで取り出せる。
//

import Foundation
import Observation
import SwiftUI

@Observable
final class SpikeLogger {
    static let shared = SpikeLogger()

    /// 画面表示用（直近 maxLines 行のみ保持。ファイルには全て残る）
    private(set) var lines: [String] = []

    @ObservationIgnored let fileURL: URL
    @ObservationIgnored private let maxLines = 3000
    @ObservationIgnored private let fileQueue = DispatchQueue(label: "spike.logger.file")
    @ObservationIgnored private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        fileURL = docs.appendingPathComponent("spike-log.txt")
        // 前回起動分の末尾を読み込んで画面にも出す
        if let data = try? Data(contentsOf: fileURL),
           let text = String(data: data, encoding: .utf8) {
            lines = Array(text.split(separator: "\n", omittingEmptySubsequences: true).suffix(300).map(String.init))
        }
        log("app", "=== launch === (log file: \(fileURL.lastPathComponent))")
    }

    /// category 例: scene / player / entry / ws / queue / error / heartbeat / auth / remote / station
    func log(_ category: String, _ message: String) {
        let line = "\(formatter.string(from: Date())) [\(category)] \(message)"
        lines.append(line)
        if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
        print(line)
        let data = Data((line + "\n").utf8)
        let url = fileURL
        fileQueue.async {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }

    func clear() {
        lines.removeAll()
        let url = fileURL
        fileQueue.async { try? FileManager.default.removeItem(at: url) }
        log("app", "log cleared")
    }
}
