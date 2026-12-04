//
//  DJDriveIOSApp.swift
//  DJDriveIOS
//
//  Created by TAIGA ITO on 2026/12/04.
//

import SwiftUI

@main
struct DJDriveIOSApp: App {
    @StateObject private var services = SpikeServices()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(services.logger)
                .environmentObject(services.auth)
                .environmentObject(services.player)
                .environmentObject(services.socket)
                .task { await services.start() }
        }
        .onChange(of: scenePhase) { old, new in
            services.logger.log("scene", "scenePhase \(String(describing: old)) -> \(String(describing: new))")
        }
    }
}
