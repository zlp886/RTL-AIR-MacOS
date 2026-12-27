//
//  zlpRTLApp.swift
//  zlpRTL
//

import SwiftUI

@main
struct zlpRTLApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .commands {
            LanguageCommands()
        }
    }
}
