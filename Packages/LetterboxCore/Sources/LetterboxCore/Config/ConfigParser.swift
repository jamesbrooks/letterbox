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
        return config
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
