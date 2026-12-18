import Foundation
import GRDB
import Testing
@testable import LetterboxCore

private let adelaide: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Australia/Adelaide")!
    return calendar
}()
private let english = Locale(identifier: "en_AU")

private func orderEvent(_ subject: String, snippet: String = "", from: String = "orders@northwind.example", name: String = "Northwind Supplies") -> LensEvent? {
    Lenses.event(subject: subject, snippet: snippet, fromAddress: from, fromName: name, labelIDs: ["Label_11"])
}

private func gmail(_ id: String, thread: String? = nil, labels: [String] = ["Label_11"], subject: String, snippet: String = "", from: String = "Northwind Supplies <orders@northwind.example>", date: Date) -> GmailMessage {
    var message = GmailMessage(id: id, threadId: thread ?? id, labelIds: labels, snippet: snippet, internalDate: String(Int(date.timeIntervalSince1970 * 1000)))
    message.payload = GmailPart(mimeType: "text/html", headers: [GmailHeader(name: "From", value: from), GmailHeader(name: "To", value: "me@example.com"), GmailHeader(name: "Subject", value: subject)])
    return message
}

private let orderJSON = """
<html><head><script type="application/ld+json">
{"@context": "http://schema.org", "@type": "Order", "merchant": {"@type": "Organization", "name": "Northwind Supplies"},
 "orderNumber": "NW-48213", "orderStatus": "http://schema.org/OrderInTransit", "url": "https://northwind.example/orders/NW-48213",
 "acceptedOffer": [{"@type": "Offer", "itemOffered": {"@type": "Product", "name": "Cedar planter box"}}, {"@type": "Offer", "itemOffered": {"@type": "Product", "name": "Potting mix 30 L"}}],
 "orderDelivery": {"@type": "ParcelDelivery", "expectedArrivalUntil": "2026-12-24", "trackingUrl": "https://track.parcels.example/AB123", "carrier": {"@type": "Organization", "name": "Parcel Post"}}}
</script></head><body><p>Your order is on its way.</p></body></html>
"""

struct OrderSubjectTests {
    @Test func readsShopStyleSubjects() throws {
        let shipped = try #require(orderEvent("Shipped: ‘The Tidewater Atlas: Illustrated...’", from: "shipment-tracking@harbourbooks.com.au", name: "Harbourbooks.com.au"))
        #expect(shipped.lens == .orders)
        #expect(shipped.kind == .shipped)
        #expect(shipped.order?.items == ["The Tidewater Atlas: Illustrated..."])
        #expect(shipped.order?.domain == "harbourbooks.com.au")
        #expect(shipped.key == "order:harbourbooks.com.au/~the tidewater atlas illustrated")
        #expect(orderEvent("Out for delivery: ‘Cedar planter box’")?.kind == .outForDelivery)
        #expect(orderEvent("Delivered: ‘Cedar planter box’")?.kind == .delivered)
        #expect(orderEvent("Arriving tomorrow: ‘Cedar planter box’")?.kind == .shipped)
        #expect(orderEvent("Refunded: ‘Cedar planter box’")?.kind == .refunded)
    }

    @Test func readsPhrasesAndNumbers() throws {
        let confirmed = try #require(orderEvent("Your Northwind order confirmation (#854112)"))
        #expect(confirmed.kind == .ordered)
        #expect(confirmed.order?.number == "854112")
        #expect(confirmed.key == "order:northwind.example/854112")
        #expect(orderEvent("Your order #NW-48213 has shipped")?.order?.number == "NW-48213")
        #expect(orderEvent("Your order #NW-48213 has shipped")?.kind == .shipped)
        #expect(orderEvent("Your parcel is out for delivery")?.kind == .outForDelivery)
        #expect(orderEvent("Your order has been delivered")?.kind == .delivered)
        #expect(orderEvent("Order NW-48213 cancelled")?.kind == .cancelled)
        #expect(orderEvent("Thanks for your order!")?.kind == .ordered)
        #expect(orderEvent("Your package is on its way")?.kind == .shipped)
        #expect(orderEvent("Your refund for order 55120 has been processed")?.kind == .refunded)
        #expect(orderEvent("Your Northwind order #4471", snippet: "Good news: it has shipped and is on its way.")?.kind == .shipped)
    }

