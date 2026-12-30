import Foundation

/// Pure path validation and manipulation helpers for remote POSIX and Windows paths.
/// Never pass remote paths through macOS `URL(fileURLWithPath:)`, which treats Windows
/// drive paths (`C:\Users\...`) as relative local paths.
public enum RemotePath {
    private static let windowsForbiddenNameCharacters = CharacterSet(charactersIn: ":*?\"<>|")

    /// Validates a remote folder path for POSIX or Windows hosts.
    /// Accepts:
    /// - Home-relative paths: `~`, `~/...`, `~\...`
    /// - POSIX absolute paths: `/...`
    /// - Windows drive paths: `C:\`, `C:/`, `C:\Users\...`, `C:/Users/...`
    /// - Windows environment-variable roots: `%USERPROFILE%`, `%USERPROFILE%\...`, `%USERPROFILE%/...`
    /// - Windows UNC paths: `\\server\share`, `\\server\share\...`
    public static func validateFolderPath(_ input: String) throws -> String {
        let path = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty,
              !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              isValidFolderPathSyntax(path) else {
            throw RemoteFailure("Saisissez un chemin distant absolu (/, C:\\…), commençant par ~/ ou par %VAR%.")
        }
        return path
    }

    public static func isValidFolderPathSyntax(_ path: String) -> Bool {
        if path == "~" || path.hasPrefix("~/") || path.hasPrefix("~\\") || path.hasPrefix("/") {
            return true
        }
        if isWindowsDrivePath(path) || isWindowsEnvRootPath(path) || isWindowsUNCPath(path) {
            return true
        }
        return false
    }

