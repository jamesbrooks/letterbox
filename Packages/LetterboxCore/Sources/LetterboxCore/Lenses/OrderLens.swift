import Foundation

/// What an order email says about the order: who sold it, its number and items, when it arrives and where to follow it.
public struct OrderInfo: Codable, Sendable, Hashable {
    public var merchant: String
    /// The sender's registrable domain, such as `northwind.example`, which keys the order.
    public var domain: String
    public var number: String?
    public var items: [String] = []
    /// The latest expected arrival.
    public var arrives: Date?
    public var trackingURL: String?
    public var orderURL: String?
    public var carrier: String?
    /// The body was read for this, so a metadata rewrite keeps it.
    public var fromBody = false

    public init(merchant: String, domain: String, number: String? = nil, items: [String] = [], arrives: Date? = nil, trackingURL: String? = nil, orderURL: String? = nil, carrier: String? = nil, fromBody: Bool = false) {
        self.merchant = merchant
        self.domain = domain
        self.number = number
        self.items = items
        self.arrives = arrives
        self.trackingURL = trackingURL
        self.orderURL = orderURL
        self.carrier = carrier
        self.fromBody = fromBody
    }

    /// "Order #NW-48213".
    public var numberLine: String? { number.map { "Order #\($0)" } }

    /// The items, else the order number.
    public var summary: String {
        items.isEmpty ? numberLine ?? "Order" : items.joined(separator: ", ")
    }

    /// The newest value of each field across an order's emails, oldest first.
    public static func merged(_ infos: [OrderInfo]) -> OrderInfo? {
        guard var result = infos.last else { return nil }
        for info in infos.reversed() {
            if result.merchant.isEmpty { result.merchant = info.merchant }
            result.number = result.number ?? info.number
            if result.items.isEmpty { result.items = info.items }
            result.arrives = result.arrives ?? info.arrives
            result.trackingURL = result.trackingURL ?? info.trackingURL
            result.orderURL = result.orderURL ?? info.orderURL
            result.carrier = result.carrier ?? info.carrier
        }
        return result
    }
}

/// Shop order and delivery mail, one item per merchant and order.
public struct OrderLens: Lens {
    public var kind: LensKind { .orders }

    public init() {}

    public func event(subject: String, snippet: String, fromAddress: String) -> LensEvent? {
        event(subject: subject, snippet: snippet, fromAddress: fromAddress, fromName: "")
    }

