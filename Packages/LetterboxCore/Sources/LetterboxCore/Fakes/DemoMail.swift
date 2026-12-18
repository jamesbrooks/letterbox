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
                : [GmailLabel(id: "Label_1", name: "Clients"), GmailLabel(id: "Label_2", name: "Deploys")]) + [GmailLabel(id: pullRequestsLabel, name: "Pull Requests"), GmailLabel(id: ticketsLabel, name: "Tickets"), GmailLabel(id: ordersLabel, name: "Orders")]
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
            simulateNewMail: { arrivals.deliver() },
            webTransport: AcceptingTransport()
        )
    }

    static let pullRequestsLabel = "Label_9"
    static let ticketsLabel = "Label_10"
    static let ordersLabel = "Label_11"

    /// Adds Orders, Tasks and Pull Requests lens folders over both demo accounts when the config has none, so `--demo` shows the lenses.
    @MainActor public static func withLensFolder(_ config: AppConfig) -> AppConfig {
        var config = config
        let ids = config.accounts.isEmpty ? ["personal", "work"] : config.accounts.map(\.id)
        for (lens, name, label, icon) in [(LensKind.orders, "Orders", "Orders", "shippingbox"), (.tasks, "Tasks", "Tickets", "checklist"), (.pullRequests, "Pull Requests", "Pull Requests", "arrow.triangle.pull")] {
            guard !config.sidebar.folders.contains(where: { $0.lens == lens }) else { continue }
            let folder = AppConfig.Folder(name: name, icon: icon, labels: ids.map { AppConfig.LabelReference(accountID: $0, name: label) }, lens: lens)
            config.sidebar.favourites.removeAll { if case .folder(let old) = $0 { old.name.lowercased() == folder.name.lowercased() } else { false } }
            config.sidebar.favourites.insert(.folder(folder), at: min(1, config.sidebar.favourites.count))
        }
        return config
    }

    /// Made-up Bitbucket mail for the work account and GitHub mail for the personal one, for the Pull Requests lens.
    static func pullRequestMail(index: Int, add: (_ id: String, _ thread: String?, _ labels: [String], _ from: String, _ subject: String, _ minutesAgo: Double, _ text: String) -> Void) {
        let day = 1440.0
        let folder = [pullRequestsLabel]
        let unread = [pullRequestsLabel, "UNREAD"]
        if index == 1 {
            let bitbucket = "pullrequests-reply@bitbucket.org"
            let repo = "harbourline/booking-api"
            func pr(_ number: Int, _ title: String, _ events: [(String, String, Double, Bool)]) {
                for (offset, event) in events.enumerated() {
                    let subject = "\(offset == 0 ? "" : "Re: ")[Bitbucket] Pull request #\(number): \(title) (\(repo))"
                    add("bb\(number)-\(offset)", "bb\(number)", event.3 ? unread : folder, "\(event.0) <\(bitbucket)>", subject, event.2,
                        "\(event.0) \(event.1) pull request #\(number): \(title)\n\nView pull request: https://bitbucket.org/\(repo)/pull-requests/\(number)")
                }
            }
            pr(482, "Keep the basket when a session expires", [("Mia Torres", "added you as a reviewer on", 2 * day, false), ("Tom Reid", "commented on", day, false), ("Mia Torres", "updated", 300, true)])
            pr(479, "Retry card payments once on a timeout", [("James Brooks", "updated", 3 * day, false), ("Priya Shah", "approved", 2 * day, false), ("Priya Shah", "requested changes on", 120, true)])
            pr(475, "Log slow queries over 500 ms", [("Ravi Kim", "added you as a reviewer on", 4 * day, false), ("James Brooks", "approved", 3 * day, false), ("Ravi Kim", "commented on", day, true)])
            pr(470, "Upgrade the web framework to 8.1", [("Jan Ito", "added you as a reviewer on", 5 * day, false), ("James Brooks", "approved", 4 * day, false), ("Jan Ito", "merged", 2 * day, false)])
            pr(466, "Remove the old export endpoint", [("Pat Ng", "added you as a reviewer on", 14 * day, false), ("Pat Ng", "declined", 12 * day, false)])
            let pipelines = "Bitbucket <notifications-noreply@bitbucket.org>"
            for (offset, run) in [("main", "fixed", "8c01d2e", 2 * day, false), ("main", "failed", "a93be10", 300, false), ("main", "failed", "5d7e2c4", 200, false), ("main", "failed", "4f2c9a1", 90, true),
                                  ("fix/basket-timeout", "failed", "c2f8e17", day, false), ("fix/basket-timeout", "fixed", "e6b4a90", 360, true)].enumerated() {
                add("bb-pipeline-\(offset)", nil, run.4 ? unread : folder, pipelines, "[Bitbucket] Pipeline for \(run.0) \(run.1) on \(run.2) (\(repo))", run.3,
                    "\(repo) \(run.1.capitalized) 3 min 12 sec \(run.0) pipelines committed \(run.2) View this pipeline")
            }
        } else {
            let github = "notifications@github.com"
            let repo = "pippin-labs/garden-planner"
            func pr(_ number: Int, _ title: String, _ events: [(String, String, Double, Bool)]) {
                for (offset, event) in events.enumerated() {
                    let subject = "\(offset == 0 ? "" : "Re: ")[\(repo)] \(title) (PR #\(number))"
                    add("gh\(number)-\(offset)", "gh\(number)", event.3 ? unread : folder, "\(event.0) <\(github)>", subject, event.2, event.1)
                }
            }
            pr(31, "Add frost dates for the southern hemisphere", [
                ("Alex Morgan", "Adds frost dates for 40 southern towns and uses them for the sowing calendar.", day, false),
                ("Alex Morgan", "@alexmorgan requested your review on: \(repo)#31 Add frost dates for the southern hemisphere.", day - 5, false),
                ("Sam Lee", "Sam Lee left a comment (\(repo)#31) The coastal towns look a week early to me.", 200, true),
            ])
            pr(28, "Export plans as PDF", [
                ("Sam Lee", "@samlee approved this pull request. You are receiving this email because you authored the thread.", 2 * day, false),
                ("James Brooks", "Merged #28 into main. You are receiving this email because you authored the thread.", 2 * day - 30, false),
            ])
            add("gh-run", nil, folder, "James Brooks <\(github)>", "[\(repo)] Run failed: CI - main (9b1e3d7)", 3 * day, "[\(repo)] CI workflow run CI: All jobs have failed View workflow run")
            add("gh-run-2", nil, unread, "Alex Morgan <\(github)>", "[\(repo)] PR run failed: CI - frost-dates (3e5a7c2)", 240, "[\(repo)] CI workflow run CI: Some jobs were not successful View workflow run")
        }
    }

    /// Made-up Jira mail from two invented sites for the work account's Tickets label.
    static func jiraMail(index: Int, add: (_ id: String, _ thread: String?, _ labels: [String], _ from: String, _ subject: String, _ minutesAgo: Double, _ text: String) -> Void) {
        guard index == 1 else { return }
        let day = 1440.0
        func issue(_ site: String, _ project: String, _ key: String, _ title: String, _ events: [(String, String, Double, Bool)]) {
            for (offset, event) in events.enumerated() {
                let text = "\(event.0) \(event.1.hasPrefix(":") ? "1 made an update" : event.1) \(project) / \(key) \(title) \(event.0) 09:00 AM Local Time\(event.1.hasPrefix(":") ? " " + event.1.dropFirst(2) + " View work item" : "")"
                add("jira-\(key)-\(offset)", "jira-\(key)", event.3 ? [ticketsLabel, "UNREAD"] : [ticketsLabel], "\(event.0) (Jira) <jira@\(site)>", "[JIRA] (\(key)) \(title)", event.2, text)
            }
        }
        let harbour = "harbourline-example.atlassian.net"
        issue(harbour, "Harbourline", "HB-12", "Show fares in the basket", [
            ("Tom Reid", "created a work item", 3 * day, false),
            ("Tom Reid", ": Assignee : Unassigned James Brooks", 3 * day - 10, false),
            ("James Brooks", ": Status : Selected for Development In Progress", 2 * day, false),
            ("Mia Torres", "added a new comment.", day, false),
            ("Tom Reid", "added a new comment.", 600, true),
        ])
        issue(harbour, "Harbourline", "HB-9", "Round fares to the nearest cent", [
            ("Priya Shah", ": Assignee : James Brooks Priya Shah", 4 * day, false),
            ("Priya Shah", ": Status : In Review Done", day, false),
        ])
        issue("pippin-example.atlassian.net", "Pippin", "PL-4", "Tidy the release checklist", [
            ("Sam Lee", ": Assignee : Unassigned Sam Lee", 2 * day, false),
            ("Sam Lee", ": Status : Backlog In Progress", 300, true),
        ])
    }

    /// Made-up Asana mail for the work account's Tickets label: an assigned task with a due date, a mention, a completed task and two digests.
    static func asanaMail(index: Int, now: Date = .now, add: (_ id: String, _ thread: String?, _ labels: [String], _ from: String, _ subject: String, _ minutesAgo: Double, _ text: String) -> Void) {
        guard index == 1 else { return }
        let day = 1440.0
        let sender = "no-reply@asana.com"
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d"
        let due = formatter.string(from: now.addingTimeInterval(3 * 86400))
        func link(_ task: Int) -> String { "https://app.asana.com/1/1000001/project/2000001/task/\(task)" }
        func mail(_ id: String, _ who: String, _ subject: String, _ minutesAgo: Double, _ unread: Bool, _ lines: [String], task: (Int, String)?) {
            let footer = task.map { "\n\nTask: \($0.1): \(link($0.0))" } ?? ""
            add("asana-\(id)", "asana-\(id)", unread ? [ticketsLabel, "UNREAD"] : [ticketsLabel], "\(who) <\(sender)>", subject, minutesAgo, lines.joined(separator: "\n\n") + footer)
        }
        mail("a1", "Robin Ash via Asana", "📥 Robin Ash assigned you a task: Write the winter menu copy [Seaside Café Website]", 2 * day, false,
             ["Robin Ash assigned a task to you", "Assigned to James Brooks Due date \(due) Project Seaside Café Website"], task: (3000101, "Write the winter menu copy"))
        mail("a2", "Robin Ash via Asana", "💬 New comment added on a task assigned to you: Write the winter menu copy", 300, true,
             ["Robin Ash added a comment", "The soup list changes on Monday, so leave room for two more."], task: (3000101, "Write the winter menu copy"))
        mail("a3", "Kai Moreno via Asana", "👋 Kai Moreno mentioned you: Pick photos for the booking page [Seaside Café Website]", day, true,
             ["Kai Moreno added a comment", "@James Brooks which of these three works best for the header?"], task: (3000102, "Pick photos for the booking page"))
        mail("a4", "Kai Moreno via Asana", "💬 New comment on: Move the contact form to the new…", 3 * day, false,
             ["Kai Moreno added a comment", "Spam is down since the switch."], task: (3000103, "Move the contact form to the new spam check"))
        mail("a5", "Kai Moreno via Asana", "New activity: Move the contact form to the new spam check [Seaside Café Website]", 2 * day, false,
             ["Kai Moreno completed this task."], task: (3000103, "Move the contact form to the new spam check"))
        mail("d1", "Asana", "Thursday - tasks due soon: 1, tasks assigned: 3 - Seaside Studio", day + 60, false,
             ["Hi James, here's your daily update of Asana tasks: Write the winter menu copy"], task: nil)
        mail("d2", "Asana", "👉 You have unread notifications", 120, true,
             ["Check out the latest from your team. Your unread notifications Get caught up"], task: nil)
    }

    /// Answers every one-click unsubscribe with 200, so demo mode never reaches the network.
    struct AcceptingTransport: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }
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
            add("vet1", thread: "vet", from: "Northside Vet <reception@northsidevet.example>", subject: "Surgery reminder for Pippin", minutesAgo: day + 200, text: "Pippin's eye procedure is on Friday, with admission at 8:20am. No food after 8pm the night before, and bring his eye drops.")
            add("vet2", thread: "vet", labels: ["SENT"], from: mine, to: "Northside Vet <reception@northsidevet.example>", subject: "Re: Surgery reminder for Pippin", minutesAgo: day + 90, text: "He'll be there. Is there anything we should do differently with his anaesthetic this time?")
            add("vet3", thread: "vet", labels: ["INBOX", "UNREAD"], from: "Northside Vet <reception@northsidevet.example>", subject: "Re: Surgery reminder for Pippin", minutesAgo: 25, text: "We'll keep him on an ECG through the procedure and call you as soon as he's awake.")
            add("power", labels: ["INBOX", "UNREAD", "Label_1"], from: "Bright Energy <billing@brightenergy.example>", subject: "Your electricity bill is ready", minutesAgo: 55, html: """
            <table width="100%" style="font-family:-apple-system,sans-serif"><tr><td>
            <h2 style="margin:0 0 8px">Your electricity bill is ready</h2>
            <p>Amount due: <b>$284.17</b> by 29 December.</p>
            <p>Your usage is down 6% on last quarter.</p>
            </td></tr></table>
            """)
            add("internet", labels: ["INBOX"], from: "Swift Internet <accounts@swiftinternet.example>", subject: "Your plan renews on 17 December", minutesAgo: 200, text: "Your 1000/100 plan renews automatically on 17 December. Nothing to do unless you want to change it.")
            add("coffee", labels: ["INBOX", "UNREAD", "CATEGORY_PROMOTIONS"], from: "Ridgeline Coffee <hello@ridgeline.example>", subject: "Free delivery on beans this week", minutesAgo: 150, html: """
            <html><head><style>.hero{background:url(https://images.ridgeline.example/hero.jpg);padding:24px;color:#fff;background-color:#5a3b2b}</style><script>document.write('tracking')</script></head>
            <body><div class="hero"><h1 style="margin:0">Free delivery on beans this week</h1></div>
            <img src="https://images.ridgeline.example/banner.png" width="560" alt="Coffee beans">
            <p>Single origin, blends and decaf, delivered free until Sunday.</p>
            <p><a href="https://ridgeline.example/beans" onclick="track()">Shop beans</a></p>
            <img src="https://t.ridgeline.example/open.gif" width="1" height="1"></body></html>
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
            add("club", labels: ["INBOX"], from: "Kendo Club <committee@kendoclub.example>", subject: "Last training of the year and the 2027 calendar", minutesAgo: 300, text: "The last training for the year is Sunday 20 December. We start again on 11 January; the full 2027 calendar is attached.", attachments: [FakeGmailServer.Attachment(filename: "calendar-2027.pdf", mimeType: "application/pdf", data: Data("%PDF-1.4\n%calendar\n".utf8))])
            add("otp", labels: ["INBOX", "UNREAD"], from: "Northwind <no-reply@northwind.example>", subject: "Your Northwind sign-in code", minutesAgo: 3, html: "<p>Hi James,</p><p>Your verification code is</p><h1 style=\"letter-spacing:4px\">482 913</h1><p>It expires in 10 minutes. If you didn't try to sign in, you can ignore this email.</p>")
            add("digest", labels: ["INBOX", "UNREAD"], from: "Garden Weekly <digest@gardenweekly.example>", subject: "What to plant in December", minutesAgo: 400, html: "<p>Tomatoes, basil and beans all go in now.</p><p><a href=\"https://gardenweekly.example/dec\">Read the full guide</a></p>")
            list[list.count - 1].headers = [
                GmailHeader(name: "List-Unsubscribe", value: "<mailto:leave@gardenweekly.example?subject=unsubscribe>, <https://gardenweekly.example/unsubscribe/demo>"),
                GmailHeader(name: "List-Unsubscribe-Post", value: "List-Unsubscribe=One-Click"),
                GmailHeader(name: "List-Id", value: "Garden Weekly <weekly.gardenweekly.example>"),
            ]
            add("digest-old", labels: ["INBOX"], from: "Garden Weekly <digest@gardenweekly.example>", subject: "November in the garden", minutesAgo: 20 * day, html: "<p>Mulch before the heat arrives.</p>")
            list[list.count - 1].headers = [
                GmailHeader(name: "List-Unsubscribe", value: "<mailto:leave@gardenweekly.example?subject=unsubscribe>"),
                GmailHeader(name: "List-Id", value: "Garden Weekly <weekly.gardenweekly.example>"),
            ]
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
            let checkout = "[harbourline/web] Checkout keeps the basket after the session expires (PR #1268)"
            add("pr1", thread: "pr", from: "Mia Torres <notifications@repo.example>", subject: checkout, minutesAgo: 300, text: "Mia Torres opened pull request #1268. An expired session now restores the basket instead of emptying it.")
            add("pr2", thread: "pr", from: "CI <notifications@repo.example>", subject: "Re: " + checkout, minutesAgo: 170, html: """
            <table width="100%" cellpadding="0" cellspacing="0" style="background-color:#f6f8fa;font-family:-apple-system,sans-serif"><tr><td style="padding:20px">
            <table width="100%" style="background:#ffffff;border:1px solid #d0d7de;border-radius:6px"><tr><td style="padding:16px">
            <p style="margin:0 0 8px;color:#1f2328"><b>CI</b> finished checks for <b>#1268</b></p>
            <p style="margin:0;color:#1a7f37">&#10003; 214 passed</p><p style="margin:0;color:#cf222e">&#10007; 0 failed</p>
            </td></tr></table><p style="color:#59636e;font-size:12px">You are receiving this because you are subscribed to this thread.</p></td></tr></table>
            """)
            add("pr3", thread: "pr", labels: ["SENT"], from: mine, to: "Mia Torres <notifications@repo.example>", subject: "Re: " + checkout, minutesAgo: 90, text: "Looks good. Could the restored basket keep its discount code too?")
            add("pr4", thread: "pr", labels: ["INBOX", "UNREAD"], from: "Mia Torres <notifications@repo.example>", subject: "Re: " + checkout, minutesAgo: 40, html: "<p>Mia Torres pushed 1 commit to <b>#1268</b>.</p><blockquote>Discount codes come back with the basket now; see the second commit.</blockquote>")
            add("review", labels: ["INBOX", "UNREAD"], from: "Mia Torres <notifications@repo.example>", subject: "[harbourline/web] Upgrade the CMS to 5.12.6 (PR #1271)", minutesAgo: 10, text: "Mia Torres requested your review on harbourline/web#1271.")
            add("bump", labels: ["INBOX", "UNREAD"], from: "Depbot <notifications@repo.example>", subject: "[harbourline/web] Bump symfony/http-client and mailer (PR #1274)", minutesAgo: 80, text: "Bumps symfony/http-client from 7.3.1 to 7.3.4 and symfony/mailer from 7.3.0 to 7.3.4.")
            add("build", labels: ["INBOX"], from: "CI <ci@builds.example>", subject: "Build passed on main", minutesAgo: 120, text: "harbourline/web main: 214 passed, 0 failed, deployed to staging.")
            add("tasks", labels: ["INBOX", "UNREAD"], from: "Taskboard <noreply@taskboard.example>", subject: "Monday: tasks due soon 1, tasks assigned 1", minutesAgo: 240, text: "Hi James, here is your daily update. Server OS upgrade is due today.")
            add("vuln", thread: "vuln", from: "Ravi Kim <ravi@studio.example>", subject: "Critical, actively exploited runtime vulnerability", minutesAgo: day + 100, text: "Services not on the old runtime are unaffected; patching the rest tonight.")
            add("vuln2", thread: "vuln", labels: ["INBOX", "STARRED"], from: "Pat Ng <pat@studio.example>", subject: "Re: Critical, actively exploited runtime vulnerability", minutesAgo: day + 40, text: "Patched staging. Production after the 10pm window.")
            add("timesheet", labels: ["INBOX", "Label_1"], from: "Timesheets <noreply@timesheets.example>", subject: "Your timesheet for last week is due", minutesAgo: 16 * day, text: "Submit by Monday to keep invoicing on track.")
            let notes = ["The staging DNS record now points at the new load balancer.", "Could you confirm the TTL before we switch production?",
                         "Certificates are issued for both hostnames.", "We're in a change freeze until Monday, so production waits.",
                         "Health checks are green on the new targets.", "Please send the exact record values again; the last ones were cut off."]
            var bodies: [String] = []
            for number in 0 ..< 100 {
                let fromDana = number % 2 == 0
                let name = fromDana ? "Dana Cole" : "James Brooks"
                let body = "<p>Hi \(fromDana ? "James" : "Dana"),</p>" + (0 ... number % 3).map { "<p>\(notes[($0 + number) % notes.count])</p>" }.joined()
                    + "<p>Thanks,<br>\(name)</p><p style=\"color:#7f7f7f;font-size:12px\">\(name) | Message \(number + 1)</p>"
                let quoted = bodies.suffix(number % 9).reversed().map { "<p style=\"background:#c6efce;padding:6px\">Earlier message:</p><blockquote>\($0)</blockquote>" }.joined()
                add("dns\(number)", thread: "dns", labels: fromDana ? (number >= 98 ? ["INBOX", "UNREAD"] : ["INBOX"]) : ["SENT"],
                    from: fromDana ? "Dana Cole <dana@client.example>" : mine, to: fromDana ? nil : "Dana Cole <dana@client.example>",
                    subject: number == 0 ? "Staging DNS update" : "Re: Staging DNS update", minutesAgo: Double(100 - number) * 60 + 5,
                    html: "<div class=\"WordSection1\">\(body)\(quoted)</div>")
                bodies.append(body)
            }
        }

        pullRequestMail(index: index) { id, thread, labels, from, subject, minutesAgo, text in
            add(id, thread: thread, labels: labels, from: from, subject: subject, minutesAgo: minutesAgo, text: text)
        }
        jiraMail(index: index) { id, thread, labels, from, subject, minutesAgo, text in
            add(id, thread: thread, labels: labels, from: from, subject: subject, minutesAgo: minutesAgo, text: text)
        }
        asanaMail(index: index, now: now) { id, thread, labels, from, subject, minutesAgo, text in
            add(id, thread: thread, labels: labels, from: from, subject: subject, minutesAgo: minutesAgo, text: text)
        }
        if index == 0 {
            for order in orderMail(now: now) {
                add(order.id, labels: order.labels, from: order.from, subject: order.subject, minutesAgo: order.minutesAgo, text: order.html == nil ? order.text : nil, html: order.html)
            }
        } else {
            for invite in inviteMail(now: now) {
                add(invite.id, labels: ["INBOX", "UNREAD"], from: invite.from, subject: invite.subject, minutesAgo: invite.minutesAgo, text: invite.text,
                    attachments: [FakeGmailServer.Attachment(filename: "invite.ics", mimeType: "application/ics", data: Data(invite.calendar.utf8))])
                list[list.count - 1].calendar = invite.calendar
            }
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

    struct DemoOrder {
        var id: String
        var labels: [String]
        var from: String
        var subject: String
        var minutesAgo: Double
        var text: String
        var html: String?
    }

    /// A made-up shop order with schema.org markup that is on its way, and a delivered one from another made-up shop.
    static func orderMail(now: Date) -> [DemoOrder] {
        let arrives = ISO8601DateFormatter.string(from: now.addingTimeInterval(2 * 86400), timeZone: .current, formatOptions: [.withFullDate])
        let markup = { (status: String) in """
            <script type="application/ld+json">{"@context": "http://schema.org", "@type": "Order", "merchant": {"@type": "Organization", "name": "Northwind Supplies"},
            "orderNumber": "NW-48213", "orderStatus": "http://schema.org/\(status)", "url": "https://northwind.example/orders/NW-48213",
            "acceptedOffer": [{"@type": "Offer", "itemOffered": {"@type": "Product", "name": "Cedar planter box"}}, {"@type": "Offer", "itemOffered": {"@type": "Product", "name": "Potting mix 30 L"}}],
            "orderDelivery": {"@type": "ParcelDelivery", "expectedArrivalUntil": "\(arrives)", "trackingUrl": "https://track.parcels.example/NW48213"}}</script>
            """ }
        let from = "Northwind Supplies <orders@northwind.example>"
        return [
            DemoOrder(id: "order1", labels: [ordersLabel], from: from, subject: "Your Northwind Supplies order #NW-48213 is confirmed", minutesAgo: 2 * 1440, text: "",
                      html: markup("OrderProcessing") + "<h2>Thanks for your order</h2><p>Cedar planter box and Potting mix 30 L.</p><p><a href=\"https://northwind.example/orders/NW-48213\">View your order</a></p>"),
            DemoOrder(id: "order2", labels: [ordersLabel, "INBOX", "UNREAD"], from: from, subject: "Your order #NW-48213 has shipped", minutesAgo: 70, text: "",
                      html: markup("OrderInTransit") + "<h2>Your order is on its way</h2><p><a href=\"https://track.parcels.example/NW48213\">Track your parcel</a></p>"),
            DemoOrder(id: "order3", labels: [ordersLabel], from: "Harbour Books <shipment-tracking@harbourbooks.example>", subject: "Shipped: ‘The Tidewater Atlas’", minutesAgo: 3 * 1440,
                      text: "Your package was shipped! Order # 301-5550123-7788. Arriving Friday."),
            DemoOrder(id: "order4", labels: [ordersLabel], from: "Harbour Books <shipment-tracking@harbourbooks.example>", subject: "Delivered: ‘The Tidewater Atlas’", minutesAgo: 1440 + 300,
                      text: "Your package was delivered. Order # 301-5550123-7788."),
        ]
    }

    struct DemoInvite {
        var id: String
        var from: String
        var subject: String
        var minutesAgo: Double
        var text: String
        var calendar: String
    }

    /// Two made-up invites for tomorrow morning that overlap, so the reader shows a clash.
    static func inviteMail(now: Date) -> [DemoInvite] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))!
        let stamp = { (date: Date) -> String in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .gmt
            formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
            return formatter.string(from: date)
        }
        func ics(uid: String, summary: String, hour: Double, minutes: Double, location: String, organizer: String, attendees: [String]) -> String {
            let start = tomorrow.addingTimeInterval(hour * 3600)
            return (["BEGIN:VCALENDAR", "PRODID:-//Letterbox demo//EN", "VERSION:2.0", "METHOD:REQUEST", "BEGIN:VEVENT",
                     "DTSTART:\(stamp(start))", "DTEND:\(stamp(start.addingTimeInterval(minutes * 60)))", "UID:\(uid)", "SUMMARY:\(summary)", "LOCATION:\(location)",
                     "ORGANIZER;CN=\(organizer):mailto:\(organizer.split(separator: " ").first!.lowercased())@studio.example"]
                    + attendees.map { "ATTENDEE;CN=\($0);PARTSTAT=NEEDS-ACTION:mailto:\($0.split(separator: " ").first!.lowercased())@studio.example" }
                    + ["SEQUENCE:0", "END:VEVENT", "END:VCALENDAR"]).joined(separator: "\r\n")
        }
        return [
            DemoInvite(id: "invite1", from: "Priya Shah <priya@studio.example>", subject: "Invitation: Sprint planning @ 10am", minutesAgo: 95, text: "Priya Shah has invited you to Sprint planning.",
                       calendar: ics(uid: "sprint-planning@studio.example", summary: "Sprint planning", hour: 10, minutes: 60, location: "Room 4", organizer: "Priya Shah", attendees: ["Tom Reid", "Jan Ito", "James Brooks"])),
            DemoInvite(id: "invite2", from: "Tom Reid <tom@studio.example>", subject: "Invitation: Design review @ 10:30am", minutesAgo: 35, text: "Tom Reid has invited you to Design review.",
                       calendar: ics(uid: "design-review@studio.example", summary: "Design review", hour: 10.5, minutes: 45, location: "Video call", organizer: "Tom Reid", attendees: ["Priya Shah", "James Brooks"])),
        ]
    }

    static let tinyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFElEQVR4nGNgYPj/n4GBgYGBAQAYhgH/Y9F7mQAAAABJRU5ErkJggg==")!
}
#endif
