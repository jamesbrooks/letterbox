import Foundation

public enum DayGroup: Int, CaseIterable, Sendable, Comparable {
    case today, yesterday, previous7Days, previous30Days, older
    /// Search results Gmail found beyond the cache; not a day group, but listed after them under its own header.
    case gmailResults
    /// A lens folder's groups, in place of days.
    case needsYou, waitingOnOthers, doneThisWeek, doneEarlier, otherMail
    case builds, failing, passing, assignedToYou, otherOpen
    case onTheWay, orderPlaced
    case mentioned, digests

    public var title: String {
        switch self {
        case .today: "Today"
        case .yesterday: "Yesterday"
        case .previous7Days: "Previous 7 Days"
        case .previous30Days: "Previous 30 Days"
        case .older: "Older"
        case .gmailResults: "Older results"
        case .needsYou: "Needs You"
        case .waitingOnOthers: "Waiting on Others"
        case .doneThisWeek: "Done This Week"
        case .doneEarlier: "Done Earlier"
        case .otherMail: "Other Mail"
        case .builds: "Builds"
        case .failing: "Failing"
        case .passing: "Passing"
        case .assignedToYou: "Assigned to You"
        case .otherOpen: "Other Open"
        case .onTheWay: "On the Way"
        case .orderPlaced: "Ordered"
        case .mentioned: "Mentioned"
        case .digests: "Digests"
        }
    }

    /// Today through Older, the groups a plain list uses.
    public var isDay: Bool { self <= .older }

    public static func < (lhs: DayGroup, rhs: DayGroup) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct DayGrouping: Sendable {
    public var now: Date
    public var calendar: Calendar
    public var locale: Locale

    public init(now: Date = .now, timeZone: TimeZone = .current, locale: Locale = .current) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = locale
        self.now = now
        self.calendar = calendar
        self.locale = locale
    }

    public func group(for date: Date) -> DayGroup {
        let today = calendar.startOfDay(for: now)
        if date >= today { return .today }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: today).day ?? 0
        switch days {
        case ...1: return .yesterday
        case ...7: return .previous7Days
        case ...30: return .previous30Days
        default: return .older
        }
    }

    public func sections<Item>(_ items: [Item], date: (Item) -> Date) -> [(group: DayGroup, items: [Item])] {
        let grouped = Dictionary(grouping: items) { group(for: date($0)) }
        return DayGroup.allCases.compactMap { group in grouped[group].map { (group, $0) } }
    }

    public static let lensGroups: [DayGroup] = [.needsYou, .waitingOnOthers, .assignedToYou, .mentioned, .otherOpen, .onTheWay, .orderPlaced, .failing, .passing, .doneThisWeek, .doneEarlier, .builds, .digests, .otherMail]

    public func timeLabel(for date: Date) -> String {
        timeLabeler()(date)
    }

    /// Builds the formatters once so labelling a whole list stays cheap.
    public func timeLabeler() -> (Date) -> String {
        let time = formatter { $0.dateStyle = .none; $0.timeStyle = .short }
        let weekday = formatter { $0.setLocalizedDateFormatFromTemplate("EEEE") }
        let short = formatter { $0.setLocalizedDateFormatFromTemplate("yyMd") }
        return { date in
            switch group(for: date) {
            case .today: time.string(from: date)
            case .yesterday: "Yesterday"
            case .previous7Days: weekday.string(from: date)
            default: short.string(from: date)
            }
        }
    }

    private func formatter(_ configure: (DateFormatter) -> Void) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        configure(formatter)
        return formatter
    }

    /// The next local midnight, when groups need recomputing.
    public var nextMidnight: Date {
        calendar.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0, second: 0), matchingPolicy: .nextTime) ?? now.addingTimeInterval(86400)
    }
}
