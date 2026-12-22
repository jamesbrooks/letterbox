import Foundation
import Testing
@testable import LetterboxCore

struct ConfigParserTests {
    static let example = try! String(contentsOf: ConfigFolder.starterURL(for: "config")!, encoding: .utf8)

    @Test func parsesTheFullExample() throws {
        let config = try ConfigParser.parse(Self.example, platform: .macos)

        #expect(config.theme == "baseline")
        #expect(config.sync == AppConfig.Sync(recentMessages: 1500, pollMinutes: 5, bodyCacheMB: 200))
        #expect(config.push == AppConfig.Push(enabled: true, gcpProject: "letterbox-personal"))
        #expect(config.contacts == AppConfig.Contacts(appleContacts: false, workDirectory: true))
        #expect(config.accounts.map(\.id) == ["personal", "work"])

        let personal = config.accounts[0]
        #expect(personal.name == "Personal")
        #expect(personal.gmail == "me@gmail.com")
        #expect(personal.notifications)
        #expect(personal.identities == [AppConfig.Identity(
            address: "me@example.com", name: "Your Name", isDefault: true,
            catchAllDomain: "example.com", sendVia: "mailhost", saveToSent: true
        )])

        let work = config.accounts[1]
        #expect(work.gmail == "me@company.example")
        #expect(work.identities == [AppConfig.Identity(
            address: "me@company.example", name: "Your Name", isDefault: true,
            catchAllDomain: nil, sendVia: "gmail", saveToSent: false
        )])

        #expect(config.smtp == ["mailhost": AppConfig.SMTPServer(
            host: "smtp.mailhost.example", port: 465, security: "tls", username: "me@mailhost.example"
        )])
        #expect(config.compose.undoSendSeconds == 5)
        #expect(config.reader.newestFirst == false)
        #expect(config.reader.loadRemoteImages)
        #expect(config.shortcuts[.archive] == Shortcut(key: .character("a"), modifiers: [.control, .command]))
        #expect(config.shortcuts.problems.isEmpty)
    }

    @Test func relayURLIsAnHTTPSURLThePhoneCanOverride() throws {
        let text = """
        [push]
        relay_url = "https://relay.example.com"

        [ios.push]
        relay_url = "https://phone-relay.example.com"
        """
        #expect(try ConfigParser.parse(text, platform: .macos).push.relayURL == URL(string: "https://relay.example.com"))
        #expect(try ConfigParser.parse(text, platform: .ios).push.relayURL == URL(string: "https://phone-relay.example.com"))
        #expect(try ConfigParser.parse("", platform: .ios).push.relayURL == nil)
        #expect {
            try ConfigParser.parse("[push]\nenabled = true\nrelay_url = \"http://relay.example.com\"", platform: .ios)
        } throws: { error in
            let error = error as? ConfigError
            return error?.line == 3 && error?.problem.contains("https") == true
        }
    }

    @Test func emptyFileGivesDefaults() throws {
        #expect(try ConfigParser.parse("", platform: .macos) == AppConfig())
    }

    @Test func platformSectionOverridesTopLevelKeys() throws {
        let text = """
        theme = "baseline"

        [sync]
        recent_messages = 1500
        poll_minutes = 5

        [macos]
        theme = "slate"

        [macos.sync]
        poll_minutes = 2

        [ios]
        theme = "plum"
        """
        let mac = try ConfigParser.parse(text, platform: .macos)
        #expect(mac.theme == "slate")
        #expect(mac.sync.pollMinutes == 2)
        #expect(mac.sync.recentMessages == 1500)

        let phone = try ConfigParser.parse(text, platform: .ios)
        #expect(phone.theme == "plum")
        #expect(phone.sync.pollMinutes == 5)
    }

    @Test func phoneCanKeepLessMailThanTheMac() throws {
        let text = "[sync]\nrecent_messages = 1500\nbody_cache_mb = 200\n\n[ios.sync]\nrecent_messages = 500\nbody_cache_mb = 50\n"
        let mac = try ConfigParser.parse(text, platform: .macos)
        let phone = try ConfigParser.parse(text, platform: .ios)
        #expect(mac.sync.recentMessages == 1500 && mac.sync.bodyCacheMB == 200)
        #expect(phone.sync.recentMessages == 500 && phone.sync.bodyCacheMB == 50)
    }

    @Test func readerOrderCanBeOverriddenPerPlatform() throws {
        let text = """
        [reader]
        newest_first = false

        [macos.reader]
        newest_first = true
        """
        #expect(try ConfigParser.parse(text, platform: .macos).reader.newestFirst)
        #expect(try ConfigParser.parse(text, platform: .ios).reader.newestFirst == false)
        #expect(try ConfigParser.parse("[reader]\nnewest_first = true", platform: .ios).reader.newestFirst)
    }

    @Test func remoteImagesLoadByDefaultAndCanBeBlocked() throws {
        #expect(try ConfigParser.parse("", platform: .macos).reader.loadRemoteImages)
        let text = """
        [reader]
        load_remote_images = true

        [ios.reader]
        load_remote_images = false
        """
        #expect(try ConfigParser.parse(text, platform: .macos).reader.loadRemoteImages)
        #expect(try ConfigParser.parse(text, platform: .ios).reader.loadRemoteImages == false)
    }

    @Test func floatingPanesAreOffUnlessAsked() throws {
        #expect(try ConfigParser.parse("", platform: .macos).window.floatingPanes == false)
        #expect(try ConfigParser.parse(Self.example, platform: .macos).window.floatingPanes == false)
        #expect(try ConfigParser.parse("[window]\nfloating_panes = true", platform: .macos).window.floatingPanes)
    }

    @Test func fillPanelIsOnUnlessTurnedOff() throws {
        #expect(try ConfigParser.parse("", platform: .macos).codes.fillPanel)
        #expect(try ConfigParser.parse(Self.example, platform: .macos).codes.fillPanel)
        #expect(try ConfigParser.parse("[codes]\nfill_panel = false", platform: .macos).codes.fillPanel == false)
    }

    @Test func syntaxErrorReportsFileAndLine() {
        let text = """
        theme = "baseline"

        [sync]
        poll_minutes = = 5
        """
        #expect {
            try ConfigParser.parse(text, platform: .macos)
        } throws: { error in
            let error = error as? ConfigError
            return error?.file == "config.toml" && error?.line == 4 && error?.problem.isEmpty == false
        }
    }

    @Test func wrongTypeReportsKeyAndLine() {
        let text = """
        theme = "baseline"

        [sync]
        recent_messages = 1500
        poll_minutes = "often"
        """
        #expect(throws: ConfigError(file: "config.toml", line: 5, problem: "sync.poll_minutes should be a whole number")) {
            try ConfigParser.parse(text, platform: .macos)
        }
    }

    @Test func wrongTypeInPlatformSectionPointsAtThatLine() {
        let text = """
        theme = "baseline"

        [macos]
        theme = 3
        """
        #expect(throws: ConfigError(file: "config.toml", line: 4, problem: "theme should be a string")) {
            try ConfigParser.parse(text, platform: .macos)
        }
    }

    @Test func missingRequiredAccountKeyIsReported() {
        let text = """
        [[accounts]]
        id = "personal"
        name = "Personal"
        """
        #expect(throws: ConfigError(file: "config.toml", line: 1, problem: "accounts.gmail is missing")) {
            try ConfigParser.parse(text, platform: .macos)
        }
    }

    @Test func onlyImplicitTLSIsAcceptedForSMTP() {
        let text = """
        [smtp.purelymail]
        host = "smtp.mailhost.example"
        port = 587
        security = "starttls"
        username = "login@mailhost.example"
        """
        #expect(throws: ConfigError(file: "config.toml", line: 4, problem: "smtp.purelymail.security must be \"tls\" (implicit TLS, usually port 465); STARTTLS and plain connections aren't supported")) {
            try ConfigParser.parse(text, platform: .macos)
        }
    }
}

