import Foundation
#if os(macOS)
import CoreServices
#endif

/// Calls back when something in a folder changes, until stopped.
public protocol FolderWatcher: AnyObject, Sendable {
    func stop()
}

#if os(macOS)
/// Sees every write to the folder, coordinated or not, so editors that save in place still reload the config.
final class FSEventsFolderWatcher: FolderWatcher, @unchecked Sendable {
    private final class Handler {
        let onChange: @Sendable () -> Void
        init(_ onChange: @escaping @Sendable () -> Void) { self.onChange = onChange }
    }

    private let queue = DispatchQueue(label: "net.jamesbrooks.letterbox.folder-watcher")
    private var stream: FSEventStreamRef?
    private let handler: Unmanaged<Handler>

    init(url: URL, latency: TimeInterval = 0.25, onChange: @escaping @Sendable () -> Void) {
        handler = Unmanaged.passRetained(Handler(onChange))
        var context = FSEventStreamContext(version: 0, info: handler.toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue().onChange()
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        stream = FSEventStreamCreate(nil, callback, &context, [url.resolvingSymlinksInPath().path] as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags)
        if let stream {
            FSEventStreamSetDispatchQueue(stream, queue)
            FSEventStreamStart(stream)
        }
    }

    func stop() {
        queue.sync {
            guard let stream else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    deinit {
        stop()
        handler.release()
    }
}
#endif

/// Hears coordinated changes to the folder and its files, which is how iCloud Drive and the Files app write on iOS.
final class PresenterFolderWatcher: NSObject, NSFilePresenter, FolderWatcher, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue
    private let onChange: @Sendable () -> Void

    init(url: URL, onChange: @escaping @Sendable () -> Void) {
        presentedItemURL = url
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "net.jamesbrooks.letterbox.folder-presenter"
        presentedItemOperationQueue = queue
        self.onChange = onChange
        super.init()
        NSFileCoordinator.addFilePresenter(self)
    }

    func stop() {
        NSFileCoordinator.removeFilePresenter(self)
    }

    func presentedItemDidChange() { onChange() }
    func presentedSubitemDidChange(at url: URL) { onChange() }
    func presentedSubitemDidAppear(at url: URL) { onChange() }
    func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) { onChange() }
    func accommodatePresentedSubitemDeletion(at url: URL, completionHandler: @escaping @Sendable (Error?) -> Void) {
        onChange()
        completionHandler(nil)
    }
}
