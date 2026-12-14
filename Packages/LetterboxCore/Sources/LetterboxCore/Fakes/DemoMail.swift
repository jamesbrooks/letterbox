#if DEBUG
import Foundation

/// Sample mail for the Debug-only `--demo` launch argument; all names and companies are made up.
public enum DemoMail {
    public static func services(accounts: [AppConfig.Account], messagesPerAccount: Int = 1500, now: Date = .now) throws -> MailServices {
        let server = FakeGmailServer()
        let people = FakePeopleServer(fallback: server)
        let tokens = MemoryTokenStore()
        let accounts = accounts.isEmpty ? [
            AppConfig.Account(id: "personal", name: "Personal", gmail: "personal@example.com"),
            AppConfig.Account(id: "work", name: "Work", gmail: "work@example.com"),
        ] : accounts
        for (index, account) in accounts.enumerated() {
            let labels = FakeGmailServer.defaultLabels + (index == 0
                ? [GmailLabel(id: "Label_1", name: "Receipts"), GmailLabel(id: "Label_2", name: "Family"), GmailLabel(id: "Label_3", name: "Travel")]
                : [GmailLabel(id: "Label_1", name: "Clients"), GmailLabel(id: "Label_2", name: "Deploys")])
            server.addAccount(account.gmail, labels: labels)
            try tokens.setRefreshToken(server.issueRefreshToken(for: account.gmail), for: account.id)
            let me = account.identities.first?.address ?? account.gmail
            let alias = account.identities.compactMap(\.catchAllDomain).first.map { "orders@\($0)" }
            server.seed(messages(index: index, me: me, alias: alias, gmail: account.gmail, count: messagesPerAccount, now: now), to: account.gmail)
            if index == 0 { server.registerDraft(messageID: "p-draft", in: account.gmail) }
            for (number, person) in demoContacts(index: index).enumerated() {
                people.put(Person(resourceName: "people/\(index)-\(number)", name: person.0, emails: [person.1]), source: number % 3 == 2 ? .other : .saved, for: account.gmail)
            }
        }
        let pubsub = FakePubSubServer(fallback: people, pullWait: 50)
        server.setPublisher { topic, data in pubsub.publish(topic: topic, data: data) }
        let arrivals = Arrivals(server: server, accounts: accounts)
        return MailServices(
            cache: try MailCache.inMemory(),
            transport: pubsub,
            tokenStore: tokens,
            oauth: OAuthConfiguration(clientID: "demo.apps.googleusercontent.com")!,
            smtp: RecordingSMTPTransport(ownedDomains: Set(accounts.flatMap { $0.identities.flatMap { [$0.catchAllDomain, $0.address.split(separator: "@").last.map(String.init)].compactMap { $0?.lowercased() } } })),
            passwords: MemorySMTPPasswordStore(),
            isDemo: true,
            simulateNewMail: { arrivals.deliver() }
        )
    }

    /// Delivers made-up new mail to the fake server, which pushes a notice like Gmail does.
    final class Arrivals: @unchecked Sendable {
        private let lock = NSLock()
        private let server: FakeGmailServer
        private let accounts: [AppConfig.Account]
        private var count = 0
        private let senders = [("Sam Lee <sam@example.net>", "Coffee tomorrow?", "Free at 10 if you are. The usual place?"),
                               ("Priya Shah <priya@studio.example>", "Review requested: export fix", "Could you take a look before lunch? Two small changes."),
                               ("Alex Morgan <alex@example.org>", "Photos from the weekend", "Uploaded the lot. The one of the dog is the best."),
                               ("CI <ci@builds.example>", "Build failed on main", "Two tests failed in the export module.")]

        init(server: FakeGmailServer, accounts: [AppConfig.Account]) {
            self.server = server
            self.accounts = accounts
        }

