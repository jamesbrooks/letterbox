import Foundation

public enum ConfigParser {
    public static func parse(_ text: String, platform: Platform, file: String = "config.toml") throws(ConfigError) -> AppConfig {
        var document = try TOMLDocument(text: text, file: file)
        let reader = TableReader(document: document, table: document.root, path: [])
        if let overlay = try reader.table(platform.rawValue) {
            document.root = merge(document.root, overlay.table)
            document.overlayPrefix = platform.rawValue
        }
        return try config(from: TableReader(document: document, table: document.root, path: []))
    }

    static func merge(_ base: [String: Any], _ overlay: [String: Any]) -> [String: Any] {
        var result = base
        for (key, value) in overlay {
            if let table = value as? [String: Any], let existing = result[key] as? [String: Any] {
                result[key] = merge(existing, table)
            } else {
                result[key] = value
            }
        }
        return result
    }

    private static func config(from root: TableReader) throws(ConfigError) -> AppConfig {
        var config = AppConfig()
        config.theme = try root.string("theme") ?? config.theme

        if let sync = try root.table("sync") {
            config.sync.recentMessages = try sync.int("recent_messages") ?? config.sync.recentMessages
            config.sync.pollMinutes = try sync.int("poll_minutes") ?? config.sync.pollMinutes
            config.sync.bodyCacheMB = try sync.int("body_cache_mb") ?? config.sync.bodyCacheMB
        }
        if let push = try root.table("push") {
            config.push.enabled = try push.bool("enabled") ?? config.push.enabled
            config.push.gcpProject = try push.string("gcp_project")
            if let relay = try push.string("relay_url") {
                guard let url = URL(string: relay), url.scheme == "https", url.host() != nil else {
                    throw push.error("relay_url", "push.relay_url must be an https URL, such as \"https://letterbox-relay.example.workers.dev\"")
                }
                config.push.relayURL = url
            }
        }
        if let contacts = try root.table("contacts") {
            config.contacts.appleContacts = try contacts.bool("apple_contacts") ?? config.contacts.appleContacts
            config.contacts.workDirectory = try contacts.bool("work_directory") ?? config.contacts.workDirectory
        }
        for account in try root.tables("accounts") ?? [] {
            config.accounts.append(try self.account(from: account))
        }
        if let smtp = try root.table("smtp") {
            for name in smtp.table.keys.sorted() {
                guard let server = try smtp.table(name) else { continue }
                let security = try server.string("security") ?? "tls"
                guard security.lowercased() == "tls" else {
                    throw server.error("security", "smtp.\(name).security must be \"tls\" (implicit TLS, usually port 465); STARTTLS and plain connections aren't supported")
                }
                config.smtp[name] = AppConfig.SMTPServer(
                    host: try server.requiredString("host"),
                    port: try server.int("port") ?? 465,
                    security: security,
                    username: try server.requiredString("username")
                )
            }
        }
        if let compose = try root.table("compose") {
            config.compose.undoSendSeconds = try compose.int("undo_send_seconds") ?? config.compose.undoSendSeconds
        }
        if let reader = try root.table("reader") {
            config.reader.newestFirst = try reader.bool("newest_first") ?? config.reader.newestFirst
            config.reader.loadRemoteImages = try reader.bool("load_remote_images") ?? config.reader.loadRemoteImages
        }
        if let shortcuts = try root.table("shortcuts") {
            config.shortcuts = Shortcuts(raw: shortcuts.table) { key, problem in shortcuts.error(key, problem) }
        }
        if let lenses = try root.table("lenses"), let inline = try lenses.strings("inline") {
            config.lenses.inline = []
            for value in inline {
                guard let kind = LensKind(rawValue: value.lowercased()) else {
                    throw lenses.error("inline", "\"\(value)\" in lenses.inline isn't a lens Letterbox knows; use \(LensKind.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", "))")
                }
                if !config.lenses.inline.contains(kind) { config.lenses.inline.append(kind) }
            }
        }
        if let ai = try root.table("ai") {
            config.ai = try self.ai(from: ai)
        }
        if let bitbucket = try root.table("bitbucket") {
            config.bitbucket.username = try nonEmpty(bitbucket, "username")
            config.bitbucket.token = try nonEmpty(bitbucket, "token").map(APIToken.init)
            if config.bitbucket.username != nil, config.bitbucket.token == nil {
                throw bitbucket.error("username", "bitbucket.username needs bitbucket.token too, a read-only Bitbucket API token")
            }
            if config.bitbucket.token != nil, config.bitbucket.username == nil {
                throw bitbucket.error("token", "bitbucket.token needs bitbucket.username too, the Bitbucket username the token belongs to")
            }
        }
        if let github = try root.table("github") {
            config.github.token = try nonEmpty(github, "token").map(APIToken.init)
        }
        if let sidebar = try root.table("sidebar") {
            config.sidebar = try self.sidebar(from: sidebar, accountIDs: Set(config.accounts.map(\.id)))
        }
        return config
    }

