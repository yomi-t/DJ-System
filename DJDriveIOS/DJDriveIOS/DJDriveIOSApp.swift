//
//  DJDriveIOSApp.swift
//  DJDriveIOS
//
//  Created by TAIGA ITO on 2026/12/04.
//

import SwiftUI

@main
struct DJDriveIOSApp: App {
    @State private var services = SpikeServices()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(services.logger)
                .environment(services.auth)
                .environment(services.player)
                .environment(services.socket)
                .task { await services.start() }
        }
        .onChange(of: scenePhase) { old, new in
            services.logger.log("scene", "scenePhase \(String(describing: old)) -> \(String(describing: new))")
        }
    }
}
