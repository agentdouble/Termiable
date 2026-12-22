import Foundation

public struct AgentUsageWindow: Equatable {
    public let title: String
    public let usedPercent: Double
    public let resetsAt: Date?

    public init(title: String, usedPercent: Double, resetsAt: Date?) {
        self.title = title
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
    }

    public var remainingPercent: Int { Int(max(0, min(100, 100 - usedPercent)).rounded(.down)) }

    public func isCurrent(at date: Date) -> Bool { resetsAt.map { $0 > date } ?? true }
}

public struct AgentUsageSnapshot: Equatable {
    public let windows: [AgentUsageWindow]
    public let capturedAt: Date

    public init(windows: [AgentUsageWindow], capturedAt: Date) {
        self.windows = windows
        self.capturedAt = capturedAt
    }

    public func currentWindows(at date: Date = Date()) -> [AgentUsageWindow] {
        // A missed refresh must never leave an old measurement looking live.
        guard date.timeIntervalSince(capturedAt) < 15 * 60 else { return [] }
        return windows.filter { $0.isCurrent(at: date) }
    }

    public func remainingPercent(at date: Date = Date()) -> Int? {
        currentWindows(at: date).map(\.remainingPercent).min()
    }

    public static func codex(_ data: Data, now: Date = Date()) throws -> Self {
        let object = try dictionary(data)
        guard let result = object["result"] as? [String: Any] else { throw AgentUsageError.signIn(.codex) }
        let byID = result["rateLimitsByLimitId"] as? [String: [String: Any]]
        guard let limits = byID?["codex"] ?? result["rateLimits"] as? [String: Any] else {
            throw AgentUsageError.unavailable
        }
        let windows = ["primary", "secondary"].compactMap { key -> AgentUsageWindow? in
            guard let window = limits[key] as? [String: Any],
                  let used = numericDouble(window["usedPercent"]), used.isFinite else { return nil }
            let minutes = window["windowDurationMins"] as? Int
            let title: String
            switch minutes {
            case 10080: title = "7 jours"
            case let value? where value >= 60 && value % 60 == 0: title = "\(value / 60) heures"
            case let value?: title = "\(value) minutes"
            default: title = key == "primary" ? "Session" : "Semaine"
            }
            return AgentUsageWindow(title: title, usedPercent: used,
                                    resetsAt: numericDouble(window["resetsAt"]).map(Date.init(timeIntervalSince1970:)))
        }
        guard !windows.isEmpty else { throw AgentUsageError.unavailable }
        return Self(windows: windows, capturedAt: now)
    }

    public static func claude(_ data: Data, now: Date = Date()) throws -> Self {
        let object = try dictionary(data)
        let windows = [("five_hour", "5 heures"), ("seven_day", "7 jours")].compactMap { key, title -> AgentUsageWindow? in
            guard let window = object[key] as? [String: Any],
                  let used = numericDouble(window["utilization"]), used.isFinite else { return nil }
            let reset = (window["resets_at"] as? String).flatMap(parseISO8601Date)
            return AgentUsageWindow(title: title, usedPercent: used, resetsAt: reset)
        }
        guard !windows.isEmpty else { throw AgentUsageError.unavailable }
        return Self(windows: windows, capturedAt: now)
    }

    public static func agy(_ data: Data, now: Date = Date()) throws -> Self {
        let object = try dictionary(data)
        guard (object["status"] as? String) == "SUCCESS" else {
            if let error = object["error"] as? String {
                if isAgySignInMessage(error) { throw AgentUsageError.signIn(.agy) }
                if isAgyRateLimitMessage(error) { throw AgentUsageError.rateLimited(now.addingTimeInterval(300)) }
            }
            throw AgentUsageError.unavailable
        }
        guard let command = object["command"] as? [String: Any],
              (command["name"] as? String) == "usage",
              let payload = command["data"] as? [String: Any],
              let rawGroups = payload["groups"] as? [[String: Any]] else {
            throw AgentUsageError.unavailable
        }

        let indexedGroups = rawGroups.enumerated().map { index, group -> (rank: Int, index: Int, title: String, buckets: [[String: Any]]) in
            let title = agyGroupTitle((group["display_name"] as? String) ?? (group["displayName"] as? String) ?? (group["name"] as? String))
            let rank: Int
            switch title {
            case "Gemini": rank = 0
            case "Claude/GPT": rank = 1
            default: rank = 2
            }
            return (rank, index, title, group["buckets"] as? [[String: Any]] ?? [])
        }.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }

