import AppUI
import RemoteSSH
import AppKit
import Foundation

public enum GitDiffScope: String, Codable, CaseIterable, Equatable, Sendable {
    case all
    case unstaged
    case staged

    public var title: String {
        switch self {
        case .all: return "Tout"
        case .unstaged: return "Non indexés"
        case .staged: return "Indexés"
        }
    }
}

public enum GitDiffViewMode: String, Codable, CaseIterable, Equatable, Sendable {
    case unified
    case split

    public var title: String {
        switch self {
        case .unified: return "Unifié"
        case .split: return "Côte à côte"
        }
    }
}

public struct GitDiffState: Codable, Equatable, Sendable {
    public var id: UUID
    public var isOpen: Bool
    public var selectedPath: String?
    public var scope: GitDiffScope?
    public var viewMode: GitDiffViewMode?
    public var repositoryRoot: String?

    public init(
        id: UUID = UUID(),
        isOpen: Bool = true,
        selectedPath: String? = nil,
        scope: GitDiffScope? = nil,
        viewMode: GitDiffViewMode? = nil,
        repositoryRoot: String? = nil
    ) {
        self.id = id
        self.isOpen = isOpen
        self.selectedPath = selectedPath
        self.scope = scope
        self.viewMode = viewMode
        self.repositoryRoot = repositoryRoot
    }
}

public enum GitFileStatus: String, Codable, Equatable {
    case modified
    case added
    case deleted
    case renamed
    case copied
    case untracked
    case unmerged

    public var badge: String {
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

    public var label: String {
        switch self {
        case .modified: return "Modifié"
        case .added: return "Ajouté"
        case .deleted: return "Supprimé"
        case .renamed: return "Renommé"
        case .copied: return "Copié"
        case .untracked: return "Non suivi"
        case .unmerged: return "En conflit"
        }
    }
}

public struct GitStatusEntry: Equatable {
    public let path: String
    public let oldPath: String?
    public let indexStatus: Character
    public let worktreeStatus: Character

    public var isUntracked: Bool { indexStatus == "?" && worktreeStatus == "?" }
    public var isUnmerged: Bool {
        let pair = "\(indexStatus)\(worktreeStatus)"
        return ["DD", "AU", "UD", "UA", "DU", "AA", "UU"].contains(pair)
    }
    public var hasStagedChanges: Bool { !isUntracked && indexStatus != " " }
    public var hasUnstagedChanges: Bool { isUntracked || worktreeStatus != " " }

    public func status(for scope: GitDiffScope) -> GitFileStatus {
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

public struct GitDiffLine: Equatable {
    public enum Kind: Equatable {
        case context
        case addition
        case deletion
        case noNewline
    }

    public let kind: Kind
    public let oldLineNumber: Int?
    public let newLineNumber: Int?
    public let text: String
}

public struct GitDiffHunk: Equatable {
    public let header: String
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    public let lines: [GitDiffLine]
}

public struct GitDiffFile: Equatable {
    public let path: String
    public let oldPath: String?
    public let status: GitFileStatus
    public let hasStaged: Bool
    public let hasUnstaged: Bool
    public let isBinary: Bool
    public let additions: Int
    public let deletions: Int
    public let hunks: [GitDiffHunk]
    public let rawDiff: String
    public let notice: String?

    public var displayPath: String {
        if let oldPath, oldPath != path { return "\(oldPath) → \(path)" }
        return path
    }

    public var fileName: String {
        (path as NSString).lastPathComponent
    }

    public var parentDirectory: String {
        let dir = (path as NSString).deletingLastPathComponent
        return dir == "." ? "" : dir
    }
}

public struct GitSplitDiffRow: Equatable {
    public enum Kind: Equatable {
        case fileHeader(GitDiffFile)
        case hunkHeader(String)
        case notice(String)
        case pair(left: GitDiffLine?, right: GitDiffLine?, leftSpans: [NSRange], rightSpans: [NSRange])
    }

    public let kind: Kind
}

public struct GitDiffScopeCounts: Equatable {
    public let all: Int
    public let unstaged: Int
    public let staged: Int

    public static let zero = GitDiffScopeCounts(all: 0, unstaged: 0, staged: 0)
}

public struct GitRepositoryOption: Equatable {
    public let root: String
    public let gitDir: String
    public let name: String
}

public struct GitDiffSnapshot: Equatable {
    public let repositories: [GitRepositoryOption]
    public let repositoryRoot: String?
    public let gitDir: String?
    public let branch: String
    public let headShort: String?
    public let hasHead: Bool
    public let ahead: Int
    public let behind: Int
    public let scope: GitDiffScope
    public let counts: GitDiffScopeCounts
    public let files: [GitDiffFile]
    public let truncated: Bool
    public let searchedDirectories: [String]

    public var isRepository: Bool { repositoryRoot != nil }
    public var totalAdditions: Int { files.reduce(0) { $0 + $1.additions } }
    public var totalDeletions: Int { files.reduce(0) { $0 + $1.deletions } }

    public static func notARepository(directories: [String], scope: GitDiffScope) -> GitDiffSnapshot {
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
