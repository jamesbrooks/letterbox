import AppKit
import LetterboxCore

/// Runs mail shortcuts in the main window before menus or the focused view see them, so a stale menu state or a web view can't swallow them.
@MainActor
final class KeyMonitor {
    private var monitor: Any?
    private weak var model: AppModel?

    func install(for model: AppModel) {
        self.model = model
        guard monitor == nil else { return }
        // Local monitors are called on the main thread, so the closure may keep main-actor isolation.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handle(event) == true ? nil : event
        }
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard let model, let window = event.window, window.attachedSheet == nil, let pressed = Shortcut(event: event) else { return false }
        if ComposeWindows.isCompose(window) {
            if pressed == Shortcut(key: .character("d"), modifiers: [.shift, .command]) {
                model.composeWindows.send(from: window)
                return true
            }
            // Mail-list shortcuts such as ⌫ must reach the editor, not the menu.
            guard let action = model.shortcuts.action(for: pressed), ShortcutAction.listActions.contains(action) else { return false }
            window.sendEvent(event)
            return true
        }
        guard window.identifier?.rawValue.hasPrefix("main") == true else { return false }
        if model.find.isOpen, handleFind(pressed, in: window, model: model) { return true }
        if model.isSearchFocused, window.firstResponder is NSText {
            if pressed == Shortcut(key: .returnKey, modifiers: [.command]), model.canAskSearch {
                model.askSearch.ask()
                return true
            }
            if pressed == Shortcut(key: .character("z"), modifiers: [.command]), model.askSearch.canUndo {
                model.askSearch.restore()
                return true
            }
        }
        if pressed == Shortcut(key: .returnKey, modifiers: []), model.isSearchFocused, model.mail.isSearching, window.firstResponder is NSText {
            model.focusList(selectingFirst: true)
            return true
        }
        if pressed == Shortcut(key: .escape, modifiers: []), model.mail.isSearching, !(window.firstResponder is NSText) {
            model.mail.endSearch()
            return true
        }
        guard let action = model.shortcuts.action(for: pressed) else { return false }
        if pressed.modifiers.subtracting(.shift).isEmpty, window.firstResponder is NSText { return false }
        return model.perform(action)
    }

    /// Return and ⇧Return step through matches from the find field, ⌘G and ⇧⌘G from anywhere, and Escape closes the bar.
    private func handleFind(_ pressed: Shortcut, in window: NSWindow, model: AppModel) -> Bool {
        let inField = model.find.isFieldFocused && window.firstResponder is NSText
        switch pressed {
        case Shortcut(key: .returnKey, modifiers: [.command]) where inField && model.find.canAsk:
            model.find.askQuestion()
        case Shortcut(key: .returnKey, modifiers: []) where inField, Shortcut(key: .character("g"), modifiers: [.command]):
            model.find.next()
        case Shortcut(key: .returnKey, modifiers: [.shift]) where inField, Shortcut(key: .character("g"), modifiers: [.shift, .command]):
            model.find.previous()
        case Shortcut(key: .escape, modifiers: []) where inField || !(window.firstResponder is NSText):
            model.find.close()
        default:
            return false
        }
        return true
    }
}

extension AppModel {
    /// Runs a shortcut's action if it applies now; false lets the key carry on to the menus.
    func perform(_ action: ShortcutAction) -> Bool {
        let hasSelection = !mail.listSelection.isEmpty
        switch action {
        case .archive where hasSelection: archive()
        case .delete where hasSelection: delete()
        case .flag where hasSelection: toggleFlag()
        case .toggleRead where hasSelection: toggleRead()
        case .newMessage where mail.isConfigured: compose(.new)
        case .reply where replyTarget != nil: compose(.reply)
        case .replyAll where replyTarget != nil: compose(.replyAll)
        case .forward where replyTarget != nil: compose(.forward)
        case .find where reader.conversation != nil: find.open(reader: reader)
        default: return false
        }
        Log.ui.debug("Shortcut \(action.rawValue, privacy: .public) ran from the key monitor")
        return true
    }
}

extension ShortcutAction {
    /// Actions on the message list, which mean nothing in a compose window.
    static let listActions: Set<ShortcutAction> = [.archive, .delete, .flag, .toggleRead, .filterUnread, .reply, .replyAll, .forward]
}

extension AppModel {
    /// The message a reply or forward answers: the reader's focused card, else the conversation's newest.
    var replyTarget: CachedMessage? {
        guard let focused = mail.focusedConversation else { return nil }
        if reader.conversation?.id == focused.id, let card = reader.focused { return card }
        return focused.message
    }

    func compose(_ kind: ComposeKind, to message: CachedMessage? = nil) {
        guard let services = mail.services else { return }
        let factory = services.composeFactory(accounts: config.accounts)
        if kind == .new {
            guard let draft = factory.new(accountID: mail.composeAccountID) else {
                mail.notice = "Add an identity under [[accounts.identities]] in config.toml to send mail."
                return
            }
            openCompose(draft)
            return
        }
        guard let message = message ?? replyTarget else { return }
        Task {
            do {
                let draft = try await factory.respond(kind, to: message)
                openCompose(draft)
            } catch {
                mail.notice = "Couldn't open the message for \(kind == .forward ? "forwarding" : "replying"): \(error.localizedDescription)"
            }
        }
    }

    func copyRawSource() {
        guard let services = mail.services, let message = replyTarget else { return }
        Task {
            do {
                let source = try await services.rawSource(of: message)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(source, forType: .string)
            } catch {
                mail.notice = "Couldn't copy the raw source: \(error.localizedDescription)"
            }
        }
    }

    func editDraft(_ message: CachedMessage) {
        guard let services = mail.services else { return }
        let factory = services.composeFactory(accounts: config.accounts)
        Task {
            do {
                openCompose(try await factory.reopen(message))
            } catch {
                mail.notice = "Couldn't open the draft: \(error.localizedDescription)"
            }
        }
    }

    func openCompose(_ draft: ComposeDraft) {
        guard let services = mail.services else { return }
        composeWindows.open(draft, services: services, config: config, theme: theme)
    }

    func undoSend() {
        guard let id = mail.undoableSend?.id else { return }
        Task {
            if let draft = await mail.undoSend(id) { openCompose(draft) }
        }
    }

    func editFailedSend(_ id: Int64) {
        Task {
            if let draft = await mail.discardSend(id) { openCompose(draft) }
        }
    }
}

extension Shortcut {
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var modifiers: Modifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        let named: [UInt16: Key] = [51: .delete, 117: .forwardDelete, 126: .up, 125: .down, 123: .left, 124: .right, 36: .returnKey, 76: .returnKey,
                                    53: .escape, 48: .tab, 49: .space, 115: .home, 119: .end, 116: .pageUp, 121: .pageDown]
        if let key = named[event.keyCode] {
            self.init(key: key, modifiers: modifiers)
        } else if let character = event.charactersIgnoringModifiers?.lowercased().first {
            self.init(key: .character(character), modifiers: modifiers)
        } else {
            return nil
        }
    }
}
