import AgentsCore
import Foundation
import MimpliControlCore
import RemoteSSH

struct CTOLocalProjectCandidate: Equatable, Sendable {
    let name: String
    let path: String
    let modifiedAt: Date
    let isGitRepo: Bool
}

struct CTOGitHubRepoCandidate: Equatable, Sendable {
    let name: String
    let fullName: String
    let url: String
    let description: String?
    let isPrivate: Bool
    let updatedAt: String?
}

struct CTOGitHubRepoSpec: Equatable, Sendable {
    let owner: String
    let repo: String

    var fullName: String { "\(owner)/\(repo)" }
    var httpsURL: String { "https://github.com/\(owner)/\(repo).git" }
}

/// Discovers local project folders and GitHub repositories, and clones GitHub repositories safely.
enum CTOProjectDiscovery {
    private static let ignoredDirectories: Set<String> = [
        ".git", ".svn", ".hg", "node_modules", ".build", "dist", "build",
        "DerivedData", "__pycache__", ".venv", "venv", ".next", ".nuxt",
        ".turbo", "Pods", "target", "Library", ".Trash", ".cache", "Caches",
    ]

    private static let skippedBundleExtensions: Set<String> = [
        "app", "xcodeproj", "xcworkspace", "playground", "framework",
        "bundle", "kext", "plugin", "pkg", "photoslibrary", "musiclibrary",
    ]

    static func defaultLocalSearchRoots(projectsRoot: String, lastParent: String) -> [String] {
        let candidates = [
            projectsRoot,
            lastParent,
            "~/Projects",
            "~/Projets",
            "~/Pilotage",
            "~/Documents",
            "~/Developer",
            "~/Code",
            "~/Workspace",
            "~/src",
        ]
        var seen = Set<String>()
        var result: [String] = []
        let fm = FileManager.default
        for raw in candidates {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let expanded = (trimmed as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { continue }
            let canonical = URL(fileURLWithPath: expanded, isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: canonical, isDirectory: &isDir), isDir.boolValue else { continue }
            if seen.insert(canonical).inserted {
                result.append(canonical)
            }
        }
        return result
    }

    static func searchLocal(
        query rawQuery: String,
        roots: [String],
        limit: Int = 25,
        maxDepth: Int = 2,
        maxVisited: Int = 1500
    ) -> [CTOLocalProjectCandidate] {
        let clampedLimit = max(1, min(100, limit))
        let normalizedQuery = normalize(rawQuery)
        let queryTokens = normalizedQuery.split(whereSeparator: \.isWhitespace).map(String.init)
        let fm = FileManager.default

        var seenPaths = Set<String>()
        var candidates: [(candidate: CTOLocalProjectCandidate, rank: Int)] = []
        var visited = 0

        func scanDirectory(_ dirURL: URL, depth: Int) {
            guard depth <= maxDepth, visited < maxVisited else { return }
            guard let contents = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else { return }

            for item in contents {
                guard visited < maxVisited else { break }
                let name = item.lastPathComponent
                guard !name.hasPrefix("."), !ignoredDirectories.contains(name) else { continue }
                let ext = item.pathExtension.lowercased()
                if !ext.isEmpty, skippedBundleExtensions.contains(ext) { continue }

                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
                guard values?.isDirectory == true else { continue }
                visited += 1

                let canonical = item.resolvingSymlinksInPath().standardizedFileURL.path
                guard seenPaths.insert(canonical).inserted else { continue }

                let isGitRepo = fm.fileExists(atPath: URL(fileURLWithPath: canonical).appendingPathComponent(".git").path)
                let modifiedAt = values?.contentModificationDate ?? .distantPast

                if let rank = matchRank(name: name, path: canonical, fullQuery: normalizedQuery, tokens: queryTokens) {
                    candidates.append((
                        CTOLocalProjectCandidate(
                            name: name,
                            path: canonical,
                            modifiedAt: modifiedAt,
                            isGitRepo: isGitRepo
                        ),
                        rank
                    ))
                }

                // Do not descend inside a Git repository; only scan depth 2 inside container directories.
                if !isGitRepo && depth < maxDepth {
                    scanDirectory(URL(fileURLWithPath: canonical, isDirectory: true), depth: depth + 1)
                }
            }
        }

        for rawRoot in roots {
            let expanded = (rawRoot as NSString).expandingTildeInPath
            let canonicalRoot = URL(fileURLWithPath: expanded, isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: canonicalRoot.path, isDirectory: &isDir), isDir.boolValue else { continue }
            scanDirectory(canonicalRoot, depth: 1)
        }

        candidates.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.candidate.isGitRepo != rhs.candidate.isGitRepo { return lhs.candidate.isGitRepo }
            if lhs.candidate.modifiedAt != rhs.candidate.modifiedAt { return lhs.candidate.modifiedAt > rhs.candidate.modifiedAt }
            return lhs.candidate.name.localizedCaseInsensitiveCompare(rhs.candidate.name) == .orderedAscending
        }

        return Array(candidates.prefix(clampedLimit).map(\.candidate))
    }