struct SidebarConfigTests {
    static let accounts = """
    [[accounts]]
    id = "personal"
    name = "Personal"
    gmail = "me@example.com"

    [[accounts]]
    id = "work"
    name = "Work"
    gmail = "me@company.example"

    """

    @Test func foldersSitWhereFavouritesPutThemAndMailboxesAlwaysShow() throws {
        let config = try ConfigParser.parse(Self.accounts + """
        [sidebar]
        favourites = ["Inbox", "Pull Requests", "sent"]

        [[sidebar.folders]]
        name = "Pull Requests"
        labels = ["personal:Pull Requests", "work: Code: Reviews"]

        [[sidebar.folders]]
        name = "Receipts"
        icon = "cart"
        labels = ["personal:Receipts"]
        """, platform: .macos)

        let requests = AppConfig.Folder(name: "Pull Requests", labels: [
            AppConfig.LabelReference(accountID: "personal", name: "Pull Requests"),
            AppConfig.LabelReference(accountID: "work", name: "Code: Reviews"),
        ])
        let receipts = AppConfig.Folder(name: "Receipts", icon: "cart", labels: [AppConfig.LabelReference(accountID: "personal", name: "Receipts")])
        #expect(config.sidebar.favourites == [.mailbox(.inbox), .folder(requests), .mailbox(.sent), .mailbox(.drafts), .mailbox(.flagged), .folder(receipts)])
        #expect(try ConfigParser.parse("", platform: .macos).sidebar.favourites == Mailbox.allCases.map { .mailbox($0) })
    }

    @Test func mistakesNameTheEntry() {
        func problem(_ sidebar: String) -> String? {
            do {
                _ = try ConfigParser.parse(Self.accounts + sidebar, platform: .macos)
                return nil
            } catch {
                return error.problem
            }
        }
        #expect(problem("[sidebar]\nfavourites = [\"inbox\", \"Nope\"]")?.contains("\"Nope\" in sidebar.favourites") == true)
        #expect(problem("[[sidebar.folders]]\nname = \"PRs\"\nlabels = [\"home:PRs\"]")?.contains("\"home:PRs\"") == true)
        #expect(problem("[[sidebar.folders]]\nname = \"PRs\"\nlabels = [\"PRs\"]")?.contains("account id") == true)
        #expect(problem("[[sidebar.folders]]\nname = \"PRs\"")?.contains("needs labels") == true)
        #expect(problem("[[sidebar.folders]]\nname = \"PRs\"\nlabels = [\"personal:A\"]\n[[sidebar.folders]]\nname = \"prs\"\nlabels = [\"work:B\"]")?.contains("two folders") == true)
    }
}
