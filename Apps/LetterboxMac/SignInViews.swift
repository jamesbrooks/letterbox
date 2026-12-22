import AppKit
import LetterboxCore
import SwiftUI

enum Pasteboard {
    /// Copies a code or sign-in link, marked concealed so clipboard managers leave it out of their history.
    static func copySecret(_ text: String) {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([item])
    }
}

extension AppModel {
    func copySignIn(_ signIn: SignIn, of message: CachedMessage) {
        Pasteboard.copySecret(signIn.copyText)
        copies.didCopy(message)
        fillOffer.copiedElsewhere(signIn.copyText)
    }
}

/// The code or sign-in link under a message's header, and after a copy, the offer to archive.
struct SignInBar: View {
    @Environment(\.theme) private var theme
    let message: CachedMessage
    let signIn: SignIn
    let model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            if model.copies.wasCopied(message) {
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(theme.color(.accent))
                Text("Copied. Finished with this email?")
                    .foregroundStyle(theme.color(.text))
                Spacer(minLength: 0)
                if case .link(let url) = signIn { open(url) }
                button("Archive", prominent: true) { model.archive(message) }
                    .help("Archive this conversation")
            } else {
                Image(systemName: signIn.isCode ? "key" : "link")
                    .foregroundStyle(theme.color(.accent))
                switch signIn {
                case .code(let code):
                    Text("Sign-in code")
                        .foregroundStyle(theme.color(.secondaryText))
                    Text(CodeDetector.display(code))
                        .font(.system(size: 15, weight: .semibold).monospacedDigit())
                        .foregroundStyle(theme.color(.text))
                        .textSelection(.enabled)
                case .link:
                    Text("Sign-in link")
                        .foregroundStyle(theme.color(.secondaryText))
                }
                Spacer(minLength: 0)
                if case .link(let url) = signIn { open(url) }
                button("Copy", prominent: true) { model.copySignIn(signIn, of: message) }
                    .help(signIn.isCode ? "Copy the code" : "Copy the sign-in link")
            }
        }
        .font(.system(size: 12))
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(minHeight: 40)
        .background(theme.color(.accent).opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
    }

    private func open(_ url: URL) -> some View {
        button("Open", prominent: false) { NSWorkspace.shared.open(url) }
            .help(url.host() ?? url.absoluteString)
    }

    private func button(_ title: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(prominent ? Color(theme[.accent].legibleInk) : theme.color(.text))
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(prominent ? theme.color(.accent) : theme.color(.searchField), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }
}

/// The list row's "Copy 482 913" pill, drawn rather than built from subviews to keep rows light.
final class CopyChipView: NSView {
    private var title = ""
    private var fill = NSColor.clear
    private var ink = NSColor.labelColor
    private var background = NSColor.clear
    private static let font = NSFont.systemFont(ofSize: 11, weight: .semibold)

    override var isOpaque: Bool { true }
    override var isFlipped: Bool { true }

    var preferredWidth: CGFloat {
        ceil(NSAttributedString(string: title, attributes: [.font: Self.font]).size().width) + 14
    }

    func configure(title: String, ink: NSColor, fill: NSColor, background: NSColor) {
        guard title != self.title || ink != self.ink || fill != self.fill || background != self.background else { return }
        self.title = title
        self.ink = ink
        self.fill = fill
        self.background = background
        setAccessibilityLabel(title)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        background.setFill()
        bounds.fill()
        fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        let text = NSAttributedString(string: title, attributes: [.font: Self.font, .foregroundColor: ink])
        let size = text.size()
        text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
}
