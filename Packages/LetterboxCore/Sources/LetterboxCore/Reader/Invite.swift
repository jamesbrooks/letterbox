import Foundation

/// A calendar invite read from a message's `text/calendar` part.
public struct Invite: Codable, Sendable, Hashable {
    public struct Person: Codable, Sendable, Hashable {
        public var name: String?
        public var address: String?
        /// ACCEPTED, DECLINED, TENTATIVE or NEEDS-ACTION, for attendees.
        public var status: String?

        public var displayName: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? address ?? "Someone" }
    }

    /// REQUEST, CANCEL, REPLY, PUBLISH or nil.
    public var method: String?
    public var uid: String?
    public var summary: String
    public var start: Date
    public var end: Date?
    public var allDay = false
    public var location: String?
    public var organizer: Person?
    public var attendees: [Person] = []
    /// The RRULE's FREQ, such as WEEKLY, when the event repeats.
    public var repeats: String?
    public var sequence = 0
    public var status: String?
    /// The calendar text itself, for opening in Calendar when there's no `.ics` attachment; dropped when large.
    public var ics: String?

    public var isCancelled: Bool { method == "CANCEL" || status == "CANCELLED" }
    public var isReply: Bool { method == "REPLY" }
    public var isUpdate: Bool { !isCancelled && !isReply && sequence > 0 }

    /// All-day events end at the next midnight; events without an end last an hour.
    public var effectiveEnd: Date {
        if let end, end > start { return end }
        return start.addingTimeInterval(allDay ? 86400 : 3600)
    }

    public func overlaps(_ other: Invite) -> Bool {
        start < other.effectiveEnd && other.start < effectiveEnd
    }

    /// "Tue, 22 Dec · 10:00 am – 11:00 am", "Thu, 24 Dec · all day", in the locale's own day format.
    public func when(calendar: Calendar = .current, locale: Locale = .current) -> String {
        let day = DateFormatter()
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        day.locale = locale
        day.setLocalizedDateFormatFromTemplate("EEEdMMM")
        if allDay {
            let last = effectiveEnd.addingTimeInterval(-1)
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: start), to: calendar.startOfDay(for: last)).day ?? 0
            return days > 0 ? "\(day.string(from: start)) – \(day.string(from: last)) · all day" : "\(day.string(from: start)) · all day"
        }
        let time = DateFormatter()
        time.calendar = calendar
        time.timeZone = calendar.timeZone
        time.locale = locale
        time.timeStyle = .short
        time.dateStyle = .none
        let end = effectiveEnd
        if calendar.isDate(start, inSameDayAs: end) {
            return "\(day.string(from: start)) · \(time.string(from: start)) – \(time.string(from: end))"
        }
        return "\(day.string(from: start)) · \(time.string(from: start)) – \(day.string(from: end)) · \(time.string(from: end))"
    }

    /// Other cached invites at the same time: not cancelled, not replies, not all-day, not this event; one per event, its newest copy.
    public func clashes(in others: [CachedMessage], excluding messageID: String) -> [Invite] {
        guard !isCancelled, !isReply, !allDay else { return [] }
        var newest: [String: (Invite, Date)] = [:]
        for message in others where message.messageID != messageID {
            guard let other = message.invite, !other.isReply else { continue }
            let key = other.uid ?? message.id
            if key == uid { continue }
            if let kept = newest[key], (kept.0.sequence, kept.1) >= (other.sequence, message.date) { continue }
            newest[key] = (other, message.date)
        }
        return newest.values.map(\.0).filter { !$0.isCancelled && !$0.allDay && overlaps($0) }.sorted { $0.start < $1.start }
    }
}

/// A small RFC 5545 reader: unfolding, properties with parameters, the first VEVENT and the VTIMEZONEs it needs.
public enum ICalendar {
    struct Property {
        var name: String
        var parameters: [String: String]
        var value: String
    }