    @Test func leavesOtherMailAlone() {
        #expect(orderEvent("Tablet deals, all guaranteed to be delivered before Christmas!") == nil)
        #expect(orderEvent("Cancelled Reservation: The Corner Table") == nil)
        #expect(orderEvent("Your booking has been cancelled") == nil)
        #expect(orderEvent("Delivery Status Notification (Failure)", from: "mailer-daemon@googlemail.com") == nil)
        #expect(orderEvent("Free delivery on beans this week") == nil)
        #expect(orderEvent("Fwd: Your order has shipped") == nil)
        #expect(orderEvent("Re: Cancellation of upcoming appointment") == nil)
        #expect(orderEvent("Lunch on Thursday?") == nil)
        #expect(orderEvent("Your receipt from Northwind #2488-8113") == nil)
        #expect(orderEvent("Quote #53260 follow up") == nil)
        #expect(orderEvent("[Northwind] Re: Order NW-19079") == nil)
        #expect(orderEvent("Your order #2471 is ready for collection!")?.kind == .shipped)
    }

    @Test func merchantsAndDomains() {
        #expect(OrderLens.registrableDomain("e.northwind.com.au") == "northwind.com.au")
        #expect(OrderLens.registrableDomain("mail.shop.example") == "shop.example")
        #expect(OrderLens.merchant(name: "", domain: "northwind.example") == "Northwind")
        #expect(OrderLens.merchant(name: "no-reply", domain: "northwind.example") == "Northwind")
        #expect(OrderLens.merchant(name: "Northwind Supplies", domain: "northwind.example") == "Northwind Supplies")
    }
}

struct OrderReaderTests {
    let sent = Date.at("2026-12-20T01:00:00Z")

    @Test func readsJSONLDOrderWithItsDelivery() throws {
        let reading = OrderReader.read(html: orderJSON, text: nil, date: sent, calendar: adelaide)
        #expect(reading.structured)
        #expect(reading.kind == .shipped)
        #expect(reading.number == "NW-48213")
        #expect(reading.merchant == "Northwind Supplies")
        #expect(reading.items == ["Cedar planter box", "Potting mix 30 L"])
        #expect(reading.trackingURL == "https://track.parcels.example/AB123")
        #expect(reading.orderURL == "https://northwind.example/orders/NW-48213")
        #expect(reading.carrier == "Parcel Post")
        #expect(reading.arrives == adelaide.date(from: DateComponents(year: 2026, month: 12, day: 24)))
    }

    @Test func readsAParcelDeliveryInAGraph() throws {
        let html = """
        <script type="application/ld+json">{"@graph": [{"@type": "WebPage"}, {"@type": "ParcelDelivery", "trackingUrl": "https://track.parcels.example/Z9",
        "expectedArrivalFrom": "2026-12-22T09:00:00+10:30", "itemShipped": [{"@type": "Product", "name": "Garden kneeler"}],
        "partOfOrder": {"@type": "Order", "orderNumber": "7781", "orderStatus": "OrderDelivered", "seller": "Pippin Garden Co"}}]}</script>
        """
        let reading = OrderReader.read(html: html, text: nil, date: sent, calendar: adelaide)
        #expect(reading.kind == .delivered)
        #expect(reading.number == "7781")
        #expect(reading.merchant == "Pippin Garden Co")
        #expect(reading.items == ["Garden kneeler"])
        #expect(reading.arrives == Date.at("2026-12-21T22:30:00Z"))
    }

    @Test func readsMicrodata() {
        let html = """
        <div itemscope itemtype="http://schema.org/ParcelDelivery">
          <link itemprop="trackingUrl" href="https://track.parcels.example/M1">
          <meta itemprop="expectedArrivalUntil" content="2026-12-23">
          <div itemprop="partOfOrder" itemscope itemtype="http://schema.org/Order">
            <meta itemprop="orderNumber" content="MD-2201">
            <link itemprop="orderStatus" href="http://schema.org/OrderInTransit">
            <div itemprop="merchant" itemscope itemtype="http://schema.org/Organization"><meta itemprop="name" content="Harbour Books"></div>
          </div>
          <div itemprop="itemShipped" itemscope itemtype="http://schema.org/Product"><span itemprop="name">Tide tables 2027</span></div>
        </div>
        """
        let reading = OrderReader.read(html: html, text: nil, date: sent, calendar: adelaide)
        #expect(reading.structured)
        #expect(reading.number == "MD-2201")
        #expect(reading.kind == .shipped)
        #expect(reading.merchant == "Harbour Books")
        #expect(reading.items == ["Tide tables 2027"])
        #expect(reading.trackingURL == "https://track.parcels.example/M1")
    }

