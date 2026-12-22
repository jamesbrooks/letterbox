import AppKit
import LetterboxCore
import SwiftUI

extension AppModel {
    var undoManager: UndoManager? {
        (NSApp.mainWindow ?? NSApp.keyWindow)?.undoManager
    }

    /// Runs an action on the selection and registers it with the window's undo manager.
    func run(_ name: String, _ work: @escaping @MainActor () async -> ActionReceipt?) {
        guard !mail.listSelection.isEmpty else { return }
        register(Task { await work() }, name: name)
    }

    func archive() { run("Archive") { await self.mail.perform(.archive) } }
    func delete() { run("Delete") { await self.mail.perform(.delete) } }
    func toggleFlag() { run(mail.selectionIsFlagged ? "Unflag" : "Flag") { await self.mail.toggleFlag() } }
    func toggleRead() { run(mail.selectionIsUnread ? "Mark as Read" : "Mark as Unread") { await self.mail.toggleRead() } }

    /// Bins one card's message; undo and redo put the card back or take it out again.
    func deleteMessage(_ message: CachedMessage) {
        let step = Task { @MainActor in
            let receipt = await self.mail.deleteMessage(message)
            if receipt != nil { self.reader.remove(messageID: message.messageID) }
            return receipt
        }
        register(step, name: "Delete") { $0.reader.reload() }
    }

    /// Archives the conversation a message belongs to, undoable like any archive.
    func archive(_ message: CachedMessage) {
        register(Task { await self.mail.perform(.archive, on: ["\(message.accountID)/\(message.threadID)"]) }, name: "Archive")
    }

    func move(to label: GmailLabel, accountID: String) {
        run("Move") { await self.mail.move(to: label, accountID: accountID) }
    }

    private func register(_ step: Task<ActionReceipt?, Never>, name: String, after: @escaping @MainActor (AppModel) -> Void = { _ in }) {
        guard let undoManager else { return }
        mail.registerUndo(step, name: name, with: undoManager) { [weak self] in
            if let self { after(self) }
        }
    }
}

extension Shortcut {
    var keyboardShortcut: KeyboardShortcut {
        let key: KeyEquivalent = switch self.key {
        case .character(let character): KeyEquivalent(character)
        case .delete: .delete
        case .forwardDelete: .deleteForward
        case .up: .upArrow
        case .down: .downArrow
        case .left: .leftArrow
        case .right: .rightArrow
        case .returnKey: .return
        case .escape: .escape
        case .tab: .tab
        case .space: .space
        case .home: .home
        case .end: .end
        case .pageUp: .pageUp
        case .pageDown: .pageDown
        }
        var flags: EventModifiers = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.control) { flags.insert(.control) }
        return KeyboardShortcut(key, modifiers: flags)
    }

    /// Unmodified keys like ⌫ would fire while typing in the search field.
    var needsModifier: Bool {
        modifiers.subtracting(.shift).isEmpty
    }
}

struct MailCommands: Commands {
    let model: AppModel?
    let shortcuts: Shortcuts
    @Binding var sidebarCollapsed: Bool

    private var mail: MailStore? { model?.mail }
    private var hasSelection: Bool { mail?.listSelection.isEmpty == false && model?.isComposeKey != true }
    private var canReply: Bool { model?.replyTarget != nil && model?.isComposeKey != true }