        func deliver() {
            let (index, account) = lock.withLock {
                count += 1
                return (count, accounts[(count - 1) % accounts.count])
            }
            let (from, subject, text) = senders[(index - 1) % senders.count]
            let me = account.identities.first?.address ?? account.gmail
            server.add(FakeGmailServer.Message(id: "arrival-\(index)", labelIDs: ["INBOX", "UNREAD"], from: from, to: me, subject: subject, date: .now, text: text), to: account.gmail)
        }
    }

    static func demoContacts(index: Int) -> [(String, String)] {
        index == 0
            ? [("Sam Lee", "sam@example.net"), ("Mum", "mum@example.net"), ("Alex Morgan", "alex@example.org"), ("Priyanka Rao", "priyanka@example.net"), ("Corner Bakery", "hello@bakery.example"), ("Pat Ellis", "pat@example.org")]
            : [("Priya Shah", "priya@studio.example"), ("Tom Reid", "tom@studio.example"), ("Dana Cole", "dana@client.example"), ("Pat Ng", "pat@studio.example"), ("Ravi Kim", "ravi@studio.example"), ("Jan Ito", "jan@studio.example")]
    }

    static func messages(index: Int, me: String, alias: String? = nil, gmail: String = "", count: Int, now: Date) -> [FakeGmailServer.Message] {
        let prefix = index == 0 ? "p" : "w"
        let minute: (Double) -> Date = { now.addingTimeInterval(-$0 * 60) }
        let day = 1440.0
        var list: [FakeGmailServer.Message] = []
        func add(_ id: String, thread: String? = nil, labels: [String] = ["INBOX"], from: String, to: String? = nil, subject: String, minutesAgo: Double, text: String? = nil, html: String? = nil, attachments: [FakeGmailServer.Attachment] = []) {
            list.append(FakeGmailServer.Message(id: "\(prefix)-\(id)", threadID: thread.map { "\(prefix)-\($0)" }, labelIDs: labels, from: from, to: to ?? me, subject: subject, date: minute(minutesAgo), html: html, text: text, attachments: attachments))
        }
        let mine = "James Brooks <\(me)>"

        if index == 0 {
            add("lunch1", thread: "lunch", from: "Mum <mum@example.net>", subject: "Christmas lunch plans", minutesAgo: day + 200, text: "Are you bringing the pavlova again this year? Let me know numbers by Friday.\n\nLove, Mum")
            add("lunch2", thread: "lunch", labels: ["SENT"], from: mine, to: "Mum <mum@example.net>", subject: "Re: Christmas lunch plans", minutesAgo: day + 90, text: "Yes! Pavlova is sorted. Two of us, maybe three.\n\n> Are you bringing the pavlova again this year?")
            add("lunch3", thread: "lunch", labels: ["INBOX", "UNREAD"], from: "Mum <mum@example.net>", subject: "Re: Christmas lunch plans", minutesAgo: 95, text: "Lovely. Lunch at 1. Bring a chair if you can.\n\n> Yes! Pavlova is sorted.")
            add("audio", labels: ["INBOX", "UNREAD", "CATEGORY_PROMOTIONS"], from: "Bookworm Audio <offers@bookworm.example>", subject: "Celebrate the season with a $20 bonus", minutesAgo: 62, html: """
            <html><head><style>.hero{background:url(https://images.bookworm.example/hero.jpg);padding:24px;color:#fff;background-color:#2b4a6f}</style><script>document.write('tracking')</script></head>
            <body><div class="hero"><h1 style="margin:0">A $20 bonus for the holidays</h1></div>
            <img src="https://images.bookworm.example/banner.png" width="560" alt="Holiday banner">
            <p>Offers from $0.99 a month for 4 months; renews at the standard rate after.</p>
            <p><a href="https://bookworm.example/offer" onclick="track()">See the offer</a></p>
            <img src="https://t.bookworm.example/open.gif" width="1" height="1"></body></html>
            """)
            add("receipt", labels: ["INBOX", "Label_1"], from: "Mailhost <billing@mailhost.example>", subject: "Your receipt", minutesAgo: 3 * day, html: """
            <table width="100%" style="font-family:-apple-system,sans-serif"><tr><td><img src="cid:logo@mailhost" alt="Mailhost" width="48" height="48"></td>
            <td><h2 style="margin:0">Thanks for your payment</h2><p>Your account is paid up for another year.</p></td></tr></table>
            <p>Amount: <b>$10.00 USD</b></p>
            """, attachments: [
                FakeGmailServer.Attachment(filename: "logo.png", mimeType: "image/png", data: tinyPNG, contentID: "logo@mailhost"),
                FakeGmailServer.Attachment(filename: "receipt.pdf", mimeType: "application/pdf", data: Data("%PDF-1.4\n%demo receipt\n".utf8)),
            ])
            add("flight", labels: ["INBOX", "STARRED", "Label_3"], from: "Harbour Air <bookings@harbourair.example>", subject: "Your booking is confirmed", minutesAgo: 4 * day, text: "Perth to Melbourne, 19 December. Check in opens 24 hours before.\n\nBooking reference: QX7F2L\nManage your booking at https://harbourair.example/manage")
            add("applereply", labels: ["INBOX"], from: "Alex Morgan <alex@example.org>", subject: "Re: Saturday", minutesAgo: 140, html: """
            <html><head><meta http-equiv="content-type" content="text/html; charset=utf-8"></head><body style="overflow-wrap: break-word; -webkit-nbsp-mode: space; line-break: after-white-space;">Sounds good, see you at 9.<br id="lineBreakAtBeginningOfSignature"><div dir="ltr"><span style="color: rgb(0, 0, 0);">Alex Morgan</span><br><span style="caret-color: rgb(0, 0, 0); color: rgb(0, 0, 0);">Sent from my iPhone</span></div></body></html>
            """)
            add("outlook", labels: ["INBOX"], from: "Pat Ellis <pat@example.org>", subject: "Hall booking for the AGM", minutesAgo: 2 * day, html: """
            <html><head><style>p.MsoNormal, li.MsoNormal, div.MsoNormal { margin:0cm; font-size:11.0pt; font-family:"Calibri",sans-serif; color:windowtext; } a:link { color:#0563C1; }</style></head>
            <body lang="EN-AU" link="#0563C1" vlink="#954F72"><div class="WordSection1"><p class="MsoNormal"><span style="color:#000000">Hi James,</span></p>
            <p class="MsoNormal">The hall is booked for <span style="color:red">Sunday 2pm</span>. <font color="#8b0000">Please bring the keys back by 5.</font></p>
            <p class="MsoNormal">Agenda items: <mark>send yours by Thursday</mark>.</p>
            <p class="MsoNormal"><span style="color:#7f7f7f">Pat Ellis | Secretary</span></p></div></body></html>
            """)
            add("club", labels: ["INBOX"], from: "Chess Club Committee <committee@club.example>", subject: "Minutes from the November meeting", minutesAgo: 12 * day, text: "Attached are the minutes and the 2027 calendar draft.", attachments: [FakeGmailServer.Attachment(filename: "minutes.pdf", mimeType: "application/pdf", data: Data("%PDF-1.4\n%minutes\n".utf8))])
            let lines = ["Measured the bench again; it's 2.4 m, not 2.6.", "Tiles arrived but two boxes are the wrong grey.", "Can you check the quote from the plumber?",
                         "Sparky is booked for Tuesday morning.", "I think we keep the old window and just reseal it.", "Paint samples are on the fence, have a look tonight.",
                         "Bin hire is $310 for a week; worth it?", "Found the receipt for the oven, it's still under warranty."]
            for number in 0 ..< 50 {
                let fromSam = number % 2 == 0
                let paragraphs = (0 ... number % 4).map { lines[($0 + number) % lines.count] }
                add("reno\(number)", thread: "reno", labels: fromSam ? (number >= 46 ? ["INBOX", "UNREAD"] : ["INBOX"]) : ["SENT"],
                    from: fromSam ? "Sam Lee <sam@example.net>" : mine, to: fromSam ? nil : "Sam Lee <sam@example.net>",
                    subject: number == 0 ? "Kitchen renovation" : "Re: Kitchen renovation", minutesAgo: Double(50 - number) * 170 + 15,
                    text: "Message \(number + 1) of the renovation thread.\n\n" + paragraphs.joined(separator: "\n\n") + "\n\n\(fromSam ? "Sam" : "James")")
            }
            add("draft", labels: ["DRAFT"], from: mine, to: "Sam Lee <sam@example.net>", subject: "Weekend ride?", minutesAgo: 30, text: "Keen for a ride on Saturday morning?")
            if let alias {
                add("alias", labels: ["INBOX", "UNREAD"], from: "Parcel Shop <orders@parcels.example>", to: "Undisclosed recipients:;", subject: "Your parcel is on its way", minutesAgo: 45, text: "Order 4471 left the warehouse today. Reply to this email if anything looks wrong.")
                list[list.count - 1].deliveredTo = [gmail, alias]
            }
        } else {
            add("pr1", thread: "pr", from: "Priya Shah <priya@studio.example>", subject: "[Repo] Pull request #9964: Fix duplicate rows in the export", minutesAgo: 300, text: "Priya Shah opened pull request #9964.")
            add("pr2", thread: "pr", from: "Tom Reid <tom@studio.example>", subject: "Re: [Repo] Pull request #9964: Fix duplicate rows in the export", minutesAgo: 120, text: "Looks good, one question about the CSV header.")
            add("pr2b", thread: "pr", from: "Repo <notifications@repo.example>", subject: "Re: [Repo] Pull request #9964: Fix duplicate rows in the export", minutesAgo: 90, html: """
            <table width="100%" cellpadding="0" cellspacing="0" style="background-color:#f6f8fa;font-family:-apple-system,sans-serif"><tr><td style="padding:20px">
            <table width="100%" style="background:#ffffff;border:1px solid #d0d7de;border-radius:6px"><tr><td style="padding:16px">
            <p style="margin:0 0 8px;color:#1f2328"><b>CI</b> finished checks for <b>#9964</b></p>
            <p style="margin:0;color:#1a7f37">&#10003; 214 passed</p><p style="margin:0;color:#cf222e">&#10007; 0 failed</p>
            </td></tr></table><p style="color:#59636e;font-size:12px">You are receiving this because you are subscribed to this thread.</p></td></tr></table>
            """)
            add("pr3", thread: "pr", labels: ["SENT"], from: mine, to: "Tom Reid <tom@studio.example>", subject: "Re: [Repo] Pull request #9964: Fix duplicate rows in the export", minutesAgo: 60, text: "The header is fixed now; see the second commit.")
            add("pr4", thread: "pr", labels: ["INBOX", "UNREAD"], from: "Priya Shah <priya@studio.example>", subject: "Re: [Repo] Pull request #9964: Fix duplicate rows in the export", minutesAgo: 12, html: "<p>Priya Shah updated pull request <b>#9964</b> and dropped the duplicate rows.</p><blockquote>The header is fixed now; see the second commit.</blockquote>")
            add("tasks", labels: ["INBOX", "UNREAD"], from: "Taskboard <noreply@taskboard.example>", subject: "Monday: tasks due soon 1, tasks assigned 1", minutesAgo: 24, text: "Hi James, here is your daily update. Server OS upgrade is due today.")
            add("vuln", thread: "vuln", from: "Ravi Kim <ravi@studio.example>", subject: "Critical, actively exploited runtime vulnerability", minutesAgo: day + 100, text: "Services not on the old runtime are unaffected; patching the rest tonight.")
            add("vuln2", thread: "vuln", labels: ["INBOX", "STARRED"], from: "Pat Ng <pat@studio.example>", subject: "Re: Critical, actively exploited runtime vulnerability", minutesAgo: day + 40, text: "Patched staging. Production after the 10pm window.")
            add("timesheet", labels: ["INBOX", "Label_1"], from: "Timesheets <noreply@timesheets.example>", subject: "Your timesheet for last week is due", minutesAgo: 16 * day, text: "Submit by Monday to keep invoicing on track.")
        }

        let senders = index == 0
            ? ["Sam Lee <sam@example.net>", "Corner Bakery <hello@bakery.example>", "Cycle Club <rides@cycle.example>", "Library <notices@library.example>", "Alex Morgan <alex@example.org>", "Bank <alerts@bank.example>", "Garden Supplies <news@garden.example>"]
            : ["Priya Shah <priya@studio.example>", "Tom Reid <tom@studio.example>", "CI <ci@builds.example>", "Dana Cole <dana@client.example>", "Ops <ops@studio.example>", "Calendar <calendar@studio.example>", "Jan Ito <jan@studio.example>"]
        let topics = index == 0
            ? ["Weekend plans", "Your order has shipped", "Ride report", "Books due soon", "Photos from Sunday", "Statement ready", "Spring catalogue", "Quick question", "Dinner Thursday?", "Renewal reminder"]
            : ["Build passed on main", "Release 3.2.1", "Standup notes", "Client feedback on staging", "Invitation: planning session", "Deploy finished", "Incident review", "Question about the API", "Weekly digest", "Access request"]
        var generated = 0
        var minutes = 6 * 60.0
        while list.count < count {
            let sender = senders[generated % senders.count]
            let topic = topics[(generated * 7 + index) % topics.count]
            let sent = generated % 9 == 4
            let labels = sent ? ["SENT"] : (generated % 11 == 0 ? ["INBOX", "UNREAD"] : ["INBOX"]) + (generated % 37 == 0 ? ["STARRED"] : [])
            let text = "\(topic). This is demo message \(generated + 1) for the \(index == 0 ? "personal" : "work") account, with enough text to fill two lines of the snippet in the list column.\n\nCheers"
            add("g\(generated)", labels: labels, from: sent ? mine : sender, to: sent ? sender : nil, subject: topic, minutesAgo: minutes, text: text)
            generated += 1
            minutes += Double(20 + (generated * 37) % 180) * (generated < 40 ? 1 : 1.6)
        }
        let archived = index == 0
            ? [("Builder <quotes@builder.example>", "Kitchen quote", "Quote for the kitchen benchtop and splashback, valid 30 days."),
               ("Mum <mum@example.net>", "Pavlova recipe", "Here's Nana's pavlova recipe, as promised. Don't open the oven!"),
               ("Harbour Air <bookings@harbourair.example>", "Your booking is confirmed", "Perth to Sydney. Booking reference: TR4K9P"),
               ("Bank <alerts@bank.example>", "Annual statement", "Your annual statement is ready to view.")]
            : [("Dana Cole <dana@client.example>", "Invoice for the website rebuild", "Attached is the invoice for phase one of the website rebuild."),
               ("Ops <ops@studio.example>", "Incident review: payments outage", "Root cause was an expired certificate on the payments proxy."),
               ("Priya Shah <priya@studio.example>", "Export design notes", "First pass at the export design, comments welcome.")]
        for number in 0 ..< 120 {
            let (from, subject, text) = archived[number % archived.count]
            add("old\(number)", labels: number % 5 == 0 ? ["Label_1"] : [], from: from, subject: "\(subject) \(2025 - number / 20)", minutesAgo: day * (400 + Double(number) * 15), text: text)
        }
        return list
    }

    static let tinyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFElEQVR4nGNgYPj/n4GBgYGBAQAYhgH/Y9F7mQAAAABJRU5ErkJggg==")!
}
#endif
