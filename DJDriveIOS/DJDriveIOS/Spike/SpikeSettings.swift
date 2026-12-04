//
//  SpikeSettings.swift
//  UserDefaults に保存する設定。画面側は @AppStorage で同じキーを使う。
//

import Foundation

enum SpikeSettings {
    static let wsURLKey = "spike.wsURL"
    static let wsAutoConnectKey = "spike.wsAutoConnect"
    static let stationStrategyKey = "spike.stationStrategy"
    static let rebuildModeKey = "spike.rebuildMode"
    static let idleTimerDisabledKey = "spike.idleTimerDisabled"
    static let manualRemoteCommandsKey = "spike.manualRemoteCommands"

    static var wsURL: String {
        UserDefaults.standard.string(forKey: wsURLKey) ?? ""
    }

    static var stationStrategy: StationSwitchStrategy {
        StationSwitchStrategy(rawValue: UserDefaults.standard.string(forKey: stationStrategyKey) ?? "") ?? .insertAfterCurrent
    }

    static var rebuildMode: RebuildMode {
        RebuildMode(rawValue: UserDefaults.standard.string(forKey: rebuildModeKey) ?? "") ?? .partial
    }
}

/// ステーション再生中に曲が追加されたとき、どう切り替えるか。
enum StationSwitchStrategy: String, CaseIterable, Identifiable {
    /// 案A: 追加された曲をプレイヤーキューの「現在のエントリの直後」に挿入し、ステーションの先読み分は削除する。
    /// 今の曲は最後まで流れ、次に自分たちの曲が来るはず（本命）。
    case insertAfterCurrent
    /// 案B: 何もせず再生位置を監視し、現在曲の残りが ~0.5 秒になったらキューを丸ごと差し替えて再生する。
    /// 案A が効かない場合の保険。曲長が取れない場合は「次のステーション曲が始まった瞬間」に差し替える（頭が少し流れる）。
    case replaceNearEnd

    var id: String { rawValue }
    var label: String {
        switch self {
        case .insertAfterCurrent: return "A: 現在曲の直後に挿入"
        case .replaceNearEnd: return "B: 曲末尾で差し替え"
        }
    }
}

/// 並べ替え・削除のとき、プレイヤーキューの「これから再生する分」をどう作り直すか。
enum RebuildMode: String, CaseIterable, Identifiable {
    /// 現在曲より後ろのエントリだけ削除 → 自前キューの残りを末尾に再挿入（再生は途切れないはず）
    case partial
    /// キュー全体を作り直して、現在曲の再生位置まで seek（保険。一瞬途切れる可能性あり）
    case full

    var id: String { rawValue }
    var label: String {
        switch self {
        case .partial: return "部分: 後続エントリのみ入れ替え"
        case .full: return "全再構築: キューを作り直し"
        }
    }
}