    public func event(subject: String, snippet: String, fromAddress: String, fromName: String) -> LensEvent? {
        let sender = fromAddress.lowercased()
        guard let at = sender.lastIndex(of: "@"), !Self.isBounce(sender) else { return nil }
        let text = subject.trimmingCharacters(in: .whitespaces)
        guard text.range(of: #"^(\[[^\]]*\]\s*)?(re|fwd?|aw|tr)\s*:"#, options: [.regularExpression, .caseInsensitive]) == nil,
              text.range(of: Self.notOrders, options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        guard var (kind, item) = Self.status(subject: text) ?? Self.snippetStatus(subject: text, snippet: snippet) else { return nil }
        if kind == .ordered, !Self.saysOrdered(text), let fromSnippet = Self.snippetStatus(subject: text, snippet: snippet) { kind = fromSnippet.0 }
        let domain = Self.registrableDomain(String(sender[sender.index(after: at)...]))
        let number = Self.orderNumber(in: text) ?? Self.orderNumber(in: String(snippet.prefix(200)))
        let info = OrderInfo(merchant: Self.merchant(name: fromName, domain: domain), domain: domain, number: number, items: item.map { [$0] } ?? [])
        return Self.event(kind: kind, info: info)
    }

    static func event(kind: LensEvent.Kind, info: OrderInfo) -> LensEvent {
        LensEvent(lens: .orders, kind: kind, provider: .shop, repo: info.merchant, number: 0, title: info.items.joined(separator: ", "), order: info)
    }

    /// `order:<domain>/<number>`, else by the quoted item, else the merchant alone.
    public func key(for event: LensEvent) -> String {
        guard let order = event.order else { return "order:\(event.repo.lowercased())" }
        if let number = order.number { return "order:\(order.domain)/\(number.lowercased())" }
        if let item = order.items.first, !Self.normalized(item).isEmpty { return Self.itemKey(domain: order.domain, item: item) }
        return "order:\(order.domain)"
    }

    static func itemKey(domain: String, item: String) -> String {
        "order:\(domain)/~\(normalized(item))"
    }

    /// The newest status wins; a refund after delivery is a return, shown as cancelled.
    public func fold(_ events: [LensEvent]) -> LensFold {
        var state = LensState.ordered
        for event in events {
            if let next = Self.state(for: event.kind) { state = next }
        }
        let info = OrderInfo.merged(events.compactMap(\.order))
        return LensFold(state: state, title: info?.summary ?? events.last?.title ?? "")
    }

    static func state(for kind: LensEvent.Kind) -> LensState? {
        switch kind {
        case .ordered: .ordered
        case .shipped: .shipped
        case .outForDelivery: .outForDelivery
        case .delivered: .delivered
        case .cancelled, .refunded: .cancelled
        default: nil
        }
    }

    // MARK: Subjects

    private static let notOrders = #"delivery status notification|undeliverable|undelivered mail|\b(reservation|booking|appointment|webinar|subscription|newsletter|invitation)\b"#

    static func isBounce(_ sender: String) -> Bool {
        sender.hasPrefix("mailer-daemon") || sender.hasPrefix("postmaster@") || sender == "mailer-daemon"
    }

    nonisolated(unsafe) private static let prefixed = /^(shipped|dispatched|out for delivery|delivered|ordered|arriving [^:]{1,24}|cancell?ed|canceled|refunded|refund issued|order (?:confirmed|received|placed|shipped|delivered|cancell?ed))\s*:\s*(.+)$/.ignoresCase()
    private static let signal = #"\b(order|orders|package|parcel|shipment|delivery|item|items|purchase)\b|#\s?\d"#
    private static let phrases: [(LensEvent.Kind, String, Bool)] = [
        (.refunded, #"\brefund(ed| issued| processed| confirmation)?\b"#, true),
        (.cancelled, #"\b(cancell?ed|canceled|cancellation)\b"#, true),
        (.outForDelivery, #"\bout for delivery\b"#, false),
        (.delivered, #"\b(delivered|has arrived|was delivered)\b"#, true),
        (.shipped, #"\b(shipped|dispatched|on (its|the) way|in transit|ready for (pick ?up|collection))\b"#, true),
        (.ordered, #"\border (confirm\w*|received|placed|is confirmed|acknowledg\w*)\b|\bthanks?( you)? for (your )?(order|purchase)\b|\bwe('ve| have) received your order\b|\byour (\w+ )?order\b|\border #|\border number\b"#, false),
    ]

    /// The status and any quoted item a subject gives.
    static func status(subject: String) -> (LensEvent.Kind, String?)? {
        if let match = subject.wholeMatch(of: prefixed) {
            let word = match.1.lowercased()
            let kind: LensEvent.Kind = word.hasPrefix("ship") || word.hasPrefix("dispatch") ? .shipped
                : word.hasPrefix("out") ? .outForDelivery
                : word.hasPrefix("deliver") ? .delivered
                : word.hasPrefix("arriving") ? .shipped
                : word.hasPrefix("cancel") ? .cancelled
                : word.hasPrefix("refund") ? .refunded
                : word.hasSuffix("shipped") ? .shipped
                : word.hasSuffix("delivered") ? .delivered
                : word.contains("cancel") ? .cancelled
                : .ordered
            return (kind, item(String(match.2)))
        }
        let hasSignal = subject.range(of: signal, options: [.regularExpression, .caseInsensitive]) != nil
        for (kind, pattern, needsSignal) in phrases where !needsSignal || hasSignal {
            guard subject.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil else { continue }
            if kind == .cancelled || kind == .refunded, subject.range(of: #"\b(order|purchase|item)\b|#\s?\d"#, options: [.regularExpression, .caseInsensitive]) == nil { continue }
            return (kind, quoted(in: subject))
        }
        return nil
    }

    /// The subject itself says the order was placed, rather than only naming it.
    static func saysOrdered(_ subject: String) -> Bool {
        subject.range(of: #"\border (confirm\w*|received|placed|acknowledg\w*)|\bthanks?( you)? for|\bwe('ve| have) received|^ordered\b|\bconfirm"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// An order subject that names no status ("Your Northwind order #4471") takes it from the snippet's opening.
    static func snippetStatus(subject: String, snippet: String) -> (LensEvent.Kind, String?)? {
        guard orderNumber(in: subject) != nil, subject.range(of: #"\border\b"#, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        let head = String(snippet.prefix(120))
        for (kind, pattern, _) in phrases where kind != .ordered {
            if head.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil { return (kind, nil) }
        }
        return (.ordered, nil)
    }

    /// The item an Amazon-style subject quotes, without its quotes.
    static func item(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: " ‘’'\"“”«»").union(.whitespaces))
        return trimmed.isEmpty ? nil : trimmed
    }

    static func quoted(in subject: String) -> String? {
        guard let match = subject.firstMatch(of: /[‘"“']([^’"”']{2,})[’"”']/) else { return nil }
        return item(String(match.1))
    }

    nonisolated(unsafe) private static let numberPatterns: [Regex<(Substring, Substring)>] = [
        /(?i)\border\s*(?:number|no\.?|id|#|num)\s*:?\s*#?\s*([A-Z0-9][A-Z0-9-]{2,30})/,
        /(?i)\border\s*:\s*#?\s*([A-Z0-9][A-Z0-9-]{2,30})/,
        /(?i)\border\s+([A-Z]{0,4}-?\d[A-Z0-9-]{2,30})/,
        /\(#\s?([A-Z0-9][A-Z0-9-]{2,30})\)/,
        /#\s?(\d[A-Z0-9-]{2,30})/,
    ]

    /// `Order #123-456`, `order number: AB1234`, `(#854883)`; it holds a digit.
    static func orderNumber(in text: String) -> String? {
        for pattern in numberPatterns {
            for match in text.matches(of: pattern) {
                let value = String(match.1).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                if value.contains { $0.isASCII && $0.isNumber }, value.count >= 3 { return value }
            }
        }
        return nil
    }

    // MARK: Merchants

    private static let secondLevel: Set<String> = ["com", "co", "net", "org", "gov", "edu", "ac", "asn", "id"]

    /// `e.northwind.com.au` is `northwind.com.au`.
    static func registrableDomain(_ host: String) -> String {
        let labels = host.lowercased().split(separator: ".").map(String.init)
        guard labels.count > 2 else { return labels.joined(separator: ".") }
        let keep = labels[labels.count - 1].count == 2 && secondLevel.contains(labels[labels.count - 2]) ? 3 : 2
        return labels.suffix(keep).joined(separator: ".")
    }

    /// The From name, unless it's an address or a noreply label, else the domain's name.
    static func merchant(name: String, domain: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty, !trimmed.contains("@"), trimmed.range(of: #"^(no-?reply|notifications?|orders?|shipment-tracking)$"#, options: [.regularExpression, .caseInsensitive]) == nil {
            return trimmed
        }
        let base = domain.split(separator: ".").first.map(String.init) ?? domain
        return base.prefix(1).uppercased() + base.dropFirst()
    }

    static func normalized(_ item: String) -> String {
        item.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == " " }
            .map(String.init).joined().split(separator: " ").joined(separator: " ")
    }
}

/// Arrival dates in order mail, and how a row says them.
public enum OrderDates {
    /// "Arrives Thursday", "Arrives today", "Arrives 24 Dec", "Was due 18 Dec"; `short` gives "Arrives Thu".
    public static func arrivalLine(_ date: Date, now: Date, short: Bool = false, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        switch days {
        case ..<0: return "Was due \(dayMonth(date, calendar: calendar, locale: locale))"
        case 0: return "Arrives today"
        case 1: return "Arrives tomorrow"
        case 2...6: return "Arrives \(format(short ? "EEE" : "EEEE", date, calendar: calendar, locale: locale))"
        default: return "Arrives \(dayMonth(date, calendar: calendar, locale: locale))"
        }
    }

    static func dayMonth(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        format("d MMM", date, calendar: calendar, locale: locale)
    }

    static func format(_ template: String, _ date: Date, calendar: Calendar, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }

    private static let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    /// A day written in mail ("today", "Thursday", "Thu, 24 Dec", "December 24, 2026") on or after the mail's own day.
    public static func parse(_ text: String, relativeTo base: Date, calendar: Calendar = .current) -> Date? {
        let lower = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let start = calendar.startOfDay(for: base)
        if lower.hasPrefix("today") { return start }
        if lower.hasPrefix("tomorrow") { return calendar.date(byAdding: .day, value: 1, to: start) }
        let words = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        var day: Int?
        var month: Int?
        var year: Int?
        var weekday: Int?
        for word in words {
            if let number = Int(word.filter(\.isNumber)), word.first?.isNumber == true {
                if number > 31 { year = number } else if day == nil { day = number }
            } else if let index = months.firstIndex(where: { word.hasPrefix($0) && word.count >= 3 }) {
                month = index + 1
            } else if let index = weekdays.firstIndex(where: { $0.hasPrefix(word) && word.count >= 3 }) {
                weekday = index + 1
            }
        }
        if let day, let month {
            var components = DateComponents(year: year ?? calendar.component(.year, from: base), month: month, day: day)
            guard var date = calendar.date(from: components) else { return nil }
            if year == nil, date < calendar.date(byAdding: .day, value: -60, to: start)! {
                components.year! += 1
                date = calendar.date(from: components) ?? date
            }
            return date
        }
        if let weekday {
            let today = calendar.component(.weekday, from: start)
            return calendar.date(byAdding: .day, value: (weekday - today + 7) % 7, to: start)
        }
        return nil
    }

    /// A schema.org date or date-time; a bare date is that day in the calendar's zone.
    public static func iso(_ text: String, calendar: Calendar = .current) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.count == 10, let match = trimmed.wholeMatch(of: /(\d{4})-(\d{2})-(\d{2})/) {
            return calendar.date(from: DateComponents(year: Int(match.1), month: Int(match.2), day: Int(match.3)))
        }
        let full = ISO8601DateFormatter()
        if let date = full.date(from: trimmed) { return date }
        full.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = full.date(from: trimmed) { return date }
        if let match = trimmed.wholeMatch(of: /(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2}))?/) {
            return calendar.date(from: DateComponents(year: Int(match.1), month: Int(match.2), day: Int(match.3), hour: Int(match.4), minute: Int(match.5), second: match.6.flatMap { Int($0) } ?? 0))
        }
        return nil
    }
}
