import Foundation
import SwiftSoup

/// What an order email's body says: schema.org `Order` and `ParcelDelivery` markup first, then plain phrases.
public struct OrderReading: Sendable, Equatable {
    /// The body carries schema.org order markup.
    public var structured = false
    public var kind: LensEvent.Kind?
    public var merchant: String?
    public var number: String?
    public var items: [String] = []
    public var arrives: Date?
    public var trackingURL: String?
    public var orderURL: String?
    public var carrier: String?

    public init() {}

    public var isEmpty: Bool {
        !structured && kind == nil && number == nil && items.isEmpty && arrives == nil && trackingURL == nil && orderURL == nil
    }
}

public enum OrderReader {
    /// Reads a fetched body; `date` is the message's, for "Arriving Thursday".
    public static func read(html: String?, text: String?, date: Date, calendar: Calendar = .current) -> OrderReading {
        var reading = OrderReading()
        if let html {
            for node in jsonLD(html) + microdata(html) { apply(node, to: &reading, calendar: calendar) }
        }
        let plain = CodeDetector.text(html: html, text: text)
        if reading.number == nil { reading.number = OrderLens.orderNumber(in: plain) }
        if reading.arrives == nil { reading.arrives = arrival(in: plain, date: date, calendar: calendar) }
        if let html {
            let links = links(in: html)
            if reading.trackingURL == nil { reading.trackingURL = links.first { isTrackingLabel($0.label) }?.href }
            if reading.orderURL == nil { reading.orderURL = links.first { isOrderLabel($0.label) }?.href }
        }
        return reading
    }

    /// The message's order event with the body folded in; mail the subject didn't show as an order counts only with markup.
    public static func enrich(_ event: LensEvent?, with reading: OrderReading, fromAddress: String, fromName: String) -> LensEvent? {
        if let event, event.lens != .orders { return event }
        guard event != nil || reading.structured else { return event }
        let domain = OrderLens.registrableDomain(String(fromAddress.lowercased().split(separator: "@").last ?? ""))
        var info = event?.order ?? OrderInfo(merchant: OrderLens.merchant(name: fromName, domain: domain), domain: domain)
        if reading.structured, let merchant = reading.merchant, !merchant.isEmpty { info.merchant = merchant }
        info.number = reading.structured ? reading.number ?? info.number : info.number ?? reading.number
        if !reading.items.isEmpty, reading.structured || info.items.isEmpty { info.items = reading.items }
        info.arrives = reading.arrives ?? info.arrives
        info.trackingURL = reading.trackingURL ?? info.trackingURL
        info.orderURL = reading.orderURL ?? info.orderURL
        info.carrier = reading.carrier ?? info.carrier
        info.fromBody = true
        let kind = (reading.structured ? reading.kind : nil) ?? event?.kind ?? .ordered
        return OrderLens.event(kind: kind, info: info)
    }

    // MARK: schema.org

