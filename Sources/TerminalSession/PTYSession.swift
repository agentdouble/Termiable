import Darwin
import Dispatch
import Foundation
import TerminalPTY

/// Owns one shell and its pseudo-terminal. Construct and use it on the main queue.
public final class PTYSession {
    public var onOutput: ((Data) -> Void)?
    public var onExit: ((Int32) -> Void)?
    public let pid: pid_t

    private var descriptor: Int32
    private var descriptorLifetime: DescriptorLifetime?
    private var input = Data()
    private var inputOffset = 0
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private let child: ChildMonitor

    /// Sampled when saving a session, without polling or shell integration.
    public var workingDirectory: String? {
        guard descriptor >= 0 else { return nil }
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard termia_process_directory(pid, &path, path.count) == 0 else { return nil }
        return String(cString: path)
    }

    /// Paths held open by this terminal's foreground job. No file contents are read.
    public var foregroundFilePaths: [String] {
        guard descriptor >= 0 else { return [] }
        var paths = [CChar](repeating: 0, count: 262_144)
        let count = termia_pty_foreground_file_paths(descriptor, &paths, paths.count)
        guard count > 0 else { return [] }
        return paths.prefix(Int(count)).split(separator: 0).map {
            String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }

    /// Process identifiers in this terminal's foreground process group.
    public var foregroundProcessIDs: [pid_t] {
        guard descriptor >= 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: 256)
        let count = termia_pty_foreground_pids(descriptor, &pids, pids.count)
        guard count > 0 else { return [] }
        return Array(pids.prefix(Int(count)))
    }

    /// True when the terminal's controlling shell itself owns the foreground process group.
    public var isForegroundShell: Bool {
        guard descriptor >= 0, pid > 0 else { return false }
        return pid_t(termia_pty_foreground_pgrp(descriptor)) == pid
    }

    public init(shell: String, directory: String, columns: Int, rows: Int,
                environment: [String: String] = [:], arguments: [String]? = nil) throws {
        var descriptor: Int32 = -1
        var pid: pid_t = 0
        guard !shell.contains("\0"), !directory.contains("\0"),
              arguments?.allSatisfy({ !$0.contains("\0") }) != false,
              environment.allSatisfy({ !$0.key.isEmpty && !$0.key.contains("=") && !$0.key.contains("\0") && !$0.value.contains("\0") }) else {
            throw POSIXError(.EINVAL)
        }
        let allocated = environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") }
        let argv = arguments.map { ([shell] + $0).map { strdup($0) } } ?? []
        defer { (allocated + argv).forEach { free($0) } }
        let pointers = allocated.map { $0.map { UnsafePointer($0) } } + [nil]
        let argumentPointers = argv.map { $0.map { UnsafePointer($0) } } + [nil]
        let error = pointers.withUnsafeBufferPointer { env in
            argumentPointers.withUnsafeBufferPointer { args in
                termia_pty_open_process(shell, directory, UInt16(clamping: max(1, columns)),
                    UInt16(clamping: max(1, rows)), arguments == nil ? nil : args.baseAddress,
                    env.baseAddress, &descriptor, &pid)
            }
        }
        guard error == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
        self.descriptor = descriptor
        self.pid = pid
        let lifetime = DescriptorLifetime(descriptor: descriptor)
        self.descriptorLifetime = lifetime
        child = ChildMonitor(pid: pid)
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
        source.setEventHandler { [weak self] in self?.drainOutput() }
        lifetime.retain()
        source.setCancelHandler { lifetime.release() }
        reader = source
        source.activate()
        child.start { [weak self] status in
            guard let self else { return }
            drainOutput()
            disconnect()
            onExit?(status)
        }
    }

    deinit {
        child.hangUp(masterFD: descriptor)
        disconnect()
    }

    public func resize(columns: Int, rows: Int, pixelWidth: Int = 0, pixelHeight: Int = 0) {
        guard descriptor >= 0 else { return }
        _ = termia_pty_resize_pixels(
            descriptor,
            UInt16(clamping: max(1, columns)),
            UInt16(clamping: max(1, rows)),
            UInt16(clamping: max(0, pixelWidth)),
            UInt16(clamping: max(0, pixelHeight))
        )
    }

    /// Enqueues input in order. Returns false if the session is closed or the queue is full.
    @discardableResult
    public func send(_ data: Data) -> Bool {
        guard descriptor >= 0, data.count <= 1_048_576 - (input.count - inputOffset) else { return false }
        if inputOffset > 0 {
            input.removeSubrange(0..<inputOffset)
            inputOffset = 0
        }
        input.append(data)
        drainInput()
        return true
    }

    public func stop() {
        child.hangUp(masterFD: descriptor)
        disconnect()
    }

    private func drainOutput() {
        guard descriptor >= 0 else { return }
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16_384) { buffer in
            // Limit each callback so continuous output leaves time for AppKit input and painting.
            for _ in 0..<4 {
                guard descriptor >= 0 else { return }
                let count = Darwin.read(descriptor, buffer.baseAddress!, buffer.count)
                if count > 0 {
                    onOutput?(Data(bytes: buffer.baseAddress!, count: count))
                } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                    disconnect()
                    return
                } else if errno == EAGAIN {
                    return
                }
            }
        }
    }

    private func drainInput() {
        guard descriptor >= 0 else { return }
        while inputOffset < input.count {
            let written = input.withUnsafeBytes { buffer in
                Darwin.write(descriptor, buffer.baseAddress!.advanced(by: inputOffset), input.count - inputOffset)
            }
            if written > 0 {
                inputOffset += written
            } else if written == -1 && errno == EINTR {
                continue
            } else if written == -1 && errno == EAGAIN {
                if writer == nil, let lifetime = descriptorLifetime {
                    let source = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: .main)
                    source.setEventHandler { [weak self] in self?.drainInput() }
                    lifetime.retain()
                    source.setCancelHandler { lifetime.release() }
                    writer = source
                    source.activate()
                }
                return
            } else {
                disconnect()
                return
            }
        }
        input.removeAll(keepingCapacity: input.count < 65_536)
        inputOffset = 0
        writer?.cancel()
        writer = nil
    }

    private func disconnect() {
        descriptor = -1
        descriptorLifetime = nil
        writer?.cancel()
        writer = nil
        reader?.cancel()
        reader = nil
        input.removeAll()
        inputOffset = 0
    }
}

private final class DescriptorLifetime {
    private let descriptor: Int32
    private var activeSources = 0

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    func retain() {
        activeSources += 1
    }

    func release() {
        activeSources -= 1
        if activeSources == 0 {
            close(descriptor)
        }
    }
}

private final class ChildMonitor {
    private var pid: pid_t
    private let source: DispatchSourceProcess
    private var hangupRequested = false

    init(pid: pid_t) {
        self.pid = pid
        source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
    }

    func start(onExit: @escaping (Int32) -> Void) {
        source.setEventHandler { [self] in
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
            pid = 0
            source.setEventHandler(handler: nil)
            source.cancel()
            onExit(status)
        }
        source.activate()
    }

    func hangUp(masterFD: Int32 = -1) {
        guard pid > 0, !hangupRequested else { return }
        hangupRequested = true
        ProcessTreeTerminator.terminate(
            rootPID: pid,
            masterFD: masterFD,
            initialSignal: SIGHUP,
            gracePeriod: 1.0
        )
    }
}