    public static func invite(_ text: String, defaultTimeZone: TimeZone = .current) -> Invite? {
        let properties = lines(text)
        var method: String?
        var event: [Property] = []
        var zones: [String: [ZoneRule]] = [:]
        var stack: [String] = []
        var zoneID: String?
        var rule: [Property] = []
        var seenEvent = false
        for property in properties {
            switch property.name {
            case "BEGIN":
                stack.append(property.value.uppercased())
                if property.value.uppercased() == "STANDARD" || property.value.uppercased() == "DAYLIGHT" { rule = [] }
                continue
            case "END":
                let ending = property.value.uppercased()
                if ending == "VEVENT" { seenEvent = true }
                if ending == "STANDARD" || ending == "DAYLIGHT", let zoneID, let parsed = ZoneRule(rule, daylight: ending == "DAYLIGHT") { zones[zoneID, default: []].append(parsed) }
                if ending == "VTIMEZONE" { zoneID = nil }
                if let index = stack.lastIndex(of: ending) { stack.removeSubrange(index...) }
                continue
            default: break
            }
            switch stack.last {
            case "VCALENDAR": if property.name == "METHOD" { method = property.value.uppercased() }
            case "VEVENT": if !seenEvent { event.append(property) }
            case "VTIMEZONE": if property.name == "TZID" { zoneID = property.value }
            case "STANDARD", "DAYLIGHT": rule.append(property)
            default: break
            }
        }
        func first(_ name: String) -> Property? { event.first { $0.name == name } }
        guard let startProperty = first("DTSTART"), let start = date(startProperty, zones: zones, defaultTimeZone: defaultTimeZone) else { return nil }
        var invite = Invite(method: method, uid: first("UID")?.value, summary: first("SUMMARY").map { unescape($0.value) } ?? "", start: start.date)
        invite.allDay = start.allDay
        if let endProperty = first("DTEND") {
            invite.end = date(endProperty, zones: zones, defaultTimeZone: defaultTimeZone)?.date
        } else if let duration = first("DURATION").flatMap({ Self.duration($0.value) }) {
            invite.end = start.date.addingTimeInterval(duration)
        }
        invite.location = first("LOCATION").map { unescape($0.value) }.flatMap { $0.isEmpty ? nil : $0 }
        invite.organizer = first("ORGANIZER").map(person)
        invite.attendees = event.filter { $0.name == "ATTENDEE" }.map(person)
        invite.repeats = first("RRULE").map { rule in
            rule.value.split(separator: ";").first { $0.uppercased().hasPrefix("FREQ=") }.map { String($0.dropFirst(5)).uppercased() } ?? "YES"
        }
        invite.sequence = first("SEQUENCE").flatMap { Int($0.value.trimmingCharacters(in: .whitespaces)) } ?? 0
        invite.status = first("STATUS")?.value.uppercased()
        invite.ics = text.utf8.count <= 64_000 ? text : nil
        return invite
    }