    private func shortcut(_ action: ShortcutAction) -> KeyboardShortcut? {
        let shortcut = shortcuts[action]
        if shortcut.needsModifier && model?.isSearchFocused == true { return nil }
        return shortcut.keyboardShortcut
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Message") { model?.compose(.new) }
                .keyboardShortcut(shortcut(.newMessage))
                .disabled(mail?.isConfigured != true)
        }
        CommandGroup(after: .textEditing) {
            Button("Mailbox Search") { model?.searchRequests += 1 }
                .keyboardShortcut(shortcut(.search))
            Button("Find…") { if let model { model.find.open(reader: model.reader) } }
                .keyboardShortcut(shortcut(.find))
                .disabled(model?.reader.conversation == nil || model?.isComposeKey == true)
            Button("Find Next") { model?.find.next() }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(model?.find.matches.isEmpty != false || model?.isComposeKey == true)
            Button("Find Previous") { model?.find.previous() }
                .keyboardShortcut("g", modifiers: [.shift, .command])
                .disabled(model?.find.matches.isEmpty != false || model?.isComposeKey == true)
        }
        CommandGroup(replacing: .sidebar) {
            Button(sidebarCollapsed || model?.sidebarCrowded == true ? "Show Sidebar" : "Hide Sidebar") {
                AppModel.toggleSidebar(model, collapsed: $sidebarCollapsed)
            }
            .keyboardShortcut(shortcut(.toggleSidebar))
            Toggle("Show Only Unread Messages", isOn: Binding(get: { mail?.unreadOnly ?? false }, set: { mail?.unreadOnly = $0 }))
                .keyboardShortcut(shortcut(.filterUnread))
                .disabled(mail?.isConfigured != true)
            Divider()
        }
        CommandMenu("Mailbox") {
            Button("Get New Mail") { mail?.syncAll() }
                .keyboardShortcut(shortcut(.getNewMail))
                .disabled(mail?.isConfigured != true)
            Button("Mark All as Read") { mail?.markAllReadRequest = mail?.selection }
                .disabled(mail.map { $0.unreadCount(of: $0.selection) == 0 } ?? true)
            Divider()
            Button("Delete All…") { mail?.deleteAllRequest = mail?.selection }
                .disabled(mail.map { $0.labelsToDelete($0.selection) == nil } ?? true)
            #if DEBUG
            if let simulate = mail?.services?.simulateNewMail {
                Divider()
                Button("Simulate New Mail (Demo)") { simulate() }
                    .keyboardShortcut("m", modifiers: [.control, .option, .command])
            }
            #endif
        }
        CommandMenu("Message") {
            Button("Send") { model?.composeWindows.send(from: NSApp.keyWindow) }
                .keyboardShortcut("d", modifiers: [.shift, .command])
                .disabled(model?.isComposeKey != true)
            Divider()
            Button("Reply") { model?.compose(.reply) }
                .keyboardShortcut(shortcut(.reply))
                .disabled(!canReply)
            Button("Reply All") { model?.compose(.replyAll) }
                .keyboardShortcut(shortcut(.replyAll))
                .disabled(!canReply)
            Button("Forward") { model?.compose(.forward) }
                .keyboardShortcut(shortcut(.forward))
                .disabled(!canReply)
            Button("Copy Raw Source") { model?.copyRawSource() }
                .keyboardShortcut("u", modifiers: [.option, .command])
                .disabled(!canReply)
            Divider()
            Button(mail?.selectionIsUnread == false && hasSelection ? "Mark as Unread" : "Mark as Read") { model?.toggleRead() }
                .keyboardShortcut(shortcut(.toggleRead))
                .disabled(!hasSelection)
            Button(mail?.selectionIsFlagged == true ? "Unflag" : "Flag") { model?.toggleFlag() }
                .keyboardShortcut(shortcut(.flag))
                .disabled(!hasSelection)
            Divider()
            Button("Archive") { model?.archive() }
                .keyboardShortcut(shortcut(.archive))
                .disabled(!hasSelection)
            MoveMenu(model: model)
            Button("Delete") { model?.delete() }
                .keyboardShortcut(shortcut(.delete))
                .disabled(!hasSelection)
        }
    }
}

extension View {
    /// Asks before Delete All, which bins a whole label and can't be undone.
    func deleteAllConfirmation(_ mail: MailStore?) -> some View {
        let request = mail?.deleteAllRequest
        return alert(
            request.flatMap { mail?.deleteAllPrompt(for: $0) } ?? "",
            isPresented: Binding(get: { request != nil }, set: { if !$0 { mail?.deleteAllRequest = nil } })
        ) {
            Button("Delete All", role: .destructive) {
                guard let mail, let request else { return }
                Task { await mail.deleteAll(request) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This can't be undone.")
        }
    }
}

struct MoveMenu: View {
    let model: AppModel?

    var body: some View {
        let mail = model?.mail
        let accounts = Set(mail?.selectedConversations.map(\.accountID) ?? [])
        Menu("Move To") {
            ForEach(mail?.accounts.filter { accounts.contains($0.id) } ?? []) { account in
                Section(account.name) {
                    ForEach(mail?.moveTargets(accountID: account.id) ?? []) { label in
                        Button(LabelNames.display(label)) { model?.move(to: label, accountID: account.id) }
                    }
                }
            }
        }
        .disabled(accounts.isEmpty)
    }
}
