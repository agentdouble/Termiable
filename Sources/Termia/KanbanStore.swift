import CoreServices
import Darwin
import Foundation

struct KanbanStore {
    typealias FlockHandler = (Int32, Int32) -> Int32

    let url: URL
    private let flockHandler: FlockHandler

    init(url: URL, flockHandler: @escaping FlockHandler = { flock($0, $1) }) {
        self.url = url
        self.flockHandler = flockHandler
    }

    static func defaultURL(for workspaceStore: WorkspaceStore) -> URL {
        if let override = ProcessInfo.processInfo.environment["MIMPLI_KANBAN_FILE"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath).standardizedFileURL
        }
        let standardWorkspace = WorkspaceStore().url.standardizedFileURL
        if workspaceStore.url.standardizedFileURL != standardWorkspace {
            return workspaceStore.url.deletingLastPathComponent().appendingPathComponent("kanban.json")
        }
        let isProd = Bundle.main.bundleIdentifier == "com.agentdouble.termia"
        let fileName = isProd ? "kanban.json" : "kanban-dev.json"
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/state/mimpli", isDirectory: true)
            .appendingPathComponent(fileName)
    }

    func load() throws -> (document: KanbanBoardDocument, rawData: Data?) {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return (KanbanBoardDocument(), nil)
        }
        if data.isEmpty {
            return (KanbanBoardDocument(), data)
        }
        let decoded = try JSONDecoder().decode(KanbanBoardDocument.self, from: data)
        return (decoded, data)
    }

    @discardableResult
    func save(_ document: KanbanBoardDocument) throws -> Data {
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(document)
        data.append(0x0a)
        try data.write(to: url, options: .atomic)
        return data
    }

    var lockURL: URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).lock")
    }

    private func withFileLock<T>(_ body: () throws -> T) throws -> T {
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let err = errno
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        defer { close(fd) }
        while flockHandler(fd, LOCK_EX) != 0 {
            let err = errno
            if err == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        defer { _ = flockHandler(fd, LOCK_UN) }
        return try body()
    }

    /// Reloads the latest on-disk board before mutating so concurrent external edits (e.g. from `sf` or AI agents)
    /// are preserved, then writes atomically while coordinating with external writers via a sibling `.lock` file.
    func mutate(_ transform: (inout KanbanBoardDocument) throws -> Void) throws -> (document: KanbanBoardDocument, rawData: Data) {
        try withFileLock {
            var current = try load().document
            try transform(&current)
            let data = try save(current)
            return (current, data)
        }
    }
}

/// Watches the directory containing `kanban.json` with macOS FSEvents so external edits
/// (including atomic rewrites from `sf` or AI tools) refresh the board live.
final class KanbanWatcher {
    private final class WeakBox {
        weak var watcher: KanbanWatcher?
        init(_ watcher: KanbanWatcher) { self.watcher = watcher }
    }

    private let callbackQueue = DispatchQueue(label: "Mimpli.Kanban.FSEvents", qos: .utility)
    private var stream: FSEventStreamRef?
    private var watchedFileURL: URL?
    private var pendingDebounce: DispatchWorkItem?
    var onChange: (() -> Void)?

    deinit {
        stop()
    }

    func watch(fileURL: URL) {
        let target = fileURL.standardizedFileURL
        guard watchedFileURL != target || stream == nil else { return }
        stop()

        let directory = target.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let watchRoot = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let fileName = target.lastPathComponent

        let box = WeakBox(self)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passRetained(box).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                _ = Unmanaged<WeakBox>.fromOpaque(pointer).retain()
                return pointer
            },
            release: { pointer in
                guard let pointer else { return }
                Unmanaged<WeakBox>.fromOpaque(pointer).release()
            },
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer
        )
        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, _, _ in
            guard let info else { return }
            let box = Unmanaged<WeakBox>.fromOpaque(info).takeUnretainedValue()
            guard let watcher = box.watcher else { return }
            let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            if numEvents == 0 || paths.contains(where: { watcher.matches($0) }) {
                watcher.scheduleChange()
            }
        }
        watchedFileURL = target
        watchedFileName = fileName

        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            [watchRoot] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.1,
            flags
        ) else {
            Unmanaged<WeakBox>.fromOpaque(context.info!).release()
            watchedFileURL = nil
            watchedFileName = nil
            return
        }
        Unmanaged<WeakBox>.fromOpaque(context.info!).release()

        FSEventStreamSetDispatchQueue(created, callbackQueue)
        if FSEventStreamStart(created) {
            stream = created
        } else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            watchedFileURL = nil
            watchedFileName = nil
        }
    }

    func stop() {
        pendingDebounce?.cancel()
        pendingDebounce = nil
        if let stream {
            self.stream = nil
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        watchedFileURL = nil
        watchedFileName = nil
    }

    private var watchedFileName: String?

    private func matches(_ eventPath: String) -> Bool {
        guard let fileName = watchedFileName else { return true }
        let name = URL(fileURLWithPath: eventPath).lastPathComponent
        return name == fileName || name.isEmpty || eventPath == watchedFileURL?.deletingLastPathComponent().path
    }

    private func scheduleChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self, stream != nil else { return }
            pendingDebounce?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, stream != nil else { return }
                pendingDebounce = nil
                onChange?()
            }
            pendingDebounce = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        }
    }
}
