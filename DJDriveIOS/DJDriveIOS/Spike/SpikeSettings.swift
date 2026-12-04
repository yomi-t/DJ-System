//
//  SpikeSettings.swift
//  UserDefaults に保存する設定。画面側は @AppStorage で同じキーを使う。
//

import Foundation

enum SpikeSettings {
    static let wsURLKey = "spike.wsURL"
    static let wsAutoConnectKey = "spike.wsAutoConnect"
    static let idleTimerDisabledKey = "spike.idleTimerDisabled"
    static let manualRemoteCommandsKey = "spike.manualRemoteCommands"

    static var wsURL: String {
        UserDefaults.standard.string(forKey: wsURLKey) ?? ""
    }
}
