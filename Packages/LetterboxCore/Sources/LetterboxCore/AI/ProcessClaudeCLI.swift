#if os(macOS)
import Foundation

/// Runs the logged-in `claude` CLI headless, from an empty folder with a bare environment so no project settings load.
public final class ProcessClaudeCLI: ClaudeCLI, @unchecked Sendable {
    private let lock = NSLock()
    private var located: [String: URL?] = [:]
    let workingDirectory: URL

    public init(workingDirectory: URL = URL.applicationSupportDirectory.appending(path: "Letterbox/claude")) {
        self.workingDirectory = workingDirectory
    }

    public func call(_ request: ClaudeRequest) async throws -> Data {
        guard let claude = locate(request.claudePath) else { throw AIError.missingCLI }
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        let arguments = Self.arguments(for: request)
        let directory = workingDirectory
        let (status, out, err, timedOut) = try await Task.detached {
            try Self.launch(claude, arguments, input: Data(request.prompt.utf8), directory: directory, timeout: request.timeout)
        }.value
        if timedOut { throw AIError.timedOut }
        if status != 0, out.isEmpty {
            let message = String(decoding: err, as: UTF8.self)
            if message.localizedCaseInsensitiveContains("not logged in") || message.contains("/login") { throw AIError.loggedOut }
            throw AIError.failed(message.split(separator: "\n").first.map(String.init) ?? "")
        }
        return out
    }

    static func arguments(for request: ClaudeRequest) -> [String] {
        ["-p", "--model", request.model, "--effort", request.effort, "--tools", "", "--strict-mcp-config", "--disable-slash-commands",
         "--no-session-persistence", "--setting-sources", "", "--output-format", "json", "--system-prompt", request.system,
         "--json-schema", request.schema]
    }

    private func locate(_ configured: String?) -> URL? {
        lock.withLock {
            let key = configured ?? ""
            if let found = located[key] { return found }
            let home = FileManager.default.homeDirectoryForCurrentUser
            let expand = { (path: String) in path.hasPrefix("~/") ? home.appending(path: String(path.dropFirst(2))).path : path }
            let found: URL?
            if let configured {
                found = FileManager.default.isExecutableFile(atPath: expand(configured)) ? URL(fileURLWithPath: expand(configured)) : nil
            } else {
                let local = home.appending(path: ".local/bin/claude").path
                found = FileManager.default.isExecutableFile(atPath: local) ? URL(fileURLWithPath: local) : Self.fromLoginShell()
            }
            if found != nil { located[key] = found }
            return found
        }
    }

    private static func fromLoginShell() -> URL? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        guard let (status, out, _, _) = try? launch(URL(fileURLWithPath: shell), ["-lc", "command -v claude"], input: nil, directory: nil, timeout: 5), status == 0 else { return nil }
        let path = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
    }

    /// The few variables the CLI needs to find its login; PATH gains the CLI's own folder.
    static func environment(for executable: URL) -> [String: String] {
        let current = ProcessInfo.processInfo.environment
        var environment: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "LANG", "SHELL", "TMPDIR"] { environment[key] = current[key] }
        environment["HOME"] = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
        environment["PATH"] = [executable.deletingLastPathComponent().path, "/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin"].joined(separator: ":")
        return environment
    }

    private static func launch(_ executable: URL, _ arguments: [String], input: Data?, directory: URL?, timeout: TimeInterval) throws -> (Int32, Data, Data, Bool) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment(for: executable)
        if let directory { process.currentDirectoryURL = directory }
        let out = Pipe()
        let err = Pipe()
        let stdin = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        try process.run()
        if let input {
            DispatchQueue.global().async {
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
            }
        }
        let timedOut = Locked(false)
        let timer = DispatchWorkItem {
            guard process.isRunning else { return }
            timedOut.withLock { $0 = true }
            process.terminate()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        let group = DispatchGroup()
        let errData = Locked(Data())
        group.enter()
        DispatchQueue.global().async {
            errData.withLock { $0 = err.fileHandleForReading.readDataToEndOfFile() }
            group.leave()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        timer.cancel()
        return (process.terminationStatus, outData, errData.withLock { $0 }, timedOut.withLock { $0 })
    }
}
#endif