    /// Returns true when the path uses Windows-specific syntax (drive letter, `%ENV%`, `~\`, UNC `\\`, or `\`).
    public static func isWindowsPath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return isWindowsDrivePath(trimmed)
            || isWindowsEnvRootPath(trimmed)
            || isWindowsUNCPath(trimmed)
            || trimmed.hasPrefix("~\\")
            || trimmed.contains("\\")
    }

    /// Matches `C:\`, `C:/`, `C:\Users\...`, `C:/Users/...` (rejects drive-relative `C:foo`).
    public static func isWindowsDrivePath(_ path: String) -> Bool {
        let scalars = Array(path.unicodeScalars)
        guard scalars.count >= 3 else { return false }
        let drive = scalars[0]
        let isASCIILetter = (drive.value >= 65 && drive.value <= 90) || (drive.value >= 97 && drive.value <= 122)
        guard isASCIILetter, scalars[1] == ":", (scalars[2] == "\\" || scalars[2] == "/") else {
            return false
        }
        return true
    }

    /// Matches `%USERPROFILE%`, `%USERPROFILE%\Projects`, `%LOCALAPPDATA%/foo`.
    public static func isWindowsEnvRootPath(_ path: String) -> Bool {
        guard path.hasPrefix("%") else { return false }
        let afterFirst = path.dropFirst()
        guard let closing = afterFirst.firstIndex(of: "%") else { return false }
        let varName = afterFirst[..<closing]
        guard !varName.isEmpty else { return false }
        let scalars = Array(varName.unicodeScalars)
        let first = scalars[0]
        let validFirst = (first.value >= 65 && first.value <= 90)
            || (first.value >= 97 && first.value <= 122)
            || first == "_"
        guard validFirst else { return false }
        let validRest = scalars.dropFirst().allSatisfy { scalar in
            (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || (scalar.value >= 48 && scalar.value <= 57)
                || scalar == "_"
        }
        guard validRest else { return false }
        let remainder = afterFirst[afterFirst.index(after: closing)...]
        return remainder.isEmpty || remainder.hasPrefix("\\") || remainder.hasPrefix("/")
    }

    /// Matches `\\server\share` or `\\server\share\sub...`.
    public static func isWindowsUNCPath(_ path: String) -> Bool {
        guard path.hasPrefix("\\\\") else { return false }
        let body = path.dropFirst(2)
        let parts = body.split(separator: "\\", omittingEmptySubsequences: false)
        guard parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
        return !parts[0].contains("/") && !parts[1].contains("/")
    }

    /// Validates a single folder name to create inside a remote `projectsRoot`.
    public static func validateFolderName(_ name: String, windows: Bool = false) throws {
        guard !name.isEmpty,
              name != ".",
              name != "..",
              !name.contains("/"),
              !name.contains("\\"),
              !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw ProjectDirectories.Failure.invalidName
        }
        if windows {
            guard name.rangeOfCharacter(from: windowsForbiddenNameCharacters) == nil,
                  !name.hasSuffix("."),
                  !name.hasSuffix(" ") else {
                throw ProjectDirectories.Failure.invalidName
            }
        }
    }

    /// Computes the parent directory of a POSIX or Windows path without using macOS `URL(fileURLWithPath:)`.
    public static func parent(of rawPath: String) -> String {
        let path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return path }

        if isWindowsDrivePath(path) {
            let drivePrefix = String(path.prefix(2))
            let separator: Character = path.contains("/") && !path.contains("\\") ? "/" : "\\"
            let root = "\(drivePrefix)\(separator)"
            var trimmed = path
            while trimmed.count > 3, let last = trimmed.last, last == "\\" || last == "/" {
                trimmed.removeLast()
            }
            if trimmed.count <= 3 {
                return root
            }
            if let idx = trimmed.lastIndex(where: { $0 == "\\" || $0 == "/" }) {
                let prefix = String(trimmed[..<idx])
                if prefix.count <= 2 {
                    return root
                }
                return prefix
            }
            return root
        }

        if isWindowsUNCPath(path) {
            var trimmed = path
            while trimmed.hasSuffix("\\") || trimmed.hasSuffix("/") {
                trimmed.removeLast()
            }
            let body = trimmed.dropFirst(2)
            let parts = body.split(separator: "\\", omittingEmptySubsequences: true)
            if parts.count <= 2 {
                return "\\\\\(parts[0])\\\(parts[1])"
            }
            return "\\\\" + parts.dropLast().joined(separator: "\\")
        }

        if isWindowsEnvRootPath(path) {
            var trimmed = path
            while let last = trimmed.last, last == "\\" || last == "/" {
                trimmed.removeLast()
            }
            if let idx = trimmed.lastIndex(where: { $0 == "\\" || $0 == "/" }) {
                return String(trimmed[..<idx])
            }
            return trimmed
        }

        if path == "~" {
            return "~"
        }
        if path.hasPrefix("~/") || path.hasPrefix("~\\") {
            var trimmed = path
            while trimmed.count > 2, let last = trimmed.last, last == "/" || last == "\\" {
                trimmed.removeLast()
            }
            if let idx = trimmed.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
                let prefix = String(trimmed[..<idx])
                return prefix.isEmpty ? "~" : prefix
            }
            return "~"
        }

        // POSIX absolute or general path.
        var trimmed = path
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed == "/" { return "/" }
        if let idx = trimmed.lastIndex(of: "/") {
            let prefix = String(trimmed[..<idx])
            return prefix.isEmpty ? "/" : prefix
        }
        return URL(fileURLWithPath: path).deletingLastPathComponent().path
    }

    /// Extracts the displayable final path component for both POSIX and Windows paths.
    public static func lastComponent(of rawPath: String) -> String {
        let path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return path }

        if isWindowsDrivePath(path) {
            var trimmed = path
            while trimmed.count > 3, let last = trimmed.last, last == "\\" || last == "/" {
                trimmed.removeLast()
            }
            if trimmed.count <= 3 {
                return String(trimmed.prefix(2)) + "\\"
            }
            if let idx = trimmed.lastIndex(where: { $0 == "\\" || $0 == "/" }) {
                return String(trimmed[trimmed.index(after: idx)...])
            }
            return trimmed
        }

        if isWindowsUNCPath(path) {
            var trimmed = path
            while trimmed.hasSuffix("\\") || trimmed.hasSuffix("/") {
                trimmed.removeLast()
            }
            let parts = trimmed.dropFirst(2).split(separator: "\\", omittingEmptySubsequences: true)
            return parts.last.map(String.init) ?? trimmed
        }

        if path.contains("\\") {
            var trimmed = path
            while trimmed.count > 1, let last = trimmed.last, last == "\\" || last == "/" {
                trimmed.removeLast()
            }
            if let idx = trimmed.lastIndex(where: { $0 == "\\" || $0 == "/" }) {
                let tail = String(trimmed[trimmed.index(after: idx)...])
                return tail.isEmpty ? trimmed : tail
            }
            return trimmed
        }

        // Not `URL(fileURLWithPath:)`: it looks the path up on this Mac, which takes several milliseconds for
        // `/home/…`, where macOS asks its automounter.
        return (path as NSString).lastPathComponent
    }

    /// Returns true when `child` equals `parent` or resides inside `parent` on POSIX or Windows.
    /// Rejects traversal segments (`..`) and handles `/` vs `\` and case-insensitivity on Windows.
    public static func contains(parent rawParent: String, child rawChild: String, windows: Bool? = nil) -> Bool {
        let p = rawParent.trimmingCharacters(in: .whitespacesAndNewlines)
        let c = rawChild.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, !c.isEmpty else { return false }
        let useWindows = windows ?? (isWindowsPath(p) || isWindowsPath(c))
        if useWindows {
            var normP = p.replacingOccurrences(of: "/", with: "\\")
            var normC = c.replacingOccurrences(of: "/", with: "\\")
            if normC.split(separator: "\\").contains("..") { return false }
            while normP.count > 3 && normP.hasSuffix("\\") { normP.removeLast() }
            while normC.count > 3 && normC.hasSuffix("\\") { normC.removeLast() }
            let lowP = normP.lowercased()
            let lowC = normC.lowercased()
            if lowC == lowP { return true }
            let prefix = lowP.hasSuffix("\\") ? lowP : lowP + "\\"
            return lowC.hasPrefix(prefix)
        }
        var normP = p
        var normC = c
        if normC.split(separator: "/").contains("..") { return false }
        while normP.count > 1 && normP.hasSuffix("/") { normP.removeLast() }
        while normC.count > 1 && normC.hasSuffix("/") { normC.removeLast() }
        if normC == normP { return true }
        let prefix = normP == "/" ? "/" : normP + "/"
        return normC.hasPrefix(prefix)
    }
}
