import AppKit
import ApplicationServices
import Carbon.HIToolbox
import LetterboxCore
import SwiftUI

/// Shows `FillOffer` in a pill that never takes focus, and types the code into the app in front.
@MainActor
final class FillPanelController {
    private let mail: MailStore
    private let offer: FillOffer
    private let copies: SignInCopies
    private var panel: NSPanel?
    private var shownAt: Date?
    private var expiry: Task<Void, Never>?
    private var typing: Task<Void, Never>?
    private var askedForPermission = false
    var theme = Theme.baseline {
        didSet { if theme != oldValue, panel != nil { refresh() } }
    }

    init(mail: MailStore, offer: FillOffer, copies: SignInCopies) {
        self.mail = mail
        self.offer = offer
        self.copies = copies
        observeArrivals()
        observeOffer()
    }

    private func observeArrivals() {
        let arrival = withObservationTracking { mail.arrivedSignIn } onChange: { @Sendable [weak self] in
            Task { @MainActor in self?.observeArrivals() }
        }
        guard let arrival, arrival != lastArrival else { return }
        lastArrival = arrival
        offer.arrived(arrival, letterboxActive: NSApp.isActive)
    }

    private var lastArrival: ArrivedSignIn?

    private func observeOffer() {
        withObservationTracking { _ = offer.current } onChange: { @Sendable [weak self] in
            Task { @MainActor in
                self?.refresh()
                self?.observeOffer()
            }
        }
    }

    private func refresh() {
        expiry?.cancel()
        guard let current = offer.current else { return close() }
        let panel = panel ?? makePanel()
        let host = panel.contentView as! FirstClickHostingView<AnyView>
        host.rootView = AnyView(FillPill(offer: offer, fill: { [weak self] in self?.fill() }, close: { [weak self] in self?.offer.dismiss() })
            .environment(\.theme, theme))
        panel.setContentSize(host.fittingSize)
        if current.shownAt != shownAt {
            shownAt = current.shownAt
            place(panel)
            reveal(panel)
        }
        if let deadline = offer.deadline {
            expiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                guard !Task.isCancelled else { return }
                self?.offer.expire()
            }
        }
    }

    private func makePanel() -> NSPanel {
        let panel = FillNSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 48), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.contentView = FirstClickHostingView(rootView: AnyView(EmptyView()))
        self.panel = panel
        return panel
    }

    private func reveal(_ panel: NSPanel) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = reduceMotion ? 1 : 0
        panel.orderFrontRegardless()
        guard !reduceMotion else { return }
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; panel.animator().alphaValue = 1 }
    }

    private func close() {
        typing?.cancel()
        typing = nil
        shownAt = nil
        panel?.orderOut(nil)
        panel = nil
    }

    /// Bottom centre of the screen that holds the front app's frontmost window.
    private func place(_ panel: NSPanel) {
        let screen = Self.frontWindowScreen() ?? NSScreen.main ?? NSScreen.screens.first
        guard let frame = screen?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + 48))
    }

    private static func frontWindowScreen() -> NSScreen? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let window = windows.first(where: { $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0 }),
              let bounds = window[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds),
              let primary = NSScreen.screens.first else { return nil }
        let centre = NSPoint(x: rect.midX, y: primary.frame.maxY - rect.midY)
        return NSScreen.screens.first { $0.frame.contains(centre) }
    }

    // MARK: Fill

    private func fill() {
        guard let current = offer.current, typing == nil,
              let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return }
        let pid = app.processIdentifier
        typing = Task { [weak self] in
            guard let self else { return }
            defer { typing = nil }
            let trusted = AXIsProcessTrusted()
            let field = trusted ? await Self.focusedField(pid: pid) : .unknown
            guard isShowing(current) else { return }
            switch FillDecision.action(trusted: trusted, askedForPermission: askedForPermission, secureInput: IsSecureEventInputEnabled(), field: field) {
            case .copy(let askPermission):
                if askPermission {
                    askedForPermission = true
                    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                }
                Pasteboard.copySecret(current.code)
                copies.didCopy(current.message)
                offer.set(.copied)
            case .askForField:
                offer.set(.needsField)
            case .type:
                offer.set(.typing)
                if await Self.type(current.code, pid: pid) {
                    copies.didCopy(current.message)
                    if isShowing(current) { offer.set(.filled) }
                } else if isShowing(current) {
                    offer.set(.stopped)
                }
            }
        }
    }

    /// False once a newer code has replaced this one, or the panel was closed, while Fill was working.
    private func isShowing(_ offered: FillOffer.Offer) -> Bool {
        offer.current?.message.id == offered.message.id
    }

    /// Chromium and Electron build their Accessibility tree only once asked, so ask, then look again if the first answer is vague.
    private static func focusedField(pid: pid_t) async -> FillDecision.Field {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let first = field(in: app)
        guard first == .unknown else { return first }
        try? await Task.sleep(for: .milliseconds(150))
        return field(in: app)
    }

    private static func field(in app: AXUIElement) -> FillDecision.Field {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return .unknown }
        let element = value as! AXUIElement
        func string(_ name: String) -> String? {
            var result: CFTypeRef?
            AXUIElementCopyAttributeValue(element, name as CFString, &result)
            return result as? String
        }
        var settable: DarwinBoolean = false
        let editable = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success ? settable.boolValue : nil
        return FillDecision.field(role: string(kAXRoleAttribute), subrole: string(kAXSubroleAttribute), editable: editable)
    }

    /// One key at a time so six-box fields move along; never Return or Tab. False if the app in front changed part way.
    private static func type(_ code: String, pid: pid_t) async -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        for character in code {
            guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            var units = Array(String(character).utf16)
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCodes[Character(character.lowercased())] ?? 0, keyDown: down) else { return false }
                if character.isUppercase { event.flags = .maskShift }
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                event.postToPid(pid)
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return true
    }

    private static let keyCodes: [Character: CGKeyCode] = [
        "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25,
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
    ]
}

