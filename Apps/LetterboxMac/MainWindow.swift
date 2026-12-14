import AppKit
import LetterboxCore
import SwiftUI

struct MainWindow: View {
    @Environment(\.theme) private var theme
    @AppStorage(UIStateKey.sidebarCollapsed) private var sidebarCollapsed = false

    var body: some View {
        HStack(spacing: 0) {
            if !sidebarCollapsed {
                SidebarView(toggleSidebar: toggleSidebar)
                    .frame(width: Metrics.sidebarWidth)
                    .transition(.move(edge: .leading))
                paneBorder
            }
            MessageListColumn(sidebarCollapsed: sidebarCollapsed, toggleSidebar: toggleSidebar)
                .frame(width: Metrics.listWidth)
            paneBorder
            ReaderColumn()
                .frame(minWidth: 420, maxWidth: .infinity)
        }
        .font(.system(size: 13))
        .foregroundStyle(theme.color(.text))
        .background(theme.color(.window))
        .ignoresSafeArea()
        .frame(minHeight: 500)
        .background(WindowConfigurator())
        .preferredColorScheme(theme.colorScheme)
    }

    private var paneBorder: some View {
        theme.color(.paneBorder).frame(width: 1)
    }

    private func toggleSidebar() {
        withAnimation(.easeInOut(duration: 0.2)) { sidebarCollapsed.toggle() }
    }
}

struct PaneHeader<Content: View>: View {
    @Environment(\.theme) private var theme
    var background: Color
    var leading: CGFloat
    var trailing: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 0) { content }
            .padding(.leading, leading)
            .padding(.trailing, trailing)
            .frame(height: Metrics.headerHeight)
            .frame(maxWidth: .infinity)
            .background(background)
            .overlay(alignment: .bottom) {
                theme.color(.divider).frame(height: 1)
            }
    }
}

private struct WindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            let toolbar = NSToolbar(identifier: "main")
            window.toolbar = toolbar
            window.toolbarStyle = .unified
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.styleMask.insert(.fullSizeContentView)
            window.isMovableByWindowBackground = false
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
