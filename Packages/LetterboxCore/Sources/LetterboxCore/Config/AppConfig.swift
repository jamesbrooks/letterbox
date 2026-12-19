import Foundation

public enum Platform: String, Sendable {
    case macos, ios

    public static var current: Platform {
        #if os(iOS)
        .ios
        #else
        .macos
        #endif
    }
}

public struct AppConfig: Equatable, Sendable {
    public var theme = "baseline"
    public var sync = Sync()
    public var push = Push()
    public var contacts = Contacts()
    public var accounts: [Account] = []
    public var smtp: [String: SMTPServer] = [:]
    public var compose = Compose()
    public var reader = Reader()
    public var shortcuts = Shortcuts()
    public var sidebar = Sidebar()
    public var lenses = Lenses()
    public var ai = AI()
    public var bitbucket = Bitbucket()
    public var github = GitHub()

    public init() {}

    /// `[bitbucket]`: a read-only API token for live pull request state; on the Mac it wins over the Keychain item.
    public struct Bitbucket: Equatable, Sendable {
        public var username: String?
        public var token: APIToken?

        public var credentials: BitbucketCredentials? {
            guard let username, let token else { return nil }
            return BitbucketCredentials(username: username, token: token.value)
        }
    }

    /// `[github]`: a read-only token for the REST API; on the Mac it wins over `gh`.
    public struct GitHub: Equatable, Sendable {
        public var token: APIToken?
    }

    /// `[ai]`: quick Claude calls on the Mac through the logged-in `claude` CLI.
    public struct AI: Equatable, Sendable {
        public enum SummaryMode: String, Sendable, CaseIterable {
            case auto, click
        }

        public var enabled = true
        public var model = "claude-haiku-5-5"
        public var effort = "low"
        public var dailyLimit = 300
        public var claudePath: String?
        public var summary = SummaryMode.auto
        public var summaryMinMessages = 4

        public init() {}
    }

    /// `[lenses] inline`: lenses whose state shows on rows and in the reader outside lens folders.
    public struct Lenses: Equatable, Sendable {
        public var inline: [LensKind] = [.orders]
    }

    public struct Sync: Equatable, Sendable {
        public var recentMessages = 1500
        public var pollMinutes = 5
        public var bodyCacheMB = 200
    }

    public struct Push: Equatable, Sendable {
        public var enabled = true
        public var gcpProject: String?
        /// The push relay the iPhone registers with; the Mac ignores it.
        public var relayURL: URL?
    }

    public struct Contacts: Equatable, Sendable {
        public var appleContacts = false
        public var workDirectory = true
    }

    public struct Account: Equatable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var gmail: String
        public var notifications = true
        public var identities: [Identity] = []
    }

    public struct Identity: Hashable, Sendable {
        public var address: String
        public var name: String
        public var isDefault = false
        public var catchAllDomain: String?
        public var sendVia: String
        public var saveToSent = false
    }

    public struct SMTPServer: Equatable, Sendable {
        public var host: String
        public var port = 465
        public var security = "tls"
        public var username: String
    }

    public struct Compose: Equatable, Sendable {
        public var undoSendSeconds = 5
    }

    public struct Reader: Equatable, Sendable {
        public var newestFirst = false
        public var loadRemoteImages = true
    }

    /// The sidebar's top group: the unified mailboxes and `[[sidebar.folders]]`, in the order `[sidebar] favourites` gives.
    public struct Sidebar: Equatable, Sendable {
        public var favourites: [Favourite] = Mailbox.allCases.map { .mailbox($0) }

        public var folders: [Folder] {
            favourites.compactMap { if case .folder(let folder) = $0 { folder } else { nil } }
        }
    }

    public enum Favourite: Hashable, Sendable {
        case mailbox(Mailbox)
        case folder(Folder)
    }

    /// One or more Gmail labels shown as one folder, from either account.
    public struct Folder: Hashable, Sendable {
        public var name: String
        public var icon = "folder"
        public var labels: [LabelReference]
        /// The kind of notification mail the folder holds, which groups its emails into items.
        public var lens: LensKind?
        /// Item states that archive the item's emails when reached.
        public var autoArchive: [LensState] = []
        public var order: LensOrder = .state
    }

    /// A label named in the config as `account:Label name`.
    public struct LabelReference: Hashable, Sendable {
        public var accountID: String
        public var name: String
    }
}

/// A token read from the config; prints as `<redacted>` so it never lands in logs or dumps.
public struct APIToken: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let value: String

    public init(_ value: String) {
        self.value = value
    }

    public var description: String { "<redacted>" }
    public var debugDescription: String { "<redacted>" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}