    @Test func fallsBackToPlainPhrasesAndLinks() {
        let html = """
        <p>Your package was shipped!</p><p>Arriving Thursday</p><p>Order # 301-5550123-7788</p>
        <a href="https://shop.example/track?o=1">Track package</a> <a href="https://shop.example/orders/1">View your order</a> <a href="http://insecure.example">Tracking</a>
        """
        let reading = OrderReader.read(html: html, text: nil, date: sent, calendar: adelaide)
        #expect(!reading.structured)
        #expect(reading.number == "301-5550123-7788")
        #expect(reading.arrives == adelaide.date(from: DateComponents(year: 2026, month: 12, day: 24)))
        #expect(reading.trackingURL == "https://shop.example/track?o=1")
        #expect(reading.orderURL == "https://shop.example/orders/1")
    }

    @Test func plainBodiesDontMakeOrdersOnTheirOwn() {
        let reading = OrderReader.read(html: "<p>Order # 12345 is a nice number</p>", text: nil, date: sent, calendar: adelaide)
        #expect(OrderReader.enrich(nil, with: reading, fromAddress: "hi@example.com", fromName: "Hi") == nil)
        let structured = OrderReader.read(html: orderJSON, text: nil, date: sent, calendar: adelaide)
        #expect(OrderReader.enrich(nil, with: structured, fromAddress: "hello@northwind.example", fromName: "Northwind")?.key == "order:northwind.example/nw-48213")
    }

    @Test func parsesDaysInMail() {
        let base = Date.at("2026-12-20T01:00:00Z")
        func day(_ d: Int, _ m: Int = 12, _ y: Int = 2026) -> Date { adelaide.date(from: DateComponents(year: y, month: m, day: d))! }
        #expect(OrderDates.parse("today by 9pm", relativeTo: base, calendar: adelaide) == day(20))
        #expect(OrderDates.parse("tomorrow", relativeTo: base, calendar: adelaide) == day(21))
        #expect(OrderDates.parse("Thursday", relativeTo: base, calendar: adelaide) == day(24))
        #expect(OrderDates.parse("Thu, 24 Dec", relativeTo: base, calendar: adelaide) == day(24))
        #expect(OrderDates.parse("January 6", relativeTo: base, calendar: adelaide) == day(6, 1, 2027))
        #expect(OrderDates.parse("soon", relativeTo: base, calendar: adelaide) == nil)
    }

    @Test func saysWhenItArrives() {
        let now = Date.at("2026-12-20T01:00:00Z")
        func line(_ d: Int) -> String { OrderDates.arrivalLine(adelaide.date(from: DateComponents(year: 2026, month: 12, day: d))!, now: now, calendar: adelaide, locale: english) }
        #expect(line(20) == "Arrives today")
        #expect(line(21) == "Arrives tomorrow")
        #expect(line(24) == "Arrives Thursday")
        #expect(line(30) == "Arrives 30 Dec")
        #expect(line(18) == "Was due 18 Dec")
    }
}

struct OrderItemTests {
    let now = Date.at("2026-12-20T01:00:00Z")

    func message(_ id: String, _ subject: String, minutesAgo: Double, unread: Bool = false) -> CachedMessage {
        CachedMessage(accountID: "personal", message: gmail(id, labels: unread ? ["Label_11", "UNREAD"] : ["Label_11"], subject: subject, date: now.addingTimeInterval(-minutesAgo * 60)))
    }

    @Test func foldsAnOrderIntoARow() throws {
        var shipped = message("b", "Your order #NW-48213 has shipped", minutesAgo: 60, unread: true)
        shipped.lensEvent?.order?.arrives = adelaide.date(from: DateComponents(year: 2026, month: 12, day: 24))
        shipped.lensEvent?.order?.items = ["Cedar planter box"]
        shipped.lensEvent?.order?.trackingURL = "https://track.parcels.example/AB123"
        let messages = [message("a", "Your Northwind order confirmation (#NW-48213)", minutesAgo: 600), shipped]
        let item = try #require(LensItem.build(from: messages, me: LensIdentity(names: []), now: now).first)
        #expect(item.lens == .orders)
        #expect(item.heading == "Northwind Supplies")
        #expect(item.state == .shipped)
        #expect(item.stateTitle == "Shipped")
        #expect(item.group == .onTheWay)
        #expect(item.detail(now: now) == "Cedar planter box")
        #expect(item.snippet(now: now, calendar: adelaide, locale: english) == "Arrives Thursday · Shipped")
        #expect(item.url?.absoluteString == "https://track.parcels.example/AB123")
        #expect(item.timeline.map(\.text) == ["Shipped", "Order confirmed"])
        #expect(item.isUnread)
    }

