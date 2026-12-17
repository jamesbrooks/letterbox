import Foundation

public enum ShortcutAction: String, CaseIterable, Sendable {
    case archive, delete, flag
    case toggleRead = "toggle_read"
    case getNewMail = "get_new_mail"
    case newMessage = "new_message"
    case reply
    case replyAll = "reply_all"
    case forward, search, find
    case toggleSidebar = "toggle_sidebar"
    case filterUnread = "filter_unread"

    /// Mail.app's shortcuts.
    public var defaultShortcut: Shortcut {
        switch self {
        case .archive: Shortcut(key: .character("a"), modifiers: [.control, .command])
        case .delete: Shortcut(key: .delete, modifiers: [])
        case .flag: Shortcut(key: .character("l"), modifiers: [.shift, .command])
        case .toggleRead: Shortcut(key: .character("u"), modifiers: [.shift, .command])
        case .getNewMail: Shortcut(key: .character("n"), modifiers: [.shift, .command])
        case .newMessage: Shortcut(key: .character("n"), modifiers: [.command])
        case .reply: Shortcut(key: .character("r"), modifiers: [.command])
        case .replyAll: Shortcut(key: .character("r"), modifiers: [.shift, .command])
        case .forward: Shortcut(key: .character("f"), modifiers: [.shift, .command])
        case .search: Shortcut(key: .character("f"), modifiers: [.option, .command])
        case .find: Shortcut(key: .character("f"), modifiers: [.command])
        case .toggleSidebar: Shortcut(key: .character("s"), modifiers: [.control, .command])
        case .filterUnread: Shortcut(key: .character("l"), modifiers: [.command])
        }
    }
}

public struct Shortcut: Hashable, Sendable, CustomStringConvertible {
    public enum Key: Hashable, Sendable {
        case character(Character)
        case delete, forwardDelete, up, down, left, right, returnKey, escape, tab, space, home, end, pageUp, pageDown
    }

    public struct Modifiers: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let command = Modifiers(rawValue: 1)
        public static let shift = Modifiers(rawValue: 2)
        public static let option = Modifiers(rawValue: 4)
        public static let control = Modifiers(rawValue: 8)
    }

    public var key: Key
    public var modifiers: Modifiers

    public init(key: Key, modifiers: Modifiers) {
        self.key = key
        self.modifiers = modifiers
    }

    static let modifierNames: [String: Modifiers] = [
        "cmd": .command, "command": .command, "⌘": .command,
        "shift": .shift, "⇧": .shift,
        "opt": .option, "option": .option, "alt": .option, "⌥": .option,
        "ctrl": .control, "control": .control, "⌃": .control,
    ]

    static let keyNames: [String: Key] = [
        "delete": .delete, "backspace": .delete, "forward_delete": .forwardDelete, "forwarddelete": .forwardDelete,
        "up": .up, "down": .down, "left": .left, "right": .right,
        "return": .returnKey, "enter": .returnKey, "escape": .escape, "esc": .escape, "tab": .tab, "space": .space,
        "home": .home, "end": .end, "pageup": .pageUp, "page_up": .pageUp, "pagedown": .pageDown, "page_down": .pageDown,
    ]

    /// Parses strings like `shift+cmd+a`, `ctrl+cmd+s` or `delete`.
    public init?(parsing text: String) {
        let parts = text.lowercased().split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = parts.last, !last.isEmpty else { return nil }
        var modifiers: Modifiers = []
        for part in parts.dropLast() {
            guard let modifier = Self.modifierNames[part] else { return nil }
            modifiers.insert(modifier)
        }
        if let named = Self.keyNames[last] {
            key = named
        } else if last.count == 1, let character = last.first, !character.isWhitespace {
            key = .character(character)
        } else {
            return nil
        }
        self.modifiers = modifiers
    }

    var normalised: Shortcut {
        guard case .character(let character) = key else { return self }
        return Shortcut(key: .character(Character(character.lowercased())), modifiers: modifiers)
    }

    /// Menu-style text such as ⇧⌘A.
    public var description: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        switch key {
        case .character(let character): text += character.uppercased()
        case .delete: text += "⌫"
        case .forwardDelete: text += "⌦"
        case .up: text += "↑"
        case .down: text += "↓"
        case .left: text += "←"
        case .right: text += "→"
        case .returnKey: text += "↩"
        case .escape: text += "⎋"
        case .tab: text += "⇥"
        case .space: text += "Space"
        case .home: text += "↖"
        case .end: text += "↘"
        case .pageUp: text += "⇞"
        case .pageDown: text += "⇟"
        }
        return text
    }
}

/// Every action's shortcut: Mail.app's by default, overridden by `[shortcuts]`.
public struct Shortcuts: Equatable, Sendable {
    public private(set) var overrides: [ShortcutAction: Shortcut] = [:]
    /// Problems in `[shortcuts]`; those entries fall back to their defaults.
    public private(set) var problems: [ConfigError] = []

    public init() {}

    public subscript(action: ShortcutAction) -> Shortcut {
        overrides[action] ?? action.defaultShortcut
    }

    /// The action a key press triggers, if any; letters match regardless of case.
    public func action(for pressed: Shortcut) -> ShortcutAction? {
        let normalised = pressed.normalised
        return ShortcutAction.allCases.first { self[$0].normalised == normalised }
    }

    init(raw: [String: Any], error: (String, String) -> ConfigError) {
        for name in raw.keys.sorted() {
            guard let action = ShortcutAction(rawValue: name) else {
                let known = ShortcutAction.allCases.map(\.rawValue).joined(separator: ", ")
                problems.append(error(name, "shortcuts.\(name) isn't a Letterbox action (known: \(known))"))
                continue
            }
            guard let text = raw[name] as? String, let shortcut = Shortcut(parsing: text) else {
                problems.append(error(name, "shortcuts.\(name) should look like \"shift+cmd+a\"; using \(action.defaultShortcut)"))
                continue
            }
            overrides[action] = shortcut
        }
        for action in ShortcutAction.allCases where overrides[action] != nil {
            let shortcut = self[action]
            if let clash = ShortcutAction.allCases.first(where: { $0 != action && self[$0] == shortcut }) {
                overrides[action] = nil
                problems.append(error(action.rawValue, "shortcuts.\(action.rawValue) uses \(shortcut), which \(clash.rawValue) already has; using \(action.defaultShortcut)"))
            }
        }
    }
}
