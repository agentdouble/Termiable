import Darwin
import Foundation

/// Identifies a running Claude Code conversation from its foreground PID session file
/// (`~/.claude/sessions/<pid>.json`) and verifies that its transcript exists before resuming.
struct ClaudeProcessIdentity {
    private struct SessionMetadata: Decodable {
        let pid: Int32?
        let sessionId: String?
        let cwd: String?
    }

    private let home: URL?

    init(home: URL? = nil) {
        self.home = home
    }

    var resolvedHome: URL {
        if let home { return home }
        if let configured = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], configured.hasPrefix("/") {
            return URL(fileURLWithPath: configured, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude", isDirectory: true)
    }

    /// Returns the unique resumable Claude session ID for the terminal's foreground PIDs.
    func sessionID(forForegroundPIDs pids: [pid_t], requireTranscript: Bool = true) -> UUID? {
        guard !pids.isEmpty else { return nil }
        let sessionsDir = resolvedHome.appendingPathComponent("sessions", isDirectory: true)
        var matches: [(id: UUID, cwd: String?)] = []
        var uniqueIDs = Set<UUID>()
        for pid in pids where pid > 0 {
            let file = sessionsDir.appendingPathComponent("\(pid).json")
            guard let data = try? Data(contentsOf: file),
                  let metadata = try? JSONDecoder().decode(SessionMetadata.self, from: data) else { continue }
            if let recordedPID = metadata.pid, recordedPID != pid { continue }
            guard let raw = metadata.sessionId, let id = UUID(uuidString: raw) else { continue }
            if uniqueIDs.insert(id).inserted {
                matches.append((id: id, cwd: metadata.cwd))
            }
        }
        guard matches.count == 1, let match = matches.first else { return nil }
        if requireTranscript && !hasTranscript(for: match.id, cwd: match.cwd) { return nil }
        return match.id
    }

    /// Checks whether Claude has written a `.jsonl` transcript for this session ID.
    func hasTranscript(for sessionID: UUID, cwd: String? = nil) -> Bool {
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

    static func encodedProjectDirectory(_ path: String) -> String {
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
