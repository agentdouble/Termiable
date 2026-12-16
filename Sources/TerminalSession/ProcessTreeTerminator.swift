import Darwin
import Dispatch
import Foundation
import TerminalPTY

/// Captures a live process subtree (including PTY foreground process groups and
/// detached descendants) and terminates survivors cleanly with SIGKILL escalation.
public enum ProcessTreeTerminator {
    public struct Target: Sendable, Hashable {
        public let pid: pid_t
        public let pgid: pid_t
        public let startSec: UInt64
        public let startUsec: UInt64
    }

    private static let escalationQueue = DispatchQueue(
        label: "com.agentdouble.termia.process-tree-cleanup",
        qos: .utility
    )

    public static func snapshot(rootPID: pid_t, masterFD: Int32 = -1) -> [Target] {
        let fgPgrp: pid_t = masterFD >= 0 ? pid_t(termia_pty_foreground_pgrp(masterFD)) : -1
        return snapshot(rootPID: rootPID, foregroundPgrp: fgPgrp)
    }

    public static func snapshot(rootPID: pid_t, foregroundPgrp: pid_t) -> [Target] {
        guard rootPID > 1 || foregroundPgrp > 1 else { return [] }
        var entries = [termia_process_entry_t](
            repeating: termia_process_entry_t(pid: 0, pgid: 0, start_sec: 0, start_usec: 0),
            count: 1024
        )
        let count = termia_process_tree_snapshot(rootPID, foregroundPgrp, &entries, entries.count)
        guard count > 0 else { return [] }
        return entries.prefix(Int(count)).map {
            Target(pid: $0.pid, pgid: $0.pgid, startSec: $0.start_sec, startUsec: $0.start_usec)
        }
    }

    public static func terminate(
        rootPID: pid_t,
        masterFD: Int32 = -1,
        initialSignal: Int32 = SIGHUP,
        gracePeriod: TimeInterval = 1.0
    ) {
        let selfPID = getpid()
        let selfPgrp = getpgrp()
        let fgPgrp: pid_t = masterFD >= 0 ? pid_t(termia_pty_foreground_pgrp(masterFD)) : -1
        var captured = snapshot(rootPID: rootPID, foregroundPgrp: fgPgrp)
        if rootPID > 1, !captured.contains(where: { $0.pid == rootPID }) {
            var rootEntry = termia_process_entry_t(pid: 0, pgid: 0, start_sec: 0, start_usec: 0)
            if termia_process_info(rootPID, &rootEntry) == 0 {
                captured.append(Target(pid: rootEntry.pid, pgid: rootEntry.pgid,
                                       startSec: rootEntry.start_sec, startUsec: rootEntry.start_usec))
            }
        }

        // Signal distinct child process groups first so job-controlled agents
        // and MCP helpers receive the hangup/termination signal together.
        var signaledGroups = Set<pid_t>()
        if rootPID > 1, rootPID != selfPgrp {
            signaledGroups.insert(rootPID)
            _ = Darwin.kill(-rootPID, initialSignal)
        }
        if fgPgrp > 1, fgPgrp != selfPgrp, signaledGroups.insert(fgPgrp).inserted {
            _ = Darwin.kill(-fgPgrp, initialSignal)
        }
        for target in captured where target.pid > 1 && target.pid != selfPID {
            if target.pgid > 1 && target.pgid != selfPgrp {
                if signaledGroups.insert(target.pgid).inserted {
                    // Detached descendant process groups (MCP servers, dev servers, builds)
                    // often ignore SIGHUP; send SIGTERM as well so they shut down cleanly.
                    if initialSignal == SIGHUP {
                        _ = Darwin.kill(-target.pgid, SIGHUP)
                        _ = Darwin.kill(-target.pgid, SIGTERM)
                    } else {
                        _ = Darwin.kill(-target.pgid, initialSignal)
                    }
                }
            } else {
                _ = Darwin.kill(target.pid, initialSignal)
            }
        }
        if rootPID > 1, rootPID != selfPID {
            _ = Darwin.kill(rootPID, initialSignal)
        }

        // Escalate independently of the caller's object lifetime: the root shell
        // often exits in milliseconds on SIGHUP while agents or detached children stay alive.
        guard !captured.isEmpty else { return }
        let delay = max(0.05, gracePeriod)
        escalationQueue.asyncAfter(deadline: .now() + delay) {
            escalateSurvivors(rootPID: rootPID, foregroundPgrp: fgPgrp, captured: captured)
        }
    }

    private static func escalateSurvivors(
        rootPID: pid_t,
        foregroundPgrp: pid_t,
        captured: [Target]
    ) {
        let selfPID = getpid()
        let selfPgrp = getpgrp()

        var candidatesByPID: [pid_t: Target] = [:]
        for target in captured {
            candidatesByPID[target.pid] = target
        }

        // Only re-scan roots/groups whose original process identity is still alive;
        // otherwise a recycled PID/PGID could be mistaken for the terminated tree.
        func matchesOriginal(_ target: Target) -> Bool {
            var current = termia_process_entry_t(pid: 0, pgid: 0, start_sec: 0, start_usec: 0)
            guard termia_process_info(target.pid, &current) == 0 else { return false }
            return current.start_sec == target.startSec && current.start_usec == target.startUsec
        }

        let liveRoot: pid_t = {
            guard rootPID > 1, let original = candidatesByPID[rootPID], matchesOriginal(original) else { return 0 }
            return rootPID
        }()
        let liveFgPgrp: pid_t = {
            guard foregroundPgrp > 1 else { return 0 }
            let stillOwned = captured.contains { target in
                target.pgid == foregroundPgrp && matchesOriginal(target)
            }
            return stillOwned ? foregroundPgrp : 0
        }()
        if liveRoot > 1 || liveFgPgrp > 1 {
            for live in snapshot(rootPID: liveRoot, foregroundPgrp: liveFgPgrp) {
                if candidatesByPID[live.pid] == nil {
                    candidatesByPID[live.pid] = live
                }
            }
        }

        var survivingGroups = Set<pid_t>()
        for target in candidatesByPID.values {
            guard target.pid > 1, target.pid != selfPID else { continue }
            var current = termia_process_entry_t(pid: 0, pgid: 0, start_sec: 0, start_usec: 0)
            guard termia_process_info(target.pid, &current) == 0 else { continue }
            // Verify the process identity via its start timestamp to prevent PID-reuse kills.
            guard current.start_sec == target.startSec, current.start_usec == target.startUsec else { continue }
            _ = Darwin.kill(target.pid, SIGKILL)
            if current.pgid > 1 && current.pgid != selfPgrp {
                survivingGroups.insert(current.pgid)
            }
        }
        for pgid in survivingGroups {
            _ = Darwin.kill(-pgid, SIGKILL)
        }
    }
}
