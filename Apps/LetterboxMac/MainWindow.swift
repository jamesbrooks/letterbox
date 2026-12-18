import AppKit
import LetterboxCore
import SwiftUI

struct MainWindow: View {
    @Environment(\.theme) private var theme
    @AppStorage(UIStateKey.sidebarCollapsed) private var sidebarCollapsed = false
    let model: AppModel?

    var body: some View {
        GeometryReader { proxy in
            let layout = Metrics.paneLayout(width: proxy.size.width, wantsSidebar: !sidebarCollapsed)
            HStack(spacing: 0) {
                if layout.showsSidebar {
                    SidebarView(mail: model?.mail, toggleSidebar: toggleSidebar)
                        .frame(width: Metrics.sidebarWidth)
                        .transition(.move(edge: .leading))
                    paneBorder
                }
                MessageListColumn(model: model, sidebarCollapsed: !layout.showsSidebar, toggleSidebar: toggleSidebar)
                    .frame(width: layout.listWidth)
                paneBorder
                ReaderColumn(model: model, width: layout.readerWidth)
                    .frame(width: max(layout.readerWidth, 0))
            }
            .animation(.easeInOut(duration: 0.2), value: layout.showsSidebar)
            .onChange(of: [layout.showsSidebar, sidebarCollapsed], initial: true) {
                model?.sidebarCrowded = !sidebarCollapsed && !layout.showsSidebar
            }
        }
        .frame(minWidth: Metrics.minListWidth + 1 + Metrics.minReaderWidth)
        .font(.system(size: 13))
        .foregroundStyle(theme.color(.text))
        .background(theme.color(.window))
        .ignoresSafeArea()
        .frame(minHeight: 500)
        .background(WindowConfigurator(model: model))
        .preferredColorScheme(theme.colorScheme)
        .onChange(of: model?.mail.listSelection.focus) { _, _ in
            model?.reader.lensIdentity = model?.mail.lensIdentity
            model?.reader.lensKinds = model?.mail.lensKinds ?? []
            model?.reader.show(model?.mail.focusedConversation)
        }
        .overlay(alignment: .bottom) {
            if let model { OutboxOverlay(model: model).padding(.bottom, 18) }
        }
        .sheet(item: Binding(get: { model?.mail.passwordNeeded.map { PasswordPrompt(server: $0.server, username: $0.username) } }, set: { if $0 == nil { model?.mail.passwordNeeded = nil } })) { prompt in
            PasswordSheet(prompt: prompt) { password in
                guard let model, let server = model.config.smtp[prompt.server] else { return }
                try? model.mail.services?.passwords.setPassword(password, for: server.username)
                model.mail.smtpPasswordSaved()
            }
        }
        .markAllReadConfirmation(model?.mail)
    }

    private var paneBorder: some View {
        theme.color(.paneBorder).frame(width: 1)
    }

    private func toggleSidebar() {
        AppModel.toggleSidebar(model, collapsed: $sidebarCollapsed)
    }
}

/// Undo Send while the undo window is open, and any messages that couldn't be sent.
private struct OutboxOverlay: View {
    @Environment(\.theme) private var theme
    let model: AppModel

    var body: some View {
        VStack(spacing: 8) {
            ForEach(model.mail.outbox.filter { $0.state == .failed }) { item in
                toast {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Metrics.flag)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Not sent: \(item.subject.isEmpty ? "(No Subject)" : item.subject)").fontWeight(.semibold)
                        if let error = item.lastError { Text(error).font(.system(size: 11)).foregroundStyle(theme.color(.secondaryText)).lineLimit(2) }
                    }
                    Button(item.accepted ? "Retry Copy" : "Retry") { model.mail.retrySend(item.id) }
                    if !item.accepted { Button("Edit") { model.editFailedSend(item.id) } }
                    Button("Discard") { Task { _ = await model.mail.discardSend(item.id) } }
                }
            }
            if let pending = model.mail.undoableSend {
                toast {
                    Image(systemName: "paperplane")
                    Text("Sending “\(pending.subject.isEmpty ? "(No Subject)" : pending.subject)”")
                    Button("Undo Send") { model.undoSend() }
                        .keyboardShortcut("z", modifiers: .command)
                }
            }
        }
        .frame(maxWidth: 560)
    }

    private func toast<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) { content() }
            .font(.system(size: 12.5))
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(theme.color(.toolbar), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.color(.divider)))
            .shadow(color: .black.opacity(0.18), radius: 10, y: 3)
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
            .background(TitleBarArea())
            .background(background)
            .zIndex(1)
            .overlay(alignment: .bottom) {
                theme.color(.divider).frame(height: 1)
            }
    }
}

/// Empty header space behaves like the title bar: dragging moves the window and double-clicking does what System Settings asks.
struct TitleBarArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { TitleBarView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class TitleBarView: NSView {
        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            guard event.clickCount == 2 else { return window.performDrag(with: event) }
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window.performMiniaturize(nil)
            case "None": break
            default: window.performZoom(nil)
            }
        }
    }
}

private struct WindowConfigurator: NSViewRepresentable {
    let model: AppModel?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [model] in
            guard let window = view.window else { return }
            model?.mainWindow = window
            let toolbar = NSToolbar(identifier: "main")
            window.toolbar = toolbar
            window.toolbarStyle = .unified
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.styleMask.insert(.fullSizeContentView)
            window.isMovableByWindowBackground = false
            // AppKit's Resume snapshots of a restorable window leave about 20 MB of freed but dirty memory.
            window.isRestorable = false
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

extension AppModel {
    /// Hides the sidebar, or shows it and widens the window when it's too narrow to fit one.
    static func toggleSidebar(_ model: AppModel?, collapsed: Binding<Bool>) {
        let shown = !collapsed.wrappedValue && model?.sidebarCrowded != true
        withAnimation(.easeInOut(duration: 0.2)) { collapsed.wrappedValue = shown }
        guard !shown, let window = model?.mainWindow, let screen = window.screen,
              !Metrics.paneLayout(width: window.contentLayoutRect.width, wantsSidebar: true).showsSidebar else { return }
        let wanted = Metrics.sidebarWidth + 1 + Metrics.listWidth + 1 + Metrics.minReaderWidth
        let visible = screen.visibleFrame
        var frame = window.frame
        frame.size.width = min(frame.width + wanted - window.contentLayoutRect.width, visible.width)
        frame.origin.x = max(visible.minX, min(frame.origin.x, visible.maxX - frame.width))
        window.setFrame(frame, display: true, animate: true)
    }
}