    /// Parses `owner/repo`, `https://github.com/owner/repo[.git]`, or `git@github.com:owner/repo[.git]`.
    static func parseGitHubSpec(_ raw: String) throws -> CTOGitHubRepoSpec {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ControlFailure("Précise un dépôt GitHub au format owner/repo ou une URL GitHub.")
        }

        var pathPart = trimmed
        let prefixes = [
            "https://github.com/",
            "http://github.com/",
            "ssh://git@github.com/",
            "git@github.com:",
            "github.com/",
        ]
        for prefix in prefixes {
            if pathPart.lowercased().hasPrefix(prefix) {
                pathPart = String(pathPart.dropFirst(prefix.count))
                break
            }
        }

        // Strip trailing slash and optional .git suffix.
        while pathPart.hasSuffix("/") { pathPart.removeLast() }
        if pathPart.lowercased().hasSuffix(".git") {
            pathPart = String(pathPart.dropLast(4))
        }

        let parts = pathPart.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else {
            throw ControlFailure("Format de dépôt GitHub invalide : « \(trimmed) ». Attendu : owner/repo ou URL GitHub.")
        }
        let owner = parts[0]
        let repo = parts[1]
        guard isValidGitHubIdentifier(owner), isValidGitHubIdentifier(repo) else {
            throw ControlFailure("Nom de dépôt GitHub invalide : « \(trimmed) ».")
        }
        return CTOGitHubRepoSpec(owner: owner, repo: repo)
    }

    static func locateGHExecutable() -> URL? {
        if let found = UsageCommand.executable(named: "gh") {
            return found
        }
        for candidate in ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        return nil
    }

    static func searchGitHub(
        query rawQuery: String,
        limit: Int = 20,
        ghExecutable: URL? = nil
    ) throws -> [CTOGitHubRepoCandidate] {
        guard let gh = ghExecutable ?? locateGHExecutable() else {
            throw ControlFailure("CLI GitHub (`gh`) introuvable. Installe `gh` ou connecte-le avec `gh auth login`.")
        }
        let clampedLimit = max(1, min(100, limit))
        let trimmedQuery = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedQuery = normalize(trimmedQuery)
        let queryTokens = normalizedQuery.split(whereSeparator: \.isWhitespace).map(String.init)

        var seen = Set<String>()
        var results: [CTOGitHubRepoCandidate] = []

        func appendUnique(_ list: [CTOGitHubRepoCandidate]) {
            for item in list {
                let key = item.fullName.lowercased()
                if seen.insert(key).inserted {
                    results.append(item)
                }
            }
        }

        // 1. User's own repositories (fast, covers private repos).
        let listLimit = trimmedQuery.isEmpty ? clampedLimit : 100
        let listOutput = try SubprocessRunner.run(
            executableURL: gh,
            arguments: [
                "repo", "list",
                "--limit", String(listLimit),
                "--json", "nameWithOwner,name,description,url,updatedAt,isPrivate",
            ],
            timeout: 12
        )
        var listError: String?
        if listOutput.terminationStatus == 0 {
            let parsed = parseGitHubRepoJSON(listOutput.stdout)
            if queryTokens.isEmpty {
                appendUnique(parsed)
            } else {
                let filtered = parsed.filter { repo in
                    let haystack = normalize("\(repo.fullName) \(repo.name) \(repo.description ?? "")")
                    return queryTokens.allSatisfy { haystack.contains($0) }
                }
                appendUnique(filtered)
            }
        } else {
            let stderr = String(decoding: listOutput.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            listError = stderr.isEmpty ? "gh repo list a échoué (code \(listOutput.terminationStatus))." : stderr
        }

        // 2. When a query is supplied and we have room, also search GitHub (orgs + public/accessible repos).
        if !trimmedQuery.isEmpty && results.count < clampedLimit {
            let searchOutput = try SubprocessRunner.run(
                executableURL: gh,
                arguments: [
                    "search", "repos", trimmedQuery,
                    "--limit", String(clampedLimit),
                    "--json", "fullName,name,description,url,updatedAt,isPrivate",
                ],
                timeout: 12
            )
            if searchOutput.terminationStatus == 0 {
                appendUnique(parseGitHubRepoJSON(searchOutput.stdout))
            } else if results.isEmpty, let listError {
                throw ControlFailure(listError)
            } else if results.isEmpty {
                let stderr = String(decoding: searchOutput.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw ControlFailure(stderr.isEmpty ? "gh search repos a échoué (code \(searchOutput.terminationStatus))." : stderr)
            }
        } else if results.isEmpty, let listError {
            throw ControlFailure(listError)
        }

        return Array(results.prefix(clampedLimit))
    }

    static func cloneGitHub(
        _ spec: CTOGitHubRepoSpec,
        into destination: URL,
        ghExecutable: URL? = nil
    ) throws {
        let executable: URL
        let arguments: [String]
        if let gh = ghExecutable ?? locateGHExecutable() {
            executable = gh
            arguments = ["repo", "clone", spec.fullName, destination.path]
        } else {
            executable = URL(fileURLWithPath: "/usr/bin/git")
            arguments = ["clone", spec.httpsURL, destination.path]
        }
        let result = try SubprocessRunner.run(
            executableURL: executable,
            arguments: arguments,
            timeout: 120
        )
        guard result.terminationStatus == 0 else {
            if FileManager.default.fileExists(atPath: destination.path) {
                try? FileManager.default.removeItem(at: destination)
            }
            let stderr = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let stdout = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = !stderr.isEmpty ? stderr : (!stdout.isEmpty ? stdout : "code \(result.terminationStatus)")
            throw ControlFailure("Impossible de cloner \(spec.fullName) : \(detail)")
        }
    }

    // MARK: - Helpers

    private static func isValidGitHubIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value != ".", value != "..", !value.hasPrefix("-") else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "." || scalar == "_" || scalar == "-"
        }
    }

    private static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func matchRank(name: String, path: String, fullQuery: String, tokens: [String]) -> Int? {
        guard !tokens.isEmpty else { return 3 }
        let normalizedName = normalize(name)
        let normalizedPath = normalize(path)
        guard tokens.allSatisfy({ normalizedName.contains($0) || normalizedPath.contains($0) }) else {
            return nil
        }
        if normalizedName == fullQuery { return 0 }
        if normalizedName.hasPrefix(fullQuery) { return 1 }
        if tokens.allSatisfy({ normalizedName.contains($0) }) { return 2 }
        return 3
    }

    static func parseGitHubRepoJSON(_ data: Data) -> [CTOGitHubRepoCandidate] {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return array.compactMap { entry in
            let fullName = (entry["nameWithOwner"] as? String)
                ?? (entry["fullName"] as? String)
            guard let fullName, !fullName.isEmpty else { return nil }
            let fallbackName = fullName.split(separator: "/").last.map(String.init) ?? fullName
            let name = (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName
            let url = (entry["url"] as? String) ?? "https://github.com/\(fullName)"
            let desc = (entry["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let isPrivate = (entry["isPrivate"] as? Bool) ?? false
            let updatedAt = entry["updatedAt"] as? String
            return CTOGitHubRepoCandidate(
                name: name,
                fullName: fullName,
                url: url,
                description: desc,
                isPrivate: isPrivate,
                updatedAt: updatedAt
            )
        }
    }
}
