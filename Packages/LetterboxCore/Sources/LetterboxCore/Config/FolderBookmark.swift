import Foundation

/// Remembers a folder the user picked, so a sandboxed app can open it again after relaunch.
public struct FolderBookmark: Sendable {
    public static let defaultKey = "configFolderBookmark"

    private let key: String
    private let defaults: @Sendable () -> UserDefaults

    public init(key: String = defaultKey, defaults: @escaping @Sendable () -> UserDefaults = { .standard }) {
        self.key = key
        self.defaults = defaults
    }

    public var isSaved: Bool { defaults().data(forKey: key) != nil }

    /// Saves a bookmark to a folder; on iOS the URL must be one the Files picker returned, with access started.
    public func save(_ url: URL) throws {
        defaults().set(try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil), forKey: key)
    }

    /// The saved folder, or nil when none was saved or it can't be found. A stale bookmark is saved again.
    public func resolve() -> URL? {
        guard let data = defaults().data(forKey: key) else { return nil }
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            if stale {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                try? save(url)
            }
            return url
        } catch {
            Log.config.error("Couldn't resolve the config folder bookmark: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    public func clear() {
        defaults().removeObject(forKey: key)
    }
}
