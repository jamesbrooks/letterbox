import Foundation
import Observation

/// The code the Mac's Fill panel offers, if any, and what has happened to it; the panel shows whatever this holds.
@MainActor
@Observable
public final class FillOffer {
    public static let maxMessageAge: TimeInterval = 600
    public static let lifetime: TimeInterval = 120
    public static let filledFor: TimeInterval = 2

    public enum Status: Equatable, Sendable {
        case ready, typing, filled, needsField, copied, stopped
    }

    public struct Offer: Equatable, Sendable {
        public let message: CachedMessage
        public let code: String
        public let shownAt: Date
        public fileprivate(set) var status = Status.ready
        public fileprivate(set) var filledAt: Date?

        public var sender: String {
            message.fromName.isEmpty ? message.fromAddress : message.fromName
        }
    }

    public private(set) var current: Offer?
    /// `[codes] fill_panel`; turning it off drops what's shown.
    public var isEnabled = true {
        didSet { if !isEnabled { current = nil } }
    }
    @ObservationIgnored private let now: () -> Date

    public init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// Offers a newly arrived code unless it's a link, old mail announced late (after sleep, say), or Letterbox is in front.
    public func arrived(_ arrival: ArrivedSignIn, letterboxActive: Bool) {
        guard isEnabled, !letterboxActive, case .code(let code) = arrival.signIn else { return }
        let date = now()
        guard date.timeIntervalSince(arrival.message.date) < Self.maxMessageAge else { return }
        if let current, current.message.date > arrival.message.date, current.message.id != arrival.message.id { return }
        current = Offer(message: arrival.message, code: code, shownAt: date)
    }

    public func set(_ status: Status) {
        current?.status = status
        if status == .filled { current?.filledAt = now() }
    }

    /// When the offer should go of its own accord.
    public var deadline: Date? {
        guard let current else { return nil }
        if let filledAt = current.filledAt { return filledAt.addingTimeInterval(Self.filledFor) }
        return current.shownAt.addingTimeInterval(Self.lifetime)
    }

    /// Drops the offer once its deadline has passed.
    public func expire() {
        if let deadline, now() >= deadline { current = nil }
    }

    public func dismiss() {
        current = nil
    }

    /// The same code was copied somewhere else in Letterbox, so the panel has done its job.
    public func copiedElsewhere(_ text: String) {
        if current?.code == text { current = nil }
    }

    public func letterboxActivated() {
        current = nil
    }
}

/// What Fill does, given the Mac's state when it's clicked.
public enum FillDecision {
    public enum Field: Equatable, Sendable {
        case editable, notEditable, unknown
    }

    public enum Action: Equatable, Sendable {
        case type
        case copy(askPermission: Bool)
        case askForField
    }

    public static func action(trusted: Bool, askedForPermission: Bool, secureInput: Bool, field: Field) -> Action {
        guard trusted else { return .copy(askPermission: !askedForPermission) }
        if secureInput { return .copy(askPermission: false) }
        return field == .notEditable ? .askForField : .type
    }

    static let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    static let unknownRoles: Set<String> = ["AXWindow", "AXApplication", "AXGroup", "AXUnknown", "AXScrollArea", "AXSplitGroup"]

    /// Reads the focused element's role, and for a vague one whether its value can be set; browsers that haven't built their tree answer with a window, a group or nothing.
    public static func field(role: String?, subrole: String?, editable: Bool?) -> Field {
        guard let role else { return .unknown }
        if editableRoles.contains(role) || subrole == "AXSecureTextField" { return .editable }
        guard unknownRoles.contains(role) else { return .notEditable }
        return editable == true ? .editable : .unknown
    }
}
