import AppUI
import RemoteSSH
import CoreServices
import Foundation

/// Watches local repository and `.git` directories with macOS FSEvents so Git Diff updates in real time.
public final class GitDiffWatcher {
    private final class WeakBox {
        weak var watcher: GitDiffWatcher?
        init(_ watcher: GitDiffWatcher) { self.watcher = watcher }
    }

    private let callbackQueue = DispatchQueue(label: "Mimpli.GitDiff.FSEvents", qos: .utility)
    private var stream: FSEventStreamRef?
    public var isWatching: Bool { stream != nil }
    private var watchedPaths: [String] = []
    private var pendingDebounce: DispatchWorkItem?
    public var onChange: (() -> Void)?

    deinit {
        stop()
    }

    public func watch(paths: [String]) {
        let normalized = Self.canonicalWatchRoots(paths)
        guard normalized != watchedPaths else { return }
        stop()
        guard !normalized.isEmpty else { return }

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
            if numEvents == 0 || paths.contains(where: { !GitDiffWatcher.shouldIgnore(path: $0) }) {
                watcher.scheduleChange()
            }
        }
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            normalized as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.15,
            flags
        ) else {
            Unmanaged<WeakBox>.fromOpaque(context.info!).release()
            return
        }
        // FSEventStreamCreate retains context.info via our retain callback; balance our initial passRetained.
        Unmanaged<WeakBox>.fromOpaque(context.info!).release()

        FSEventStreamSetDispatchQueue(created, callbackQueue)
        if FSEventStreamStart(created) {
            stream = created
            watchedPaths = normalized
        } else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
        }
    }

    public func stop() {
        pendingDebounce?.cancel()
        pendingDebounce = nil
        watchedPaths = []
        guard let stream else { return }
        self.stream = nil
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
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

    /// Removes redundant child paths when a parent directory is already watched (e.g. `.git` inside `repoRoot`),
    /// while preserving separate worktree git directories outside `repoRoot`.
    public static func canonicalWatchRoots(_ paths: [String]) -> [String] {
        var resolved: [String] = []
        for raw in paths where !raw.isEmpty {
            let path = URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
            guard FileManager.default.fileExists(atPath: path) else { continue }
            if !resolved.contains(path) { resolved.append(path) }
        }
        resolved.sort { $0.count < $1.count }
        var minimal: [String] = []
        for path in resolved {
            let covered = minimal.contains { parent in
                path == parent || path.hasPrefix(parent == "/" ? "/" : parent + "/")
            }
            if !covered { minimal.append(path) }
        }
        return minimal
    }

    public static func shouldIgnore(path: String) -> Bool {
        if path.hasSuffix("/.DS_Store") || path == ".DS_Store" { return true }
        if path.hasSuffix(".lock") && (path.contains("/.git/") || path.contains(".git/worktrees/")) { return true }
        if path.contains("/.git/objects/") || path.contains("/.git/logs/") { return true }
        return false
    }
}
