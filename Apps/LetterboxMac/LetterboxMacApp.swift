import LetterboxCore
import SwiftUI

@main
struct LetterboxMacApp: App {
    @State private var configStore = ConfigStore()
    @AppStorage(UIStateKey.sidebarCollapsed) private var sidebarCollapsed = false

    init() {
        Log.ui.info("Launching")
    }

    var body: some Scene {
        Window("Letterbox", id: "main") {
            MainWindow()
                .environment(configStore)
                .environment(\.theme, configStore.theme)
                .task { configStore.start() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(replacing: .sidebar) {
                Button(sidebarCollapsed ? "Show Sidebar" : "Hide Sidebar") {
                    withAnimation(.easeInOut(duration: 0.2)) { sidebarCollapsed.toggle() }
                }
                .keyboardShortcut("s", modifiers: [.control, .command])
            }
        }
    }
}

enum UIStateKey {
    static let sidebarCollapsed = "sidebarCollapsed"
    static let expandedAccounts = "expandedAccounts"
}