    @Test func groupsByState() throws {
        let ordered = try #require(LensItem.build(from: [message("a", "Your order #1001 is confirmed", minutesAgo: 10)], me: LensIdentity(names: []), now: now).first)
        #expect(ordered.group == .orderPlaced)
        #expect(ordered.detail(now: now) == "Order #1001")
        let delivered = try #require(LensItem.build(from: [message("a", "Order #1002 shipped", minutesAgo: 600), message("b", "Your order #1002 has been delivered", minutesAgo: 10)], me: LensIdentity(names: []), now: now).first)
        #expect(delivered.state == .delivered)
        #expect(delivered.group == .doneThisWeek)
        #expect(delivered.arrivalLine(now: now, calendar: adelaide, locale: english) == "Delivered 20 Dec")
        let refunded = try #require(LensItem.build(from: [message("a", "Order #1003 cancelled", minutesAgo: 60), message("b", "Your refund for order #1003", minutesAgo: 10)], me: LensIdentity(names: []), now: now).first)
        #expect(refunded.state == .cancelled)
        #expect(refunded.stateTitle == "Refunded")
    }

    @Test func configTakesDeliveredAndCancelled() throws {
        let config = try ConfigParser.parse("""
        [[accounts]]
        id = "personal"
        name = "Personal"
        gmail = "me@example.com"

        [[sidebar.folders]]
        name = "Orders"
        labels = ["personal:Orders"]
        lens = "orders"
        auto_archive = ["delivered", "canceled"]
        """, platform: .macos)
        #expect(config.sidebar.folders.first?.autoArchive == [.delivered, .cancelled])
        do {
            _ = try ConfigParser.parse("""
            [[accounts]]
            id = "personal"
            name = "Personal"
            gmail = "me@example.com"

            [[sidebar.folders]]
            name = "Orders"
            labels = ["personal:Orders"]
            lens = "orders"
            auto_archive = ["merged"]
            """, platform: .macos)
            Issue.record("merged isn't an order state")
        } catch {
            #expect(error.line == 10)
        }
    }
}

struct OrderCacheTests {
    let now = Date.at("2026-12-20T01:00:00Z")

    func thread(_ id: String, _ messages: [GmailMessage]) -> GmailThread {
        GmailThread(id: id, historyId: "1", snippet: nil, messages: messages)
    }

    @Test func aBodyWithANumberGathersMailKeyedByItsItem() throws {
        let cache = try MailCache.inMemory()
        let from = "Harbour Books <shipment-tracking@harbourbooks.com.au>"
        try cache.replaceThread(thread("s", [gmail("s", subject: "Shipped: ‘Tide tables 2027’", from: from, date: now.addingTimeInterval(-3600))]), for: "personal")
        let itemKey = "order:harbourbooks.com.au/~tide tables 2027"
        #expect(try cache.lensRecords()[itemKey]?.state == .shipped)
        var reading = OrderReading()
        reading.number = "301-5550123-7788"
        reading.arrives = now
        try cache.apply(FullMessageFindings(order: reading), messageID: "s", accountID: "personal")
        let numbered = "order:harbourbooks.com.au/301-5550123-7788"
        #expect(try cache.message("s", accountID: "personal")?.lensKey == numbered)
        #expect(try cache.lensRecords()[itemKey] == nil)
        try cache.replaceThread(thread("o", [gmail("o", subject: "Out for delivery: ‘Tide tables 2027’", from: from, date: now)]), for: "personal")
        #expect(try cache.message("o", accountID: "personal")?.lensKey == numbered)
        #expect(try cache.lensRecords()[numbered]?.state == .outForDelivery)
        try cache.replaceThread(thread("s", [gmail("s", subject: "Shipped: ‘Tide tables 2027’", from: from, date: now.addingTimeInterval(-3600))]), for: "personal")
        let kept = try #require(try cache.message("s", accountID: "personal"))
        #expect(kept.lensKey == numbered)
        #expect(kept.lensEvent?.order?.fromBody == true)
    }

