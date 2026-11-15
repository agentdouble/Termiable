import Foundation

struct AgentUsageWindow: Equatable {
    let title: String
    let usedPercent: Double
    let resetsAt: Date?

    var remainingPercent: Int { Int(max(0, min(100, 100 - usedPercent)).rounded(.down)) }

    func isCurrent(at date: Date) -> Bool { resetsAt.map { $0 > date } ?? true }
}

struct AgentUsageSnapshot: Equatable {
    let windows: [AgentUsageWindow]
    let capturedAt: Date

    func currentWindows(at date: Date = Date()) -> [AgentUsageWindow] {
        // A missed refresh must never leave an old measurement looking live.
        guard date.timeIntervalSince(capturedAt) < 15 * 60 else { return [] }
        return windows.filter { $0.isCurrent(at: date) }
    }

    func remainingPercent(at date: Date = Date()) -> Int? {
        currentWindows(at: date).map(\.remainingPercent).min()
    }

    static func codex(_ data: Data, now: Date = Date()) throws -> Self {
        let object = try dictionary(data)
        guard let result = object["result"] as? [String: Any] else { throw AgentUsageError.signIn(.codex) }
        let byID = result["rateLimitsByLimitId"] as? [String: [String: Any]]
        guard let limits = byID?["codex"] ?? result["rateLimits"] as? [String: Any] else {
            throw AgentUsageError.unavailable
        }
        let windows = ["primary", "secondary"].compactMap { key -> AgentUsageWindow? in
            guard let window = limits[key] as? [String: Any],
                  let used = window["usedPercent"] as? Double, used.isFinite else { return nil }
            let minutes = window["windowDurationMins"] as? Int
            let title: String
            switch minutes {
            case 10080: title = "7 days"
            case let value? where value >= 60 && value % 60 == 0: title = "\(value / 60) hours"
            case let value?: title = "\(value) minutes"
            default: title = key == "primary" ? "Session" : "Weekly"
            }
            return AgentUsageWindow(title: title, usedPercent: used,
                                    resetsAt: (window["resetsAt"] as? Double).map(Date.init(timeIntervalSince1970:)))
        }
        guard !windows.isEmpty else { throw AgentUsageError.unavailable }
        return Self(windows: windows, capturedAt: now)
    }

    static func claude(_ data: Data, now: Date = Date()) throws -> Self {
        let object = try dictionary(data)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let windows = [("five_hour", "5 hours"), ("seven_day", "7 days")].compactMap { key, title -> AgentUsageWindow? in
            guard let window = object[key] as? [String: Any],
                  let used = window["utilization"] as? Double, used.isFinite else { return nil }
            var reset: Date?
            if let raw = window["resets_at"] as? String {
                reset = formatter.date(from: raw)
                if reset == nil {
                    formatter.formatOptions = [.withInternetDateTime]
                    reset = formatter.date(from: raw)
                    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                }
            }
            return AgentUsageWindow(title: title, usedPercent: used, resetsAt: reset)
        }
        guard !windows.isEmpty else { throw AgentUsageError.unavailable }
        return Self(windows: windows, capturedAt: now)
    }

    private static func dictionary(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AgentUsageError.unavailable
        }
        return object
    }
}

enum AgentUsageError: Error, LocalizedError {
    case notInstalled, signIn(SessionAgent), expiredSession(SessionAgent), unavailable, timedOut, rateLimited(Date), commandFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .notInstalled: return "Install Codex CLI to read its usage."
        case .signIn(let agent): return "Open \(agent.title) and sign in to read usage."
        case .expiredSession(let agent): return "\(agent.title) session expired. Open its CLI to renew it, then refresh."
        case .unavailable: return "Usage is currently unavailable."
        case .timedOut: return "Usage request timed out."
        case .rateLimited: return "Usage refresh is temporarily rate limited."
        case .commandFailed(let status): return "Usage helper exited with status \(status)."
        }
    }
}