    /// A string with spaces trimmed; empty counts as unset.
    private static func nonEmpty(_ table: TableReader, _ key: String) throws(ConfigError) -> String? {
        guard let value = try table.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    private static func sidebar(from table: TableReader, accountIDs: Set<String>) throws(ConfigError) -> AppConfig.Sidebar {
        var folders: [AppConfig.Folder] = []
        for folder in try table.tables("folders") ?? [] {
            let name = try folder.requiredString("name")
            guard !folders.contains(where: { $0.name.lowercased() == name.lowercased() }) else {
                throw folder.error("name", "sidebar.folders has two folders called \"\(name)\"")
            }
            var labels: [AppConfig.LabelReference] = []
            for entry in try folder.strings("labels") ?? [] {
                let parts = entry.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2, !parts[1].isEmpty, accountIDs.contains(parts[0]) else {
                    throw folder.error("labels", "\"\(entry)\" in sidebar.folders \"\(name)\" should be an account id from [[accounts]], a colon and a Gmail label, such as \"\(accountIDs.sorted().first ?? "personal"):Receipts\"")
                }
                labels.append(AppConfig.LabelReference(accountID: parts[0], name: parts[1]))
            }
            guard !labels.isEmpty else { throw folder.error(nil, "sidebar.folders \"\(name)\" needs labels, such as labels = [\"personal:Receipts\"]") }
            var lens: LensKind?
            if let value = try folder.string("lens") {
                guard let kind = LensKind(rawValue: value.lowercased()) else {
                    throw folder.error("lens", "lens = \"\(value)\" in sidebar.folders \"\(name)\" isn't a lens Letterbox knows; use \(LensKind.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: " or "))")
                }
                lens = kind
            }
            var autoArchive: [LensState] = []
            for value in try folder.strings("auto_archive") ?? [] {
                guard let lens else { throw folder.error("auto_archive", "sidebar.folders \"\(name)\" sets auto_archive without a lens, such as lens = \"pull-requests\"") }
                guard let state = lens.autoArchiveStates[value.lowercased()] else {
                    throw folder.error("auto_archive", "\"\(value)\" in auto_archive for sidebar.folders \"\(name)\" should be one of \(lens.autoArchiveStates.keys.sorted().joined(separator: ", "))")
                }
                if !autoArchive.contains(state) { autoArchive.append(state) }
            }
            var order = LensOrder.state
            if let value = try folder.string("order") {
                guard lens != nil else { throw folder.error("order", "sidebar.folders \"\(name)\" sets order without a lens, such as lens = \"pull-requests\"") }
                guard let parsed = LensOrder(rawValue: value.lowercased()) else {
                    throw folder.error("order", "order = \"\(value)\" in sidebar.folders \"\(name)\" should be \(LensOrder.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: " or "))")
                }
                order = parsed
            }
            folders.append(AppConfig.Folder(name: name, icon: try folder.string("icon") ?? "folder", labels: labels, lens: lens, autoArchive: autoArchive, order: order))
        }

        var favourites: [AppConfig.Favourite] = []
        for entry in try table.strings("favourites") ?? [] {
            let favourite: AppConfig.Favourite
            if let mailbox = Mailbox(rawValue: entry.lowercased()) {
                favourite = .mailbox(mailbox)
            } else if let folder = folders.first(where: { $0.name.lowercased() == entry.lowercased() }) {
                favourite = .folder(folder)
            } else {
                throw table.error("favourites", "\"\(entry)\" in sidebar.favourites isn't inbox, sent, drafts, flagged or the name of a [[sidebar.folders]] entry")
            }
            if !favourites.contains(favourite) { favourites.append(favourite) }
        }
        let rest = Mailbox.allCases.map { AppConfig.Favourite.mailbox($0) } + folders.map { .folder($0) }
        for favourite in rest where !favourites.contains(favourite) { favourites.append(favourite) }
        return AppConfig.Sidebar(favourites: favourites)
    }

    private static func ai(from table: TableReader) throws(ConfigError) -> AppConfig.AI {
        var ai = AppConfig.AI()
        ai.enabled = try table.bool("enabled") ?? ai.enabled
        if let model = try table.string("model") {
            guard !model.trimmingCharacters(in: .whitespaces).isEmpty else { throw table.error("model", "ai.model can't be empty; use a model name such as \"claude-haiku-5-5\"") }
            ai.model = model
        }
        if let effort = try table.string("effort") {
            guard ["low", "medium", "high"].contains(effort.lowercased()) else { throw table.error("effort", "ai.effort must be \"low\", \"medium\" or \"high\"") }
            ai.effort = effort.lowercased()
        }
        if let limit = try table.int("daily_limit") {
            guard limit >= 1 else { throw table.error("daily_limit", "ai.daily_limit must be 1 or more; use enabled = false to turn Claude off") }
            ai.dailyLimit = limit
        }
        if let path = try table.string("claude_path") {
            guard path.hasPrefix("/") || path.hasPrefix("~/") else { throw table.error("claude_path", "ai.claude_path must be a full path, such as \"~/.local/bin/claude\"") }
            ai.claudePath = path
        }
        if let summary = try table.string("summary") {
            guard let mode = AppConfig.AI.SummaryMode(rawValue: summary.lowercased()) else { throw table.error("summary", "ai.summary must be \"auto\" or \"click\"") }
            ai.summary = mode
        }
        if let minimum = try table.int("summary_min_messages") {
            guard minimum >= 2 else { throw table.error("summary_min_messages", "ai.summary_min_messages must be 2 or more") }
            ai.summaryMinMessages = minimum
        }
        return ai
    }

    private static func account(from table: TableReader) throws(ConfigError) -> AppConfig.Account {
        var account = AppConfig.Account(
            id: try table.requiredString("id"),
            name: try table.requiredString("name"),
            gmail: try table.requiredString("gmail")
        )
        account.notifications = try table.bool("notifications") ?? true
        for identity in try table.tables("identities") ?? [] {
            account.identities.append(AppConfig.Identity(
                address: try identity.requiredString("address"),
                name: try identity.requiredString("name"),
                isDefault: try identity.bool("default") ?? false,
                catchAllDomain: try identity.string("catch_all_domain"),
                sendVia: try identity.requiredString("send_via"),
                saveToSent: try identity.bool("save_to_sent") ?? false
            ))
        }
        return account
    }
}
