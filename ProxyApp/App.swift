//
//  App.swift
//  ProxyApp
//

import SwiftUI

@main
struct ProxyApp: App {
    init() {
        // Start immediately on launch so plugging in + opening the app once
        // is enough; BackgroundKeepAlive keeps it alive after you lock the
        // screen or switch apps.
        Socks5Server.shared.start(port: 1080)
        BackgroundKeepAlive.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
