import Darwin
import Foundation
import TerminalPTY

/// Identifies a running Claude Code conversation from its foreground PID session file
/// (`~/.claude/sessions/<pid>.json`) and verifies that its transcript exists before resuming.
public struct ClaudeProcessIdentity {
    private struct SessionMetadata: Decodable {
        let pid: Int32?
        let sessionId: String?
        let cwd: String?
        let startedAt: Double?
    }

    private let home: URL?

    public init(home: URL? = nil) {
        self.home = home
    }

    public var resolvedHome: URL {
        if let home { return home }
        if let configured = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], configured.hasPrefix("/") {
            return URL(fileURLWithPath: configured, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude", isDirectory: true)
    }

    /// Returns the unique resumable Claude session ID for the terminal's foreground PIDs.
    public func sessionID(forForegroundPIDs pids: [pid_t], requireTranscript: Bool = true) -> UUID? {
        guard !pids.isEmpty else { return nil }
        let sessionsDir = resolvedHome.appendingPathComponent("sessions", isDirectory: true)
        var matches: [(id: UUID, cwd: String?)] = []
        var uniqueIDs = Set<UUID>()
        for pid in pids where pid > 0 {
            let file = sessionsDir.appendingPathComponent("\(pid).json")
            guard let data = try? Data(contentsOf: file),
                  let metadata = try? JSONDecoder().decode(SessionMetadata.self, from: data) else { continue }
            if let recordedPID = metadata.pid, recordedPID != pid { continue }
            if let startedAt = metadata.startedAt, !Self.matchesLiveProcessStart(pid: pid, recordedStart: startedAt) {
                continue
            }
            guard let raw = metadata.sessionId, let id = UUID(uuidString: raw) else { continue }
            if uniqueIDs.insert(id).inserted {
                matches.append((id: id, cwd: metadata.cwd))
            }
        }
        guard matches.count == 1, let match = matches.first else { return nil }
        if requireTranscript && !hasTranscript(for: match.id, cwd: match.cwd) { return nil }
        return match.id
    }

    private static func matchesLiveProcessStart(pid: pid_t, recordedStart: Double) -> Bool {
        var entry = termia_process_entry_t(pid: 0, pgid: 0, start_sec: 0, start_usec: 0)
        guard termia_process_info(pid, &entry) == 0 else { return false }
        let processStartSec = Double(entry.start_sec) + Double(entry.start_usec) / 1_000_000.0
        let recordedSec = recordedStart > 1e11 ? recordedStart / 1000.0 : recordedStart
        // Claude writes its session metadata shortly after launch; reject stale files from recycled PIDs.
        return abs(recordedSec - processStartSec) <= 30.0
    }

    /// Checks whether Claude has written a `.jsonl` transcript for this session ID.
    public func hasTranscript(for sessionID: UUID, cwd: String? = nil) -> Bool {
        let projectsDir = resolvedHome.appendingPathComponent("projects", isDirectory: true)
        let filename = "\(sessionID.uuidString.lowercased()).jsonl"
        let manager = FileManager.default
        if let cwd, !cwd.isEmpty {
            let candidates = Set([cwd, URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path])
            for path in candidates {
                let direct = projectsDir
                    .appendingPathComponent(Self.encodedProjectDirectory(path), isDirectory: true)
                    .appendingPathComponent(filename)
                if manager.fileExists(atPath: direct.path) { return true }
            }
        }
        guard let entries = try? manager.contentsOfDirectory(atPath: projectsDir.path) else { return false }
        for entry in entries {
            let candidate = projectsDir
                .appendingPathComponent(entry, isDirectory: true)
                .appendingPathComponent(filename)
            if manager.fileExists(atPath: candidate.path) { return true }
        }
        return false
    }

    public static func encodedProjectDirectory(_ path: String) -> String {
        String(path.unicodeScalars.map { scalar in
            let v = scalar.value
            let allowed = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D
            return allowed ? Character(scalar) : "-"
        })
    }
}
