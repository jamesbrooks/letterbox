import Foundation
import LetterboxCore

func encoded(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return try encoder.encode(value) + Data("\n".utf8)
}

func mailReader() throws -> MailReader {
    let file = ConfigFolder.iCloud.configFile
    guard let text = try? String(contentsOf: file, encoding: .utf8) else {
        throw ConfigError(file: file.path(percentEncoded: false), problem: "couldn't be read. Open Letterbox once to create it.")
    }
    let config = try ConfigParser.parse(text, platform: .macos)
    let app = NSDictionary(contentsOf: URL(filePath: "/Applications/Letterbox.app/Contents/Info.plist"))
    let transport = URLSessionTransport()
    var clients: [String: GmailClient] = [:]
    if let oauth = OAuthConfiguration(clientID: app?["LBGoogleClientID"] as? String) {
        for account in config.accounts {
            let tokens = AccessTokenProvider(accountID: account.id, oauth: OAuthClient(configuration: oauth, transport: transport), store: KeychainTokenStore())
            clients[account.id] = GmailClient(transport: transport, tokens: tokens)
        }
    }
    return MailReader(cache: try MailCache.readOnly(at: MailCache.defaultURL), accounts: config.accounts) { [clients] in clients[$0] }
}

func run(_ command: CLIArguments.Command) async throws -> Data {
    switch command {
    case .help: Data((CLIArguments.help + "\n").utf8)
    case .accounts: try encoded(mailReader().accounts())
    case .search(let query, let account, let limit, let remote): try encoded(await mailReader().search(query, account: account, limit: limit, remote: remote))
    case .show(let reference, let html): try encoded(await mailReader().show(reference, html: html))
    case .thread(let reference): try encoded(await mailReader().thread(reference))
    case .attachment(let reference, let part, let out): try encoded(await mailReader().attachments(reference, part: part, into: URL(filePath: out, directoryHint: .isDirectory)))
    }
}

do {
    let command = try CLIArguments.parse(Array(CommandLine.arguments.dropFirst()))
    try FileHandle.standardOutput.write(contentsOf: await run(command))
} catch {
    let message = (try? encoded(["error": CLIFailure.text(error)])) ?? Data("{\"error\": \"unknown\"}\n".utf8)
    try? FileHandle.standardError.write(contentsOf: message)
    exit(error is CLIUsageError ? 2 : 1)
}