        var windows: [AgentUsageWindow] = []
        for group in indexedGroups {
            let parsedBuckets = group.buckets.enumerated().compactMap { index, bucket -> (rank: Int, index: Int, window: AgentUsageWindow)? in
                guard bucket["disabled"] as? Bool != true else { return nil }
                guard let fraction = agyRemainingFraction(bucket), fraction.isFinite else { return nil }
                let id = (bucket["bucket_id"] as? String) ?? (bucket["bucketId"] as? String) ?? (bucket["id"] as? String)
                let rawName = (bucket["display_name"] as? String) ?? (bucket["displayName"] as? String) ?? (bucket["name"] as? String)
                let windowKey = bucket["window"] as? String
                let (rank, bucketTitle) = agyBucketLabel(window: windowKey, id: id, name: rawName)
                let clamped = max(0, min(1, fraction))
                let used = (((1 - clamped) * 100) * 1_000_000_000).rounded() / 1_000_000_000
                let reset = agyResetDate(bucket["reset_time"] ?? bucket["resetTime"])
                let window = AgentUsageWindow(title: "\(group.title) · \(bucketTitle)", usedPercent: used, resetsAt: reset)
                return (rank, index, window)
            }.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
            windows.append(contentsOf: parsedBuckets.map(\.window))
        }
        guard !windows.isEmpty else { throw AgentUsageError.unavailable }
        return Self(windows: windows, capturedAt: now)
    }

    public static func parseVersion(_ output: String) -> (Int, Int, Int)? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let token = trimmed.split(whereSeparator: \.isWhitespace).first else { return nil }
        var version = String(token)
        if version.hasPrefix("v") || version.hasPrefix("V") { version.removeFirst() }
        if let suffix = version.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            version = String(version[..<suffix])
        }
        let parts = version.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 3, parts.allSatisfy({ $0 >= 0 }) else { return nil }
        return (parts[0], parts[1], parts[2])
    }

    public static func isAgySignInMessage(_ text: String) -> Bool {
        let lower = text.lowercased()
        let markers = [
            "authentication required",
            "authentication failed",
            "please visit the url to log in",
            "select login method",
            "not logged in",
            "not signed in",
            "unauthenticated",
            "login required",
            "please log in",
            "please sign in",
            "keyring auth: timed out",
        ]
        return markers.contains { lower.contains($0) }
    }

    public static func isAgyRateLimitMessage(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("rate limit") || lower.contains("too many requests") || lower.contains("resource_exhausted")
    }

    private static func agyGroupTitle(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        // Versioned model groups (for example "Gemini 4 Argon") have their own bucket; keep their label.
        if lower.contains("gemini"), !trimmed.contains(where: \.isNumber) { return "Gemini" }
        if lower.contains("claude") || lower.contains("gpt") { return "Claude/GPT" }
        return trimmed.isEmpty ? "Quota" : trimmed
    }

    private static func agyBucketLabel(window: String?, id: String?, name: String?) -> (rank: Int, title: String) {
        let normalizedWindow = (window ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedID = (id ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedName = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerName = trimmedName.lowercased()

        if ["5h", "five_hour", "five-hour", "5_hour", "5-hour", "session"].contains(normalizedWindow)
            || normalizedID.hasSuffix("-5h") || normalizedID.hasSuffix("_5h") || normalizedID.hasSuffix("-session")
            || lowerName.contains("five hour") || lowerName.contains("5-hour") || lowerName.contains("5 hour") {
            return (0, "5 heures")
        }
        if ["weekly", "7d", "7_day", "7-day", "seven_day", "seven-day"].contains(normalizedWindow)
            || normalizedID.hasSuffix("-weekly") || normalizedID.hasSuffix("_weekly") || normalizedID.hasSuffix("-7d")
            || lowerName.contains("weekly") || lowerName.contains("7 day") || lowerName.contains("7-day") {
            return (1, "7 jours")
        }
        var fallback = trimmedName
        for suffix in [" Limit Remaining", " limit remaining", " Remaining", " remaining"] {
            if fallback.hasSuffix(suffix) {
                fallback = String(fallback.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        if fallback.isEmpty { fallback = (id ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        return (2, fallback.isEmpty ? "Quota" : fallback)
    }

    private static func agyRemainingFraction(_ bucket: [String: Any]) -> Double? {
        if let value = numericDouble(bucket["remaining_fraction"] ?? bucket["remainingFraction"]) { return value }
        if let nested = bucket["remaining"] as? [String: Any] {
            if let value = numericDouble(nested["remaining_fraction"] ?? nested["remainingFraction"]) { return value }
            if (nested["case"] as? String) == "remainingFraction", let value = numericDouble(nested["value"]) { return value }
        }
        return nil
    }

    private static func agyResetDate(_ raw: Any?) -> Date? {
        let parsed: Date?
        if let text = raw as? String {
            parsed = parseISO8601Date(text) ?? Double(text).map(Date.init(timeIntervalSince1970:))
        } else if let seconds = numericDouble(raw) {
            parsed = Date(timeIntervalSince1970: seconds)
        } else {
            parsed = nil
        }
        // Unset protobuf timestamps serialize as Unix epoch (1970-01-01T00:00:00Z).
        guard let parsed, parsed.timeIntervalSince1970 > 0 else { return nil }
        return parsed
    }

    private static func numericDouble(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }

    private static func dictionary(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AgentUsageError.unavailable
        }
        return object
    }
}

public enum AgentUsageError: Error, LocalizedError {
    case notInstalled(SessionAgent)
    case outdatedCLI(SessionAgent)
    case signIn(SessionAgent)
    case expiredSession(SessionAgent)
    case unavailable
    case timedOut
    case rateLimited(Date)
    case commandFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .notInstalled(let agent): return "Installez la CLI \(agent.title) pour lire son quota."
        case .outdatedCLI(let agent): return "Mettez à jour la CLI \(agent.title) pour lire son quota."
        case .signIn(let agent): return "Ouvrez \(agent.title) et connectez-vous pour lire le quota."
        case .expiredSession(let agent): return "La session \(agent.title) a expiré. Ouvrez sa CLI pour la renouveler, puis actualisez."
        case .unavailable: return "Le quota est indisponible pour le moment."
        case .timedOut: return "La lecture du quota a dépassé le délai."
        case .rateLimited: return "L’actualisation du quota est temporairement limitée."
        case .commandFailed(let status): return "La lecture du quota s’est arrêtée avec le code \(status)."
        }
    }
}
