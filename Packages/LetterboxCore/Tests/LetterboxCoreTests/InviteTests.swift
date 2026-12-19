import Foundation
import Testing
@testable import LetterboxCore

private let adelaide = TimeZone(identifier: "Australia/Adelaide")!
private let english = Locale(identifier: "en_AU")

func ics(_ event: String, method: String = "REQUEST", extra: String = "") -> String {
    "BEGIN:VCALENDAR\r\nPRODID:-//Example//Calendar//EN\r\nVERSION:2.0\r\nMETHOD:\(method)\r\n\(extra)BEGIN:VEVENT\r\n\(event)\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
}

struct ICalendarTests {
    @Test func readsAnInviteWithAnIANAZone() throws {
        let text = ics("""
        DTSTART;TZID=Australia/Adelaide:20261222T100000\r
        DTEND;TZID=Australia/Adelaide:20261222T110000\r
        UID:plan-1@calendar.example\r
        SUMMARY:Sprint planning\\, week 52\r
        LOCATION:Room 4\\nLevel 2\r
        ORGANIZER;CN="Mia Torres":mailto:mia@studio.example\r
        ATTENDEE;CN=Robin Ash;PARTSTAT=NEEDS-ACTION;RSVP=TRUE:mailto:robin@studio.example\r
        ATTENDEE;CN=Sam Lee;PARTSTAT=ACCEPTED:mailto:sam@studio.example\r
        DESCRIPTION:A long description that goes on and on and is folded over\r
          two lines\r
        RRULE:FREQ=WEEKLY;BYDAY=TU\r
        SEQUENCE:0\r
        BEGIN:VALARM\r
        TRIGGER:-PT10M\r
        SUMMARY:Alarm\r
        END:VALARM
        """)
        let invite = try #require(ICalendar.invite(text, defaultTimeZone: adelaide))
        #expect(invite.method == "REQUEST")
        #expect(invite.summary == "Sprint planning, week 52")
        #expect(invite.location == "Room 4\nLevel 2")
        #expect(invite.start == Date.at("2026-12-21T23:30:00Z"))
        #expect(invite.end == Date.at("2026-12-22T00:30:00Z"))
        #expect(invite.organizer?.displayName == "Mia Torres")
        #expect(invite.attendees.count == 2)
        #expect(invite.attendees.last?.status == "ACCEPTED")
        #expect(invite.repeats == "WEEKLY")
        #expect(!invite.isUpdate && !invite.isCancelled)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = adelaide
        #expect(invite.when(calendar: calendar, locale: english).replacingOccurrences(of: "\u{202F}", with: " ") == "Tue, 22 Dec · 10:00 am – 11:00 am")
    }

    @Test func readsUTCAllDayAndDurations() throws {
        let utc = try #require(ICalendar.invite(ics("DTSTART:20261222T013000Z\r\nDURATION:PT45M\r\nSUMMARY:Call"), defaultTimeZone: adelaide))
        #expect(utc.start == Date.at("2026-12-22T01:30:00Z"))
        #expect(utc.end == Date.at("2026-12-22T02:15:00Z"))
        let allDay = try #require(ICalendar.invite(ics("DTSTART;VALUE=DATE:20261224\r\nDTEND;VALUE=DATE:20261225\r\nSUMMARY:Christmas Eve"), defaultTimeZone: adelaide))
        #expect(allDay.allDay)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = adelaide
        #expect(allDay.when(calendar: calendar, locale: english) == "Thu, 24 Dec · all day")
        let floating = try #require(ICalendar.invite(ics("DTSTART:20261222T090000\r\nSUMMARY:Local"), defaultTimeZone: adelaide))
        #expect(floating.start == Date.at("2026-12-21T22:30:00Z"))
        #expect(ICalendar.invite(ics("SUMMARY:No start"), defaultTimeZone: adelaide) == nil)
    }