    nonisolated(unsafe) private static let script = /(?is)<script[^>]*type\s*=\s*["']?application\/ld\+json["']?[^>]*>(.*?)<\/script\s*>/

    /// Every object in the page's JSON-LD blocks, `@graph` and arrays flattened.
    static func jsonLD(_ html: String) -> [[String: Any]] {
        var nodes: [[String: Any]] = []
        for match in html.matches(of: script) {
            let json = String(match.1).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]) else { continue }
            nodes += flatten(value)
        }
        return nodes
    }

    private static func flatten(_ value: Any) -> [[String: Any]] {
        if let array = value as? [Any] { return array.flatMap(flatten) }
        guard let object = value as? [String: Any] else { return [] }
        if let graph = object["@graph"] { return flatten(graph) }
        return [object]
    }

    /// Top-level microdata items as JSON-LD-shaped objects.
    static func microdata(_ html: String) -> [[String: Any]] {
        guard html.range(of: "itemscope", options: .caseInsensitive) != nil, html.range(of: #"schema\.org/(Order|ParcelDelivery)"#, options: [.regularExpression, .caseInsensitive]) != nil,
              let document = try? SwiftSoup.parse(html), let scopes = try? document.select("[itemscope]").array() else { return [] }
        return scopes.filter { !$0.hasAttr("itemprop") }.map(item)
    }

    private static func item(_ scope: Element) -> [String: Any] {
        var object: [String: Any] = [:]
        if let type = try? scope.attr("itemtype"), !type.isEmpty { object["@type"] = type }
        guard let props = try? scope.select("[itemprop]").array() else { return object }
        for prop in props where nearestScope(prop) === scope {
            let value: Any = prop.hasAttr("itemscope") ? item(prop) : propertyValue(prop)
            for name in ((try? prop.attr("itemprop")) ?? "").split(separator: " ").map(String.init) {
                if let existing = object[name] {
                    object[name] = (existing as? [Any] ?? [existing]) + [value]
                } else {
                    object[name] = value
                }
            }
        }
        return object
    }

    private static func nearestScope(_ element: Element) -> Element? {
        var parent = element.parent()
        while let current = parent {
            if current.hasAttr("itemscope") { return current }
            parent = current.parent()
        }
        return nil
    }

    private static func propertyValue(_ element: Element) -> String {
        for attribute in ["content", "href", "src", "datetime"] where element.hasAttr(attribute) {
            if let value = try? element.attr(attribute) { return value }
        }
        return ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func types(_ node: [String: Any]) -> [String] {
        let raw = (node["@type"] as? [Any])?.compactMap { $0 as? String } ?? [(node["@type"] as? String) ?? ""]
        return raw.map { String($0.split(separator: "/").last ?? "").lowercased() }
    }

    private static func string(_ value: Any?) -> String? {
        if let text = value as? String { return text.isEmpty ? nil : text }
        if let number = value as? NSNumber { return number.stringValue }
        if let array = value as? [Any] { return array.lazy.compactMap { string($0) }.first }
        return nil
    }

    private static func objects(_ value: Any?) -> [[String: Any]] {
        if let array = value as? [Any] { return array.compactMap { $0 as? [String: Any] } }
        return (value as? [String: Any]).map { [$0] } ?? []
    }

    private static func name(_ value: Any?) -> String? {
        if let object = objects(value).first { return string(object["name"]) }
        return string(value)
    }

    private static func apply(_ node: [String: Any], to reading: inout OrderReading, calendar: Calendar) {
        let kinds = types(node)
        if kinds.contains("order") { order(node, into: &reading, calendar: calendar) }
        if kinds.contains("parceldelivery") { delivery(node, into: &reading, calendar: calendar) }
    }

    private static func order(_ node: [String: Any], into reading: inout OrderReading, calendar: Calendar) {
        reading.structured = true
        reading.number = reading.number ?? string(node["orderNumber"])
        reading.merchant = reading.merchant ?? name(node["merchant"]) ?? name(node["seller"])
        if let status = string(node["orderStatus"]), let kind = kind(status) { reading.kind = kind }
        if reading.items.isEmpty {
            var items: [String] = []
            for entry in objects(node["orderedItem"]) {
                if let name = types(entry).contains("orderitem") ? name(entry["orderedItem"]) : string(entry["name"]) { items.append(name) }
            }
            for offer in objects(node["acceptedOffer"]) {
                if let name = name(offer["itemOffered"]) { items.append(name) }
            }
            reading.items = unique(items)
        }
        reading.orderURL = reading.orderURL ?? secure(string(node["url"]))
            ?? objects(node["potentialAction"]).lazy.compactMap { secure(string($0["url"]) ?? string($0["target"])) }.first
        for delivery in objects(node["orderDelivery"]) { self.delivery(delivery, into: &reading, calendar: calendar) }
    }

    private static func delivery(_ node: [String: Any], into reading: inout OrderReading, calendar: Calendar) {
        reading.structured = true
        if let date = (string(node["expectedArrivalUntil"]) ?? string(node["expectedArrivalFrom"])).flatMap({ OrderDates.iso($0, calendar: calendar) }) { reading.arrives = date }
        reading.trackingURL = reading.trackingURL ?? secure(string(node["trackingUrl"]))
        reading.carrier = reading.carrier ?? name(node["carrier"]) ?? name(node["provider"])
        if reading.items.isEmpty { reading.items = unique(objects(node["itemShipped"]).compactMap { string($0["name"]) }) }
        if let status = name(node["deliveryStatus"]).flatMap(kind) { reading.kind = status }
        for order in objects(node["partOfOrder"]) { self.order(order, into: &reading, calendar: calendar) }
    }

    /// schema.org `OrderStatus` values, by their last path component.
    static func kind(_ status: String) -> LensEvent.Kind? {
        switch String(status.split(separator: "/").last ?? "").lowercased() {
        case "orderprocessing", "orderpaymentdue": .ordered
        case "orderintransit", "orderpickupavailable": .shipped
        case "orderdelivered": .delivered
        case "ordercancelled": .cancelled
        case "orderreturned": .refunded
        default: nil
        }
    }

    private static func unique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private static func secure(_ url: String?) -> String? {
        guard let url, url.lowercased().hasPrefix("https://") else { return nil }
        return url
    }

    // MARK: Plain text

    nonisolated(unsafe) private static let arrivalPhrase = /(?i)\b(?:arriving|arrives|estimated delivery(?: date)?|expected delivery(?: date)?|estimated arrival|delivery (?:date|estimate|by)|expected (?:by|on))\s*(?:on|by|:|-)?\s*([^\n.;|]{3,40})/

    static func arrival(in text: String, date: Date, calendar: Calendar) -> Date? {
        for match in text.matches(of: arrivalPhrase) {
            if let day = OrderDates.parse(String(match.1), relativeTo: date, calendar: calendar) { return day }
        }
        return nil
    }

    nonisolated(unsafe) private static let anchor = /(?is)<a\b[^>]*?\bhref\s*=\s*(["'])(.*?)\1[^>]*>(.*?)<\/a\s*>/

    static func links(in html: String) -> [(href: String, label: String)] {
        html.matches(of: anchor).compactMap { match in
            let href = CodeDetector.decodeEntities(String(match.2))
            guard href.lowercased().hasPrefix("https://") else { return nil }
            let label = CodeDetector.decodeEntities(SearchText.strip(String(match.3))).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return (href, label)
        }
    }

    static func isTrackingLabel(_ label: String) -> Bool {
        label.range(of: #"^(track|tracking)\b|\btrack (your |my |this )?(package|parcel|order|shipment|delivery)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func isOrderLabel(_ label: String) -> Bool {
        label.range(of: #"\b(view|see|manage|check) (your |my )?order\b|\border (details|status)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
