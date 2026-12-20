import AppKit

public enum TerminalLinks {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    public static func webURL(_ raw: String?) -> URL? {
        guard let raw,
              let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    public static func target(_ value: String) -> URL? {
        guard !value.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              let url = URL(string: value) else { return nil }
        switch url.scheme?.lowercased() {
        case "http", "https":
            return url.host?.isEmpty == false ? url : nil
        case "file":
            guard url.host == nil || url.host == "" || url.host?.lowercased() == "localhost",
                  url.path.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: url.path)
        default:
            return nil
        }
    }

    public static func detected(in text: String, at offset: Int) -> URL? {
        let source = text as NSString
        let range = NSRange(location: 0, length: source.length)
        let matches = detector?.matches(in: text, range: range) ?? []
        guard let match = matches.first(where: { NSLocationInRange(offset, $0.range) }) else { return nil }
        let value = source.substring(with: match.range)
        if value.lowercased().hasPrefix("www.") { return target("https://" + value) }
        return target(value)
    }

    public static func open(_ url: URL) {
        if url.isFileURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        else { NSWorkspace.shared.open(url) }
    }
}