    /// Unfolded content lines split into name, parameters and value.
    static func lines(_ text: String) -> [Property] {
        let unfolded = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n ", with: "").replacingOccurrences(of: "\n\t", with: "")
        return unfolded.split(separator: "\n").compactMap { line in
            var quoted = false
            guard let colon = line.firstIndex(where: { character in
                if character == "\"" { quoted.toggle() }
                return character == ":" && !quoted
            }) else { return nil }
            let head = line[..<colon].split(separator: ";", omittingEmptySubsequences: false)
            guard let name = head.first?.uppercased(), !name.isEmpty else { return nil }
            var parameters: [String: String] = [:]
            for parameter in head.dropFirst() {
                let pair = parameter.split(separator: "=", maxSplits: 1)
                guard pair.count == 2 else { continue }
                parameters[pair[0].uppercased()] = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
            return Property(name: name, parameters: parameters, value: String(line[line.index(after: colon)...]))
        }
    }

    static func unescape(_ value: String) -> String {
        var result = ""
        var escaping = false
        for character in value {
            if escaping {
                result.append(character == "n" || character == "N" ? "\n" : character)
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                result.append(character)
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func person(_ property: Property) -> Invite.Person {
        let value = property.value
        let address = value.lowercased().hasPrefix("mailto:") ? String(value.dropFirst(7)) : (value.contains("@") ? value : nil)
        return Invite.Person(name: property.parameters["CN"].map(unescape), address: address, status: property.parameters["PARTSTAT"]?.uppercased())
    }

    // MARK: Dates

    static func date(_ property: Property, zones: [String: [ZoneRule]], defaultTimeZone: TimeZone) -> (date: Date, allDay: Bool)? {
        let value = property.value.trimmingCharacters(in: .whitespaces)
        guard let match = value.wholeMatch(of: /(\d{4})(\d{2})(\d{2})(?:T(\d{2})(\d{2})(\d{2})?(Z)?)?/) else { return nil }
        var components = DateComponents(year: Int(match.1), month: Int(match.2), day: Int(match.3))
        let allDay = match.4 == nil || property.parameters["VALUE"]?.uppercased() == "DATE"
        var calendar = Calendar(identifier: .gregorian)
        if allDay {
            calendar.timeZone = defaultTimeZone
            return calendar.date(from: components).map { ($0, true) }
        }
        components.hour = match.4.flatMap { Int($0) }
        components.minute = match.5.flatMap { Int($0) }
        components.second = match.6.flatMap { Int($0) } ?? 0
        if match.7 != nil {
            calendar.timeZone = TimeZone(identifier: "UTC")!
        } else if let tzid = property.parameters["TZID"] {
            if let zone = timeZone(named: tzid) {
                calendar.timeZone = zone
            } else if let rules = zones[tzid], !rules.isEmpty {
                calendar.timeZone = TimeZone(identifier: "UTC")!
                guard let wall = calendar.date(from: components) else { return nil }
                return (wall.addingTimeInterval(-TimeInterval(ZoneRule.offset(at: components, rules: rules))), false)
            } else {
                calendar.timeZone = defaultTimeZone
            }
        } else {
            calendar.timeZone = defaultTimeZone
        }
        return calendar.date(from: components).map { ($0, false) }
    }

    /// Windows zone names Outlook and Exchange use, for the zones likely in James's mail.
    static let windowsZones: [String: String] = [
        "Cen. Australia Standard Time": "Australia/Adelaide", "AUS Central Standard Time": "Australia/Darwin", "AUS Eastern Standard Time": "Australia/Sydney",
        "E. Australia Standard Time": "Australia/Brisbane", "W. Australia Standard Time": "Australia/Perth", "Tasmania Standard Time": "Australia/Hobart",
        "New Zealand Standard Time": "Pacific/Auckland", "GMT Standard Time": "Europe/London", "Greenwich Standard Time": "Atlantic/Reykjavik",
        "W. Europe Standard Time": "Europe/Berlin", "Romance Standard Time": "Europe/Paris", "Central Europe Standard Time": "Europe/Budapest",
        "Eastern Standard Time": "America/New_York", "Central Standard Time": "America/Chicago", "Mountain Standard Time": "America/Denver",
        "Pacific Standard Time": "America/Los_Angeles", "Singapore Standard Time": "Asia/Singapore", "Tokyo Standard Time": "Asia/Tokyo",
        "India Standard Time": "Asia/Kolkata", "China Standard Time": "Asia/Shanghai", "UTC": "UTC", "Coordinated Universal Time": "UTC",
    ]

    static func timeZone(named name: String) -> TimeZone? {
        let trimmed = name.trimmingCharacters(in: CharacterSet(charactersIn: "/\" "))
        if trimmed.contains("/") || trimmed == "UTC" || trimmed == "GMT", let zone = TimeZone(identifier: trimmed) { return zone }
        return windowsZones[trimmed].flatMap(TimeZone.init(identifier:))
    }

    static func duration(_ value: String) -> TimeInterval? {
        guard let match = value.wholeMatch(of: /([+-])?P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?/) else { return nil }
        let parts = [match.2, match.3, match.4, match.5, match.6].map { $0.flatMap { Double($0) } ?? 0 }
        let seconds = parts[0] * 604800 + parts[1] * 86400 + parts[2] * 3600 + parts[3] * 60 + parts[4]
        return match.1 == "-" ? -seconds : seconds
    }
}

/// One STANDARD or DAYLIGHT block of a VTIMEZONE: when it starts each year and the offset it brings.
struct ZoneRule {
    var offsetFrom: Int
    var offsetTo: Int
    var start: DateComponents
    var month: Int?
    /// Which weekday of the month: 1 for the first, -1 for the last.
    var ordinal: Int?
    var weekday: Int?

    init?(_ properties: [ICalendar.Property], daylight: Bool) {
        func value(_ name: String) -> String? { properties.first { $0.name == name }?.value }
        guard let to = value("TZOFFSETTO").flatMap(Self.offset), let begins = value("DTSTART"),
              let match = begins.wholeMatch(of: /(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})?/) else { return nil }
        offsetTo = to
        offsetFrom = value("TZOFFSETFROM").flatMap(Self.offset) ?? to
        start = DateComponents(year: Int(match.1), month: Int(match.2), day: Int(match.3), hour: Int(match.4), minute: Int(match.5), second: match.6.flatMap { Int($0) } ?? 0)
        if let rule = value("RRULE") {
            for part in rule.split(separator: ";") {
                let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
                guard pair.count == 2 else { continue }
                switch pair[0].uppercased() {
                case "BYMONTH": month = Int(pair[1])
                case "BYDAY":
                    let day = pair[1].split(separator: ",").first.map(String.init) ?? ""
                    let code = String(day.suffix(2)).uppercased()
                    weekday = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"].firstIndex(of: code).map { $0 + 1 }
                    ordinal = Int(day.dropLast(2)) ?? 1
                default: break
                }
            }
        }
    }

    /// "+1030" is 37,800 seconds.
    static func offset(_ text: String) -> Int? {
        guard let match = text.trimmingCharacters(in: .whitespaces).wholeMatch(of: /([+-])(\d{2})(\d{2})(\d{2})?/) else { return nil }
        let seconds = Int(match.2)! * 3600 + Int(match.3)! * 60 + (match.4.flatMap { Int($0) } ?? 0)
        return match.1 == "-" ? -seconds : seconds
    }

    /// This rule's change in a year, as wall-clock components before the change.
    func transition(in year: Int) -> DateComponents? {
        guard let month, let weekday, let ordinal else {
            return start.year == year ? start : nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        guard let first = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
              let days = calendar.range(of: .day, in: .month, for: first)?.count else { return nil }
        let firstWeekday = calendar.component(.weekday, from: first)
        var day = 1 + (weekday - firstWeekday + 7) % 7
        if ordinal > 0 {
            day += (ordinal - 1) * 7
        } else {
            while day + 7 <= days { day += 7 }
            day += (ordinal + 1) * 7
        }
        guard day >= 1, day <= days else { return nil }
        return DateComponents(year: year, month: month, day: day, hour: start.hour, minute: start.minute, second: start.second)
    }

    /// The UTC offset in force at a wall-clock time: the rule whose latest change came before it.
    static func offset(at wall: DateComponents, rules: [ZoneRule]) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        guard let target = calendar.date(from: wall), let year = wall.year else { return rules[0].offsetTo }
        var best: (Date, Int)?
        for rule in rules {
            for candidate in [year - 1, year] {
                guard let change = rule.transition(in: candidate).flatMap(calendar.date(from:)), change <= target else { continue }
                if best.map({ change > $0.0 }) ?? true { best = (change, rule.offsetTo) }
            }
        }
        return best?.1 ?? rules.min { ($0.start.year ?? 0) < ($1.start.year ?? 0) }!.offsetFrom
    }
}