/// Never key, so the app in front keeps its keyboard focus.
private final class FillNSPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Clicks land on the first try though Letterbox isn't active.
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct FillPill: View {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let offer: FillOffer
    let fill: () -> Void
    let close: () -> Void

    var body: some View {
        if let current = offer.current {
            HStack(spacing: 10) {
                Image(systemName: "key")
                    .foregroundStyle(theme.color(.accent))
                    .accessibilityHidden(true)
                Text(CodeDetector.display(current.code))
                    .font(.system(size: 14, weight: .bold).monospacedDigit())
                    .foregroundStyle(theme.color(.text))
                    .accessibilityLabel("Sign-in code \(current.code.map(String.init).joined(separator: " "))")
                Text(current.sender)
                    .foregroundStyle(theme.color(.secondaryText))
                    .lineLimit(1)
                    .frame(maxWidth: 160, alignment: .leading)
                    .accessibilityLabel("from \(current.sender)")
                status(current.status)
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(theme.color(.secondaryText))
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            .font(.system(size: 13))
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .frame(height: 44)
            .background(theme.color(.toolbar), in: Capsule())
            .overlay(Capsule().strokeBorder(theme.color(.paneBorder), lineWidth: 1))
            .padding(1)
            .fixedSize()
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: current.status)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Sign-in code from \(current.sender)")
            .onChange(of: current.status) { _, status in
                if let note = Self.note(status) { AccessibilityNotification.Announcement(note).post() }
            }
        }
    }

    @ViewBuilder
    private func status(_ status: FillOffer.Status) -> some View {
        switch status {
        case .ready:
            pillButton("Fill", action: fill)
                .accessibilityHint("Types the code into the app in front")
        case .typing:
            pillButton("Filling", action: {}).disabled(true)
        case .filled:
            Label("Filled", systemImage: "checkmark")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(theme[.accent].legibleInk))
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(theme.color(.accent), in: Capsule())
        case .needsField, .copied, .stopped:
            Text(Self.note(status) ?? "")
                .foregroundStyle(theme.color(.text))
            if status != .copied { pillButton("Fill", action: fill) }
        }
    }

    private static func note(_ status: FillOffer.Status) -> String? {
        switch status {
        case .needsField: "Click the code field first"
        case .copied: "Copied, press ⌘V"
        case .stopped: "Stopped, the app in front changed"
        case .filled: "Filled"
        case .ready, .typing: nil
        }
    }

    private func pillButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(theme[.accent].legibleInk))
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(theme.color(.accent), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}
