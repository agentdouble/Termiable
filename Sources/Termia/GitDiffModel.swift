import AppKit
import Foundation

enum GitDiffScope: String, Codable, CaseIterable, Equatable {
    case all
    case unstaged
    case staged

    var title: String {
        switch self {
        case .all: return "All"
        case .unstaged: return "Unstaged"
        case .staged: return "Staged"
        }
    }
}

enum GitDiffViewMode: String, Codable, CaseIterable, Equatable {
    case unified
    case split

    var title: String {
        switch self {
        case .unified: return "Unified"
        case .split: return "Split"
        }
    }
}

struct GitDiffState: Codable, Equatable {
    var id = UUID()
    var isOpen = true
    var selectedPath: String?
    var scope: GitDiffScope?
    var viewMode: GitDiffViewMode?
    var repositoryRoot: String?
}

enum GitFileStatus: String, Codable, Equatable {
    case modified
    case added
    case deleted
    case renamed
    case copied
    case untracked
    case unmerged

    var badge: String {
        switch self {
        case .modified: return "M"
        case .added: return "A"
        case .deleted: return "D"
        case .renamed: return "R"
        case .copied: return "C"
        case .untracked: return "?"
        case .unmerged: return "U"
        }
    }

    var label: String {
        switch self {
        case .modified: return "Modified"
        case .added: return "Added"
        case .deleted: return "Deleted"
        case .renamed: return "Renamed"
        case .copied: return "Copied"
        case .untracked: return "Untracked"
        case .unmerged: return "Conflicted"
        }
    }
}

struct GitStatusEntry: Equatable {
    let path: String
    let oldPath: String?
    let indexStatus: Character
    let worktreeStatus: Character

    var isUntracked: Bool { indexStatus == "?" && worktreeStatus == "?" }
    var isUnmerged: Bool {
        let pair = "\(indexStatus)\(worktreeStatus)"
        return ["DD", "AU", "UD", "UA", "DU", "AA", "UU"].contains(pair)
    }
    var hasStagedChanges: Bool { !isUntracked && indexStatus != " " }
    var hasUnstagedChanges: Bool { isUntracked || worktreeStatus != " " }

    func status(for scope: GitDiffScope) -> GitFileStatus {
        if isUnmerged { return .unmerged }
        if isUntracked { return .untracked }
        let code: Character
        switch scope {
        case .staged:
            code = indexStatus
        case .unstaged:
            code = worktreeStatus
        case .all:
            code = indexStatus == "A" ? "A"
                : worktreeStatus == "D" || indexStatus == "D" ? "D"
                : indexStatus == "R" || worktreeStatus == "R" ? "R"
                : indexStatus == "C" || worktreeStatus == "C" ? "C"
                : "M"
        }
        switch code {
        case "A": return .added
        case "D": return .deleted
        case "R": return .renamed
        case "C": return .copied
        case "U": return .unmerged
        case "?": return .untracked
        default: return .modified
        }
    }
}

struct GitDiffLine: Equatable {
    enum Kind: Equatable {
        case context
        case addition
        case deletion
        case noNewline
    }

    let kind: Kind
    let oldLineNumber: Int?
    let newLineNumber: Int?
    let text: String
}

struct GitDiffHunk: Equatable {
    let header: String
    let oldStart: Int
    let oldCount: Int
    let newStart: Int
    let newCount: Int
    let lines: [GitDiffLine]
}

struct GitDiffFile: Equatable {
    let path: String
    let oldPath: String?
    let status: GitFileStatus
    let hasStaged: Bool
    let hasUnstaged: Bool
    let isBinary: Bool
    let additions: Int
    let deletions: Int
    let hunks: [GitDiffHunk]
    let rawDiff: String
    let notice: String?

    var displayPath: String {
        if let oldPath, oldPath != path { return "\(oldPath) → \(path)" }
        return path
    }

    var fileName: String {
        (path as NSString).lastPathComponent
    }

    var parentDirectory: String {
        let dir = (path as NSString).deletingLastPathComponent
        return dir == "." ? "" : dir
    }
}

struct GitSplitDiffRow: Equatable {
    enum Kind: Equatable {
        case fileHeader(GitDiffFile)
        case hunkHeader(String)
        case notice(String)
        case pair(left: GitDiffLine?, right: GitDiffLine?, leftSpans: [NSRange], rightSpans: [NSRange])
    }

    let kind: Kind
}

struct GitDiffScopeCounts: Equatable {
    let all: Int
    let unstaged: Int
    let staged: Int

    static let zero = GitDiffScopeCounts(all: 0, unstaged: 0, staged: 0)
}

struct GitRepositoryOption: Equatable {
    let root: String
    let gitDir: String
    let name: String
}

struct GitDiffSnapshot: Equatable {
    let repositories: [GitRepositoryOption]
    let repositoryRoot: String?
    let gitDir: String?
    let branch: String
    let headShort: String?
    let hasHead: Bool
    let ahead: Int
    let behind: Int
    let scope: GitDiffScope
    let counts: GitDiffScopeCounts
    let files: [GitDiffFile]
    let truncated: Bool
    let searchedDirectories: [String]

    var isRepository: Bool { repositoryRoot != nil }
    var totalAdditions: Int { files.reduce(0) { $0 + $1.additions } }
    var totalDeletions: Int { files.reduce(0) { $0 + $1.deletions } }

    static func notARepository(directories: [String], scope: GitDiffScope) -> GitDiffSnapshot {
        GitDiffSnapshot(
            repositories: [],
            repositoryRoot: nil,
            gitDir: nil,
            branch: "",
            headShort: nil,
            hasHead: false,
            ahead: 0,
            behind: 0,
            scope: scope,
            counts: .zero,
            files: [],
            truncated: false,
            searchedDirectories: directories
        )
    }
}
