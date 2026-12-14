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
        guard let model, let window = event.window, window.identifier?.rawValue.hasPrefix("main") == true, window.attachedSheet == nil,
              let pressed = Shortcut(event: event), let action = model.shortcuts.action(for: pressed) else { return false }
        if pressed.modifiers.subtracting(.shift).isEmpty, window.firstResponder is NSText { return false }
        return model.perform(action)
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
        default: return false
        }
        Log.ui.debug("Shortcut \(action.rawValue, privacy: .public) ran from the key monitor")
        return true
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
