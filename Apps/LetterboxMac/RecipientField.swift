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
        field.tokenStyle = .rounded
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.completionDelay = 0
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

        func tokenField(_ tokenField: NSTokenField, completionsForSubstring substring: String, indexOfToken tokenIndex: Int, indexOfSelectedItem selectedIndex: UnsafeMutablePointer<Int>?) -> [Any]? {
            let matches = parent.suggest(substring).map(\.formatted)
            selectedIndex?.pointee = matches.isEmpty ? -1 : 0
            return matches
        }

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
            representedObject is AddressToken ? .rounded : .none
        }

        func tokenField(_ tokenField: NSTokenField, hasMenuForRepresentedObject representedObject: Any) -> Bool { false }

        /// While typing only finished tokens count; updating SwiftUI on every key cuts the field's editing short.
        func controlTextDidChange(_ notification: Notification) {
            push(notification.object as? NSTokenField, finished: false)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            push(notification.object as? NSTokenField, finished: true)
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
