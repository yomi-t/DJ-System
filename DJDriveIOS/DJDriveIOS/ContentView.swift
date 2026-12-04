//
//  ContentView.swift
//  DJDriveIOS
//
//  技術検証用のタブ UI（Queue / Search / Log / Settings）。
//

import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            QueueView()
                .tabItem { Label("Queue", systemImage: "music.note.list") }
            SearchView()
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
            LogView()
                .tabItem { Label("Log", systemImage: "doc.text") }
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
    }
}