    @Test func readsWindowsZonesAndVTimezoneRules() throws {
        let windows = try #require(ICalendar.invite(ics("DTSTART;TZID=Cen. Australia Standard Time:20261222T100000\r\nSUMMARY:Outlook"), defaultTimeZone: .gmt))
        #expect(windows.start == Date.at("2026-12-21T23:30:00Z"))
        let zone = """
        BEGIN:VTIMEZONE\r
        TZID:Harbour Time\r
        BEGIN:STANDARD\r
        DTSTART:16010101T030000\r
        TZOFFSETFROM:+1030\r
        TZOFFSETTO:+0930\r
        RRULE:FREQ=YEARLY;BYDAY=1SU;BYMONTH=4\r
        END:STANDARD\r
        BEGIN:DAYLIGHT\r
        DTSTART:16010101T020000\r
        TZOFFSETFROM:+0930\r
        TZOFFSETTO:+1030\r
        RRULE:FREQ=YEARLY;BYDAY=1SU;BYMONTH=10\r
        END:DAYLIGHT\r
        END:VTIMEZONE\r

        """
        let summer = try #require(ICalendar.invite(ics("DTSTART;TZID=Harbour Time:20261222T100000\r\nSUMMARY:Summer", extra: zone), defaultTimeZone: .gmt))
        #expect(summer.start == Date.at("2026-12-21T23:30:00Z"))
        let winter = try #require(ICalendar.invite(ics("DTSTART;TZID=Harbour Time:20260615T100000\r\nSUMMARY:Winter", extra: zone), defaultTimeZone: .gmt))
        #expect(winter.start == Date.at("2026-06-15T00:30:00Z"))
    }

    @Test func cancellationsUpdatesAndReplies() throws {
        let cancelled = try #require(ICalendar.invite(ics("DTSTART:20261222T013000Z\r\nUID:x\r\nSEQUENCE:2\r\nSUMMARY:Call", method: "CANCEL")))
        #expect(cancelled.isCancelled && !cancelled.isUpdate)
        let updated = try #require(ICalendar.invite(ics("DTSTART:20261222T013000Z\r\nUID:x\r\nSEQUENCE:1\r\nSUMMARY:Call")))
        #expect(updated.isUpdate)
        let reply = try #require(ICalendar.invite(ics("DTSTART:20261222T013000Z\r\nUID:x\r\nATTENDEE;CN=Sam Lee;PARTSTAT=ACCEPTED:mailto:sam@studio.example\r\nSUMMARY:Call", method: "REPLY")))
        #expect(reply.isReply)
    }

    @Test func findsClashesWithOtherCachedInvites() throws {
        func message(_ id: String, _ invite: Invite?) -> CachedMessage {
            var message = CachedMessage(accountID: "work", message: GmailMessage(id: id, threadId: id, labelIds: ["INBOX"], snippet: "", internalDate: "0"))
            message.invite = invite
            return message
        }
        let start = Date.at("2026-12-22T00:00:00Z")
        let mine = Invite(uid: "a", summary: "Planning", start: start, end: start.addingTimeInterval(3600))
        let overlapping = Invite(uid: "b", summary: "Design review", start: start.addingTimeInterval(1800), end: start.addingTimeInterval(5400))
        var olderCopy = overlapping
        olderCopy.summary = "Design review (old)"
        var cancelled = Invite(uid: "c", summary: "Cancelled", start: start, end: start.addingTimeInterval(3600))
        cancelled.method = "CANCEL"
        let later = Invite(uid: "d", summary: "Lunch", start: start.addingTimeInterval(3600), end: start.addingTimeInterval(7200))
        var allDay = Invite(uid: "e", summary: "Holiday", start: start, end: start.addingTimeInterval(86400))
        allDay.allDay = true
        var newer = overlapping
        newer.sequence = 1
        let others = [message("m", mine), message("b0", olderCopy), message("b1", newer), message("c", cancelled), message("d", later), message("e", allDay), message("a2", mine)]
        #expect(mine.clashes(in: others, excluding: "m").map(\.summary) == ["Design review"])
    }

