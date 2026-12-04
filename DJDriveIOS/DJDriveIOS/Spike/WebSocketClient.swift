//
//  WebSocketClient.swift
//  URLSessionWebSocketTask を使った WebSocket クライアント。
//  - URL は UserDefaults（設定画面）から読む
//  - 切断されたら指数バックオフで自動再接続（1,2,4,...最大30秒）
//  - 20 秒ごとに ping
//  - 接続済み判定は「最初のメッセージ受信（サーバーが hello を送る）」または ping の成功
//    （URLSessionWebSocketDelegate を使わずに済ませるための簡略化）
//
//  バックグラウンドでの挙動メモ:
//   UIBackgroundModes=audio で再生中はプロセスが生きているので、ソケットも受信ループも動き続けるはず。
//   これが「質問2」の検証対象。一時停止して長時間経つとアプリがサスペンドされ、ソケットも落ちる可能性が高い。
//   （その場合はサーバー側 DO では接続が切れたことしか分からない。再接続時のログで切れた時間が分かる）
//

import Foundation
import Observation

@MainActor
@Observable
final class WebSocketClient {
    private(set) var state: String = "disconnected"
    private(set) var lastMessage: String = "-"
    private(set) var receivedCount = 0

    /// (songId, addedBy) を受け取ったときに呼ぶ。PlayerController 側で設定する。
    @ObservationIgnored var onAdd: ((String, String) async -> Void)?

    @ObservationIgnored private let logger: SpikeLogger
    @ObservationIgnored private let session = URLSession(configuration: .default)
    @ObservationIgnored private var task: URLSessionWebSocketTask?
    @ObservationIgnored private var generation = 0          // 古いタスクのコールバックを無視するための世代番号
    @ObservationIgnored private var shouldRun = false
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var connectedOnce = false
    @ObservationIgnored private var pingTask: Task<Void, Never>?
    @ObservationIgnored private var receiveTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?

    init(logger: SpikeLogger) {
        self.logger = logger
    }

    func connect() {
        shouldRun = true
        attempt = 0
        reconnectTask?.cancel()
        open()
    }

    func disconnect() {
        shouldRun = false
        reconnectTask?.cancel()
        teardown(reason: "user disconnect")
        state = "disconnected"
        logger.log("ws", "disconnected by user")
    }

    private func open() {
        teardown(reason: "reopen")
        guard let url = URL(string: SpikeSettings.wsURL.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme, scheme == "ws" || scheme == "wss" else {
            state = "invalid URL"
            logger.log("error", "ws: invalid URL '\(SpikeSettings.wsURL)'")
            shouldRun = false
            return
        }
        generation += 1
        let gen = generation
        connectedOnce = false
        state = "connecting"
        logger.log("ws", "connecting #\(attempt) \(url.absoluteString)")
        let t = session.webSocketTask(with: url)
        task = t
        t.resume()
        receiveTask = Task { [weak self] in await self?.receiveLoop(t, gen) }
        pingTask = Task { [weak self] in await self?.pingLoop(t, gen) }
    }

    private func teardown(reason: String) {
        pingTask?.cancel()
        receiveTask?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    private func markConnected(_ gen: Int) {
        guard gen == generation, !connectedOnce else { return }
        connectedOnce = true
        attempt = 0
        state = "connected"
        logger.log("ws", "connected")
    }

    private func receiveLoop(_ t: URLSessionWebSocketTask, _ gen: Int) async {
        while !Task.isCancelled, gen == generation {
            do {
                let message = try await t.receive()
                markConnected(gen)
                switch message {
                case .string(let s): await handle(text: s)
                case .data(let d): logger.log("ws", "binary message \(d.count) bytes (ignored)")
                @unknown default: break
                }
            } catch {
                guard gen == generation else { return }
                logger.log("ws", "receive error / disconnected: \(error.localizedDescription)")
                scheduleReconnect()
                return
            }
        }
    }

    /// 20 秒ごとに WebSocket ping フレームを送る。
    /// 注意: アプリがサスペンドされるとこの Task は止まる。ログの時刻の飛びがそのままデータになる。
    private func pingLoop(_ t: URLSessionWebSocketTask, _ gen: Int) async {
        while !Task.isCancelled, gen == generation {
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, gen == generation else { return }
            do {
                try await sendPing(t)
                markConnected(gen)
                logger.log("ws", "ping ok")
            } catch {
                guard gen == generation else { return }
                logger.log("ws", "ping failed: \(error.localizedDescription)")
                scheduleReconnect()
                return
            }
        }
    }

    private func sendPing(_ t: URLSessionWebSocketTask) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            t.sendPing { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    private func scheduleReconnect() {
        guard shouldRun else { return }
        generation += 1                       // 現在のタスクのループを無効化
        teardown(reason: "reconnect")
        attempt += 1
        let delay = min(30, 1 << min(attempt - 1, 5))   // 1,2,4,8,16,30
        state = "reconnecting in \(delay)s"
        logger.log("ws", "reconnect in \(delay)s (attempt \(attempt))")
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.shouldRun else { return }
            self.open()
        }
    }

    private func handle(text: String) async {
        receivedCount += 1
        lastMessage = text
        logger.log("ws", "recv: \(text)")
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            logger.log("error", "ws: unparsable message")
            return
        }
        switch type {
        case "add":
            guard let songId = obj["songId"] as? String else {
                logger.log("error", "ws: add without songId")
                return
            }
            let addedBy = (obj["addedBy"] as? String) ?? "guest"
            await onAdd?(songId, addedBy)
        case "hello", "pong":
            break
        default:
            logger.log("ws", "unknown type '\(type)'")
        }
    }
}
