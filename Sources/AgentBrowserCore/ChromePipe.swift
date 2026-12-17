import Foundation
import Darwin

/// CDP travels over inherited pipes, never an open debugging port on the Mac.
final class ChromePipe: @unchecked Sendable {
    private let input: FileHandle
    private let output: FileHandle
    private let pid: pid_t
    private let lock = NSLock()
    private let writeLock = NSLock()
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var stopped = false
    private var reaped = false
    private var eventHandler: (([String: Any]) -> Void)?

    func onEvent(_ handler: @escaping ([String: Any]) -> Void) {
        lock.lock(); eventHandler = handler; lock.unlock()
    }

    static func chromeExecutable() -> URL? {
        let paths = ["/Applications/Google Chrome.app", NSHomeDirectory() + "/Applications/Google Chrome.app"]
        return paths.map { URL(fileURLWithPath: $0 + "/Contents/MacOS/Google Chrome") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    init(profile: URL, headless: Bool = false) throws {
        guard let executable = Self.chromeExecutable() else { throw BrowserFailure("Install Google Chrome to use the agent browser.") }
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var toChrome: [Int32] = [0, 0], fromChrome: [Int32] = [0, 0]
        guard pipe(&toChrome) == 0 else { throw POSIXError(.EIO) }
        guard pipe(&fromChrome) == 0 else { close(toChrome[0]); close(toChrome[1]); throw POSIXError(.EIO) }
        // Keep spawn source fds clear of CDP's reserved descriptors 3 and 4.
        let childInput = fcntl(toChrome[0], F_DUPFD_CLOEXEC, 10)
        let childOutput = fcntl(fromChrome[1], F_DUPFD_CLOEXEC, 10)
        close(toChrome[0]); close(fromChrome[1])
        guard childInput >= 0, childOutput >= 0 else {
            if childInput >= 0 { close(childInput) }
            if childOutput >= 0 { close(childOutput) }
            close(toChrome[1]); close(fromChrome[0])
            throw POSIXError(.EIO)
        }
        defer { close(childInput); close(childOutput) }
        _ = fcntl(toChrome[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(fromChrome[0], F_SETFD, FD_CLOEXEC)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, childInput, 3)
        posix_spawn_file_actions_adddup2(&actions, childOutput, 4)
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        let args = [executable.path, "--user-data-dir=\(profile.path)", "--remote-debugging-pipe",
                    "--enable-unsafe-extension-debugging", "--no-first-run", "--no-default-browser-check",
                    "--no-startup-window", "--disable-session-crashed-bubble"] + (headless ? ["--headless=new"] : [])
        let allocated = args.map { strdup($0) }
        defer { allocated.forEach { free($0) } }
        var argv = allocated + [nil]
        var child: pid_t = 0
        let status = argv.withUnsafeMutableBufferPointer {
            posix_spawn(&child, executable.path, &actions, nil, $0.baseAddress!, environ)
        }
        guard status == 0 else {
            close(toChrome[1]); close(fromChrome[0]); throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO)
        }
        pid = child
        input = FileHandle(fileDescriptor: toChrome[1], closeOnDealloc: true)
        output = FileHandle(fileDescriptor: fromChrome[0], closeOnDealloc: true)
        let noSignal: Int32 = 1
        _ = fcntl(toChrome[1], F_SETNOSIGPIPE, noSignal)
        DispatchQueue.global(qos: .utility).async { [weak self] in self?.readMessages() }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var status: Int32 = 0
            while waitpid(child, &status, 0) == -1 && errno == EINTR {}
            self?.markReaped()
        }
    }

    private func markReaped() {
        lock.lock()
        reaped = true
        lock.unlock()
    }

    func call(_ method: String, _ params: [String: Any] = [:], session: String? = nil) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            guard !stopped else { lock.unlock(); continuation.resume(throwing: BrowserFailure("Agent Chrome disconnected. Try again to reopen it.")); return }
            nextID += 1
            let id = nextID
            pending[id] = continuation
            lock.unlock()
            var message: [String: Any] = ["id": id, "method": method, "params": params]
            if let session { message["sessionId"] = session }
            do {
                var data = try BrowserJSON.encode(message); data.append(0)
                writeLock.lock()
                defer { writeLock.unlock() }
                lock.lock()
                let isStopped = stopped
                lock.unlock()
                guard !isStopped else {
                    throw BrowserFailure("Agent Chrome disconnected. Try again to reopen it.")
                }
                try input.write(contentsOf: data)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 25) { [weak self] in
                    self?.resolve(id, .failure(BrowserFailure("Chrome did not respond to \(method).")))
                }
            } catch {
                resolve(id, .failure(error))
            }
        }
    }

    private func readMessages() {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        do {
            while true {
                let count = Darwin.read(output.fileDescriptor, &chunk, chunk.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                buffer.append(contentsOf: chunk.prefix(count))
                guard buffer.count < 32_000_000 else { break }
                while let end = buffer.firstIndex(of: 0) {
                    let data = buffer[..<end]; buffer.removeSubrange(...end)
                    guard let message = try? BrowserJSON.object(Data(data)) else { continue }
                    guard let id = message["id"] as? Int else {
                        if message["method"] as? String == "Runtime.bindingCalled" {
                            lock.lock(); let handler = eventHandler; lock.unlock(); handler?(message)
                        }
                        continue
                    }
                    if let error = message["error"] as? [String: Any] {
                        resolve(id, .failure(BrowserFailure(error["message"] as? String ?? "Chrome command failed.")))
                    } else { resolve(id, .success(message["result"] as? [String: Any] ?? [:])) }
                }
            }
        }
        stop()
    }

    private func resolve(_ id: Int, _ result: Result<[String: Any], Error>) {
        lock.lock(); let item = pending.removeValue(forKey: id); lock.unlock()
        item?.resume(with: result)
    }

    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        let shouldKill = !reaped
        let items = Array(pending.values); pending.removeAll()
        lock.unlock()
        writeLock.lock()
        try? input.close()
        writeLock.unlock()
        if shouldKill {
            kill(pid, SIGTERM)
        }
        items.forEach { $0.resume(throwing: BrowserFailure("Agent Chrome disconnected.")) }
    }

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return !stopped }
}
