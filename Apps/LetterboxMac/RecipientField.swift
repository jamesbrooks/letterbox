import AppKit
import LetterboxCore
import SwiftUI

/// An address in a token field.
final class AddressToken: NSObject {
    let address: EmailAddress

    init(_ address: EmailAddress) {
        self.address = address
    }
}

/// Mail-style recipient tokens with a completion list from the merged contacts.
struct RecipientField: NSViewRepresentable {
    @Binding var addresses: [EmailAddress]
    let suggest: (String) -> [EmailAddress]
    var onChange: () -> Void = {}
    var focusOnAppear = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        let field = NSTokenField()
        context.coordinator.field = field
        field.delegate = context.coordinator
        field.tokenStyle = .squared
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.tokenizingCharacterSet = CharacterSet(charactersIn: ",;")
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.objectValue = addresses.map(AddressToken.init)
        field.autoresizingMask = [.width, .height]
        container.addSubview(field)
        if focusOnAppear {
            DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        }
        return container
    }

    /// The field sits in a plain container at a fixed height: SwiftUI sizing the token field itself loops on its intrinsic size.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 300, height: 22)
    }

    func updateNSView(_ container: NSView, context: Context) {
        context.coordinator.parent = self
        guard let field = context.coordinator.field else { return }
        if field.frame.size != container.bounds.size { field.frame = container.bounds }
        let shown = (field.objectValue as? [Any] ?? []).compactMap { ($0 as? AddressToken)?.address }
        if shown != addresses && field.currentEditor() == nil {
            field.objectValue = addresses.map(AddressToken.init)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTokenFieldDelegate {
        var parent: RecipientField
        weak var field: NSTokenField?

        init(_ parent: RecipientField) {
            self.parent = parent
        }

        private let popup = CompletionPopup()
        private var pendingRange: NSRange?

        func tokenField(_ tokenField: NSTokenField, completionsForSubstring substring: String, indexOfToken tokenIndex: Int, indexOfSelectedItem selectedIndex: UnsafeMutablePointer<Int>?) -> [Any]? { nil }

        func tokenField(_ tokenField: NSTokenField, representedObjectForEditing editingString: String) -> Any? {
            EmailAddress.parse(editingString).map(AddressToken.init) ?? editingString
        }

        func tokenField(_ tokenField: NSTokenField, displayStringForRepresentedObject representedObject: Any) -> String? {
            guard let token = representedObject as? AddressToken else { return representedObject as? String }
            return token.address.displayName
        }

        func tokenField(_ tokenField: NSTokenField, editingStringForRepresentedObject representedObject: Any) -> String? {
            (representedObject as? AddressToken)?.address.formatted ?? representedObject as? String
        }

        func tokenField(_ tokenField: NSTokenField, styleForRepresentedObject representedObject: Any) -> NSTokenField.TokenStyle {
            representedObject is AddressToken ? .squared : .none
        }

        func tokenField(_ tokenField: NSTokenField, hasMenuForRepresentedObject representedObject: Any) -> Bool {
            representedObject is AddressToken
        }

        func tokenField(_ tokenField: NSTokenField, menuForRepresentedObject representedObject: Any) -> NSMenu? {
            guard let token = representedObject as? AddressToken else { return nil }
            let menu = NSMenu()
            let header = NSMenuItem(title: token.address.address, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
            menu.addItem(MenuAction("Copy Address") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(token.address.formatted, forType: .string)
            })
            menu.addItem(MenuAction("Remove Address") { [weak self] in self?.remove(token) })
            return menu
        }

        private func remove(_ token: AddressToken) {
            guard let field else { return }
            field.objectValue = (field.objectValue as? [Any] ?? []).filter { ($0 as? AddressToken) !== token }
            push(field, finished: true)
        }

        /// While typing only finished tokens count; updating SwiftUI on every key cuts the field's editing short.
        func controlTextDidChange(_ notification: Notification) {
            push(notification.object as? NSTokenField, finished: false)
            updateSuggestions()
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            popup.hide()
            push(notification.object as? NSTokenField, finished: true)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard popup.isVisible else { return false }
            switch selector {
            case #selector(NSResponder.moveDown(_:)): popup.move(by: 1)
            case #selector(NSResponder.moveUp(_:)): popup.move(by: -1)
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
                guard let address = popup.selected else { return false }
                accept(address)
            case #selector(NSResponder.cancelOperation(_:)): popup.hide()
            default: return false
            }
            return true
        }

        private func updateSuggestions() {
            guard let field, let editor = field.currentEditor() as? NSTextView else { return popup.hide() }
            let text = editor.string as NSString
            let caret = editor.selectedRange()
            guard caret.length == 0 else { return popup.hide() }
            let separators = CharacterSet(charactersIn: "\u{FFFC},;")
            var start = caret.location
            while start > 0, let scalar = Unicode.Scalar(text.character(at: start - 1)), !separators.contains(scalar) { start -= 1 }
            let range = NSRange(location: start, length: caret.location - start)
            let typed = text.substring(with: range).trimmingCharacters(in: .whitespaces)
            guard !typed.isEmpty else { return popup.hide() }
            pendingRange = range
            popup.onPick = { [weak self] in self?.accept($0) }
            popup.show(parent.suggest(typed), below: field)
        }

        private func accept(_ address: EmailAddress) {
            popup.hide()
            guard let field, let editor = field.currentEditor() as? NSTextView, let range = pendingRange else { return }
            pendingRange = nil
            editor.insertText(address.formatted + ",", replacementRange: range)
        }

        private func push(_ field: NSTokenField?, finished: Bool) {
            guard let field else { return }
            let tokens = (field.objectValue as? [Any] ?? []).compactMap { item -> EmailAddress? in
                if let token = item as? AddressToken { return token.address }
                return finished ? (item as? String).flatMap(EmailAddress.parse) : nil
            }
            guard tokens != parent.addresses else { return }
            parent.addresses = tokens
            parent.onChange()
        }
    }
}

/// A menu item that runs a closure.
private final class MenuAction: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func run() { handler() }
}