    @Test func theMigrationReadsShopMailAndMarksDeliveredHandled() throws {
        let queue = try DatabaseQueue()
        try MailCache.migrator.migrate(queue, upTo: "v15-builds-and-jira")
        try queue.write { db in
            let rows = [("a", "Your order #5001 has been delivered"), ("b", "Your order #5002 has shipped"), ("c", "Invitation: Planning @ Tue 22 Dec")]
            for (index, row) in rows.enumerated() {
                try db.execute(sql: #"INSERT INTO message (accountID, messageID, threadID, labelIDs, date, "to", cc, subject, snippet, fromName, fromAddress) VALUES ('personal', ?, ?, '["Label_11"]', ?, '[]', '[]', ?, '', 'Northwind', 'orders@northwind.example')"#,
                               arguments: [row.0, row.0, index, row.1])
                try db.execute(sql: "INSERT INTO body (accountID, messageID, html, attachments, inlineImages, size, lastAccess) VALUES ('personal', ?, '<p>hi</p>', '[]', '{}', 9, 0)", arguments: [row.0])
            }
        }
        let cache = try MailCache(writer: queue)
        let records = try cache.lensRecords()
        #expect(records["order:northwind.example/5001"]?.autoArchived == .delivered)
        #expect(records["order:northwind.example/5002"]?.state == .shipped)
        #expect(records["order:northwind.example/5002"]?.autoArchived == nil)
        #expect(try cache.body(messageID: "c", accountID: "personal") == nil)
        #expect(try cache.body(messageID: "a", accountID: "personal") != nil)
    }
}

@MainActor
struct OrderStoreTests {
    let server = FakeGmailServer()
    let tokens = MemoryTokenStore()
    let services: MailServices

    init() throws {
        let pacing = VirtualClock()
        services = MailServices(cache: try MailCache.inMemory(), transport: server, tokenStore: tokens, oauth: OAuthConfiguration(clientID: testClientID)!, now: pacing.now, sleep: pacing.sleep)
        server.addAccount("me@example.com", labels: FakeGmailServer.defaultLabels + [GmailLabel(id: "Label_11", name: "Orders")])
        try tokens.setRefreshToken(server.issueRefreshToken(for: "me@example.com"), for: "personal")
    }

    @Test func deliveredOrdersArchiveOnceAndTheBodyIsReadOnArrival() async throws {
        server.add(FakeGmailServer.Message(id: "o1", labelIDs: ["Label_11", "INBOX"], from: "Northwind Supplies <orders@northwind.example>", to: "me@example.com",
                                           subject: "Your order #NW-48213 has shipped", date: .now.addingTimeInterval(-3600), html: orderJSON, text: nil), to: "me@example.com")
        server.add(FakeGmailServer.Message(id: "o2", labelIDs: ["Label_11", "INBOX"], from: "Northwind Supplies <orders@northwind.example>", to: "me@example.com",
                                           subject: "Your order #NW-48214 has been delivered", date: .now.addingTimeInterval(-60)), to: "me@example.com")
        let folder = AppConfig.Folder(name: "Orders", labels: [AppConfig.LabelReference(accountID: "personal", name: "Orders")], lens: .orders, autoArchive: [.delivered])
        var config = AppConfig()
        config.accounts = [AppConfig.Account(id: "personal", name: "Personal", gmail: "me@example.com")]
        config.sidebar.favourites.append(.folder(folder))
        let store = MailStore(services: services)
        store.apply(config)
        #expect(await waitUntil { (try? services.cache.lensRecords()["order:northwind.example/nw-48214"]?.autoArchived) == .delivered })
        #expect(await waitUntil { server.message("o2", in: "me@example.com")?.labelIDs.contains("Label_11") == false })
        #expect(server.message("o1", in: "me@example.com")?.labelIDs.contains("Label_11") == true)
        #expect(await waitUntil { (try? services.cache.message("o1", accountID: "personal"))??.lensEvent?.order?.trackingURL == "https://track.parcels.example/AB123" })
    }
}

struct DemoOrderAndInviteMailTests {
    @Test func demoOrdersAndInvitesRead() throws {
        let now = Date.now
        let messages = DemoMail.orderMail(now: now).map { order in
            let (name, address) = (String(order.from.prefix { $0 != "<" }).trimmingCharacters(in: .whitespaces), String(order.from.drop { $0 != "<" }))
            return CachedMessage(accountID: "personal", message: gmail(order.id, labels: order.labels, subject: order.subject, from: "\(name) \(address)", date: now.addingTimeInterval(-order.minutesAgo * 60)))
        }
        let items = LensItem.build(from: messages, me: LensIdentity(names: []), now: now)
        #expect(items.map(\.state).sorted { $0.rawValue < $1.rawValue } == [.delivered, .shipped])
        let reading = OrderReader.read(html: DemoMail.orderMail(now: now)[1].html, text: nil, date: now)
        #expect(reading.trackingURL == "https://track.parcels.example/NW48213")
        #expect(reading.arrives != nil)
        let invites = DemoMail.inviteMail(now: now).compactMap { ICalendar.invite($0.calendar) }
        #expect(invites.count == 2)
        #expect(invites[0].overlaps(invites[1]))
    }
}
