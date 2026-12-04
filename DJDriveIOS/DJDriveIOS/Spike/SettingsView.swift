//
//  SettingsView.swift
//  認可状態 / WebSocket URL / 実験オプション
//

import SwiftUI
import MusicKit
import UIKit

struct SettingsView: View {
    @Environment(AuthModel.self) private var auth
    @Environment(WebSocketClient.self) private var socket
    @Environment(PlayerController.self) private var player

    @AppStorage(SpikeSettings.wsURLKey) private var wsURL = ""
    @AppStorage(SpikeSettings.wsAutoConnectKey) private var autoConnect = false
    @AppStorage(SpikeSettings.stationStrategyKey) private var strategyRaw = StationSwitchStrategy.insertAfterCurrent.rawValue
    @AppStorage(SpikeSettings.rebuildModeKey) private var rebuildRaw = RebuildMode.partial.rawValue
    @AppStorage(SpikeSettings.idleTimerDisabledKey) private var idleDisabled = false
    @AppStorage(SpikeSettings.manualRemoteCommandsKey) private var manualRemote = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Apple Music 認可") {
                    LabeledContent("MusicAuthorization", value: auth.describe(auth.status))
                    LabeledContent("canPlayCatalogContent", value: auth.canPlayCatalogContent.map { "\($0)" } ?? "?")
                    LabeledContent("canBecomeSubscriber", value: auth.canBecomeSubscriber.map { "\($0)" } ?? "?")
                    if let e = auth.subscriptionError { Text(e).font(.caption).foregroundStyle(.red) }
                    Button("認可を要求") { Task { await auth.request() } }
                    Button("サブスク状態を再取得") { Task { await auth.refreshSubscription() } }
                }

                Section("WebSocket") {
                    TextField("wss://<worker>.workers.dev/ws", text: $wsURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Toggle("起動時に自動接続", isOn: $autoConnect)
                    LabeledContent("状態", value: socket.state)
                    LabeledContent("受信数", value: "\(socket.receivedCount)")
                    Text("最後: \(socket.lastMessage)").font(.caption2).foregroundStyle(.secondary)
                    HStack {
                        Button("接続") { socket.connect() }
                        Spacer()
                        Button("切断", role: .destructive) { socket.disconnect() }
                    }
                    .buttonStyle(.borderless)
                }

                Section("実験オプション") {
                    Picker("ステーション→キュー切替", selection: $strategyRaw) {
                        ForEach(StationSwitchStrategy.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    Picker("並べ替え/削除の反映", selection: $rebuildRaw) {
                        ForEach(RebuildMode.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    Toggle("画面スリープを無効化（車載固定用）", isOn: $idleDisabled)
                        .onChange(of: idleDisabled) { _, v in
                            UIApplication.shared.isIdleTimerDisabled = v
                            SpikeLogger.shared.log("app", "isIdleTimerDisabled = \(v)")
                        }
                    Toggle("リモートコマンドを手動処理（通常はOFF）", isOn: $manualRemote)
                        .onChange(of: manualRemote) { _, v in player.setManualRemoteCommands(enabled: v) }
                    Text("ONにすると MPRemoteCommandCenter に play/pause/next を登録します。OFFのまま CarPlay/ロック画面の操作が効くかをまず確認してください。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
        }
    }
}
