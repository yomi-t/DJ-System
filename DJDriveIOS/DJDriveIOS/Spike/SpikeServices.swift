//
//  SpikeServices.swift
//  ロガー・認可・プレイヤー・WebSocket をまとめて保持し、配線する。ハートビートもここ。
//

import Foundation
import SwiftUI
import UIKit

@MainActor
final class SpikeServices: ObservableObject {
    let logger = SpikeLogger.shared
    let auth: AuthModel
    let player: PlayerController
    let socket: WebSocketClient

    private var heartbeatTimer: Timer?
    private var lastHeartbeat = Date()

    init() {
        auth = AuthModel(logger: logger)
        player = PlayerController(logger: logger)
        socket = WebSocketClient(logger: logger)

        socket.onAdd = { [player] songId, addedBy in
            await player.add(songID: songId, addedBy: addedBy)
        }

        UIApplication.shared.isIdleTimerDisabled = UserDefaults.standard.bool(forKey: SpikeSettings.idleTimerDisabledKey)
        player.setManualRemoteCommands(enabled: UserDefaults.standard.bool(forKey: SpikeSettings.manualRemoteCommandsKey))
        startHeartbeat()
    }

    func start() async {
        await auth.start()
        if UserDefaults.standard.bool(forKey: SpikeSettings.wsAutoConnectKey), !SpikeSettings.wsURL.isEmpty {
            socket.connect()
        }
    }

    /// 60 秒ごとに「プロセスが生きている」ことを示す行を出す。
    /// 注意: アプリがサスペンドされると Timer も止まる。ログ上でこの行の間隔が空いた場合、
    /// その空白自体が「その間アプリは動いていなかった」というデータになる（gap が 90 秒超だと警告を付ける）。
    private func startHeartbeat() {
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let now = Date()
                let gap = now.timeIntervalSince(self.lastHeartbeat)
                self.lastHeartbeat = now
                let warn = gap > 90 ? " **GAP (timer was paused?)**" : ""
                self.logger.log("heartbeat", "gap=\(Int(gap))s\(warn) app=\(UIApplication.shared.applicationState.rawValue) ws=\(self.socket.state) \(self.player.summary())")
            }
        }
    }
}
