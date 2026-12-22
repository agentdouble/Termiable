import Foundation
import AgentBrowserCore

public enum ChromiumNavigation {
    public static func url(for input: String) throws -> String {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "about:blank" }
        if value == "about:blank" { return value }
        let hasSpaces = value.contains { $0.isWhitespace }
        let candidate: String
        if let scheme = URL(string: value)?.scheme?.lowercased(), ["http", "https"].contains(scheme) { candidate = value }
        else if !hasSpaces && (value.contains(".") || value.hasPrefix("localhost") || value.hasPrefix("127.0.0.1") || value.hasPrefix("[::1]")) {
            candidate = (value.hasPrefix("localhost") || value.hasPrefix("127.") || value.hasPrefix("[::1]") ? "http://" : "https://") + value
        } else {
            var search = URLComponents(string: "https://www.google.com/search")!
            search.queryItems = [URLQueryItem(name: "q", value: value)]
            return search.url!.absoluteString
        }
        try BrowserTools.validateURL(candidate)
        guard let url = URL(string: candidate) else { throw BrowserFailure("Saisissez l’adresse d’un site.") }
        return url.absoluteString
    }
}