    @Test func theMIMEWalkKeepsCalendarParts() {
        let calendar = ics("DTSTART:20261222T013000Z\r\nSUMMARY:Call")
        let payload = GmailPart(mimeType: "multipart/mixed", parts: [
            GmailPart(mimeType: "multipart/alternative", parts: [
                GmailPart(mimeType: "text/plain", body: GmailBody(size: 2, data: Data("hi".utf8).base64URLEncoded)),
                GmailPart(mimeType: "text/calendar", headers: [GmailHeader(name: "Content-Type", value: "text/calendar; charset=UTF-8; method=REQUEST")], body: GmailBody(size: calendar.utf8.count, data: Data(calendar.utf8).base64URLEncoded)),
            ]),
            GmailPart(partId: "2", mimeType: "application/ics", filename: "invite.ics", body: GmailBody(attachmentId: "att-1", size: 10)),
        ])
        let content = MessageContent(payload: payload)
        #expect(content.calendar == calendar)
        #expect(content.text == "hi")
        #expect(content.attachments.map(\.filename) == ["invite.ics"])
        let only = MessageContent(payload: GmailPart(mimeType: "multipart/mixed", parts: [GmailPart(partId: "1", mimeType: "application/ics", filename: "invite.ics", body: GmailBody(attachmentId: "att-1", size: 10))]))
        #expect(only.pendingCalendar?.attachmentID == "att-1")
    }

    @Test func likelyInviteSubjects() {
        #expect(Invites.isLikely(subject: "Invitation: Planning @ Tue 22 Dec 2026 10am - 11am (ACDT)"))
        #expect(Invites.isLikely(subject: "Updated invitation: Planning"))
        #expect(Invites.isLikely(subject: "Canceled event: Planning"))
        #expect(!Invites.isLikely(subject: "Your invitation to save 20%"))
    }
}

struct InviteLoadingTests {
    @Test func fetchingABodyStoresTheInviteAndKeepsItAcrossARewrite() async throws {
        let server = FakeGmailServer()
        let client = fakeAccount(server)
        let start = Date.now.addingTimeInterval(86400)
        func stamp(_ date: Date) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .gmt
            formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
            return formatter.string(from: date)
        }
        var first = FakeGmailServer.Message(id: "i1", subject: "Invitation: Planning", text: "Join us")
        first.calendar = ics("DTSTART:\(stamp(start))\r\nDTEND:\(stamp(start.addingTimeInterval(3600)))\r\nUID:one\r\nSUMMARY:Planning")
        var second = FakeGmailServer.Message(id: "i2", subject: "Invitation: Review", text: "Join us")
        second.calendar = ics("DTSTART:\(stamp(start.addingTimeInterval(1800)))\r\nDTEND:\(stamp(start.addingTimeInterval(5400)))\r\nUID:two\r\nSUMMARY:Review")
        server.seed([first, second], to: "me@example.com")
        let cache = try MailCache.inMemory()
        for id in ["i1", "i2"] {
            try cache.replaceThread(try await client.thread(id: id, format: .metadata), for: "personal")
        }
        let loader = BodyLoader(cache: cache, clients: { _ in client }, limitBytes: { 10_000_000 })
        let one = try #require(try cache.message("i1", accountID: "personal"))
        #expect(BodyLoader.wantsBody(one))
        try await loader.readAhead(one)
        let two = try #require(try cache.message("i2", accountID: "personal"))
        let loaded = try await loader.load(two, palette: .light)
        #expect(loaded.banners.invite?.summary == "Review")
        #expect(loaded.banners.clashes.map(\.summary) == ["Planning"])
        try cache.replaceThread(try await client.thread(id: "i1", format: .metadata), for: "personal")
        let stored = try #require(try cache.message("i1", accountID: "personal")?.invite)
        #expect(stored.uid == "one")
        #expect(abs(stored.start.timeIntervalSince(start)) < 1)
        let file = try await loader.inviteFile(for: one)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("UID:one"))
    }
}

struct CacheJSONDateTests {
    @Test func readsDatesInBothStoredForms() throws {
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        let grdb = try JSONEncoder.millis.encode([date])
        let plain = try JSONEncoder().encode([date])
        for data in [grdb, plain] {
            let read = try CachedMessage.decoder.decode([Date].self, from: data)
            #expect(abs(read[0].timeIntervalSince(date)) < 0.001)
        }
    }
}

private extension JSONEncoder {
    static var millis: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }
}
