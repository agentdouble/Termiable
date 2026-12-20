import Foundation

/// Reads only the existing Claude login. Claude Code owns credential renewal.
public enum ClaudeUsageCredentials {
    public static func load(readSources: () -> [Data], renew: () throws -> Void, now: Date = Date()) throws -> String {
        do { return try accessToken(from: readSources(), now: now) }
        catch AgentUsageError.expiredSession {
            // The official CLI takes its own refresh lock and persists its own
            // login. Mimpli never rotates or writes shared credentials itself.
            do { try renew() } catch { throw AgentUsageError.expiredSession(.claude) }
            return try accessToken(from: readSources(), now: now)
        }
    }

    public static func accessToken(from sources: [Data], now: Date = Date()) throws -> String {
        var expired = false
        for data in sources {
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let oauth = root["claudeAiOauth"] as? [String: Any],
                  let token = oauth["accessToken"] as? String, !token.isEmpty else { continue }
            if let expiry = oauth["expiresAt"] as? Double, expiry / 1000 <= now.timeIntervalSince1970 {
                expired = true
                continue
            }
            return token
        }
        throw expired ? AgentUsageError.expiredSession(.claude) : AgentUsageError.signIn(.claude)
    }
}
