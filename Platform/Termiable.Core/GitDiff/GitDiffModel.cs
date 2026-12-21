using System.IO;
using System.Text.Json.Serialization;

namespace Termiable.Core.GitDiff;

public enum GitDiffScope
{
    All,
    Unstaged,
    Staged
}

public enum GitDiffViewMode
{
    Unified,
    Split
}

public enum GitFileChangeStatus
{
    Modified,
    Added,
    Deleted,
    Renamed,
    Copied,
    Untracked,
    Unmerged,
    TypeChanged
}

public enum GitDiffLineKind
{
    Header,
    HunkHeader,
    Context,
    Addition,
    Deletion,
    Notice
}

public static class GitDiffModelExtensions
{
    public static string Title(this GitDiffScope scope) => scope switch
    {
        GitDiffScope.All => "All",
        GitDiffScope.Unstaged => "Unstaged",
        GitDiffScope.Staged => "Staged",
        _ => "All"
    };

    public static string ToWireValue(this GitDiffScope scope) => scope switch
    {
        GitDiffScope.Unstaged => "unstaged",
        GitDiffScope.Staged => "staged",
        _ => "all"
    };

    public static GitDiffScope ParseScope(string? value) => value?.Trim().ToLowerInvariant() switch
    {
        "unstaged" => GitDiffScope.Unstaged,
        "staged" => GitDiffScope.Staged,
        _ => GitDiffScope.All
    };

    public static string Title(this GitDiffViewMode mode) => mode switch
    {
        GitDiffViewMode.Split => "Split",
        _ => "Unified"
    };

    public static string ToWireValue(this GitDiffViewMode mode) => mode switch
    {
        GitDiffViewMode.Split => "split",
        _ => "unified"
    };

    public static GitDiffViewMode ParseViewMode(string? value) => value?.Trim().ToLowerInvariant() switch
    {
        "split" => GitDiffViewMode.Split,
        _ => GitDiffViewMode.Unified
    };

    public static char Badge(this GitFileChangeStatus status) => status switch
    {
        GitFileChangeStatus.Modified => 'M',
        GitFileChangeStatus.Added => 'A',
        GitFileChangeStatus.Deleted => 'D',
        GitFileChangeStatus.Renamed => 'R',
        GitFileChangeStatus.Copied => 'C',
        GitFileChangeStatus.Untracked => '?',
        GitFileChangeStatus.Unmerged => 'U',
        GitFileChangeStatus.TypeChanged => 'T',
        _ => 'M'
    };

    public static string BadgeText(this GitFileChangeStatus status) => status.Badge().ToString();

    public static string Label(this GitFileChangeStatus status) => status switch
    {
        GitFileChangeStatus.Modified => "Modified",
        GitFileChangeStatus.Added => "Added",
        GitFileChangeStatus.Deleted => "Deleted",
        GitFileChangeStatus.Renamed => "Renamed",
        GitFileChangeStatus.Copied => "Copied",
        GitFileChangeStatus.Untracked => "Untracked",
        GitFileChangeStatus.Unmerged => "Conflicted",
        GitFileChangeStatus.TypeChanged => "Type Changed",
        _ => "Modified"
    };

    public static string ToWireValue(this GitFileChangeStatus status) => status switch
    {
        GitFileChangeStatus.Added => "added",
        GitFileChangeStatus.Deleted => "deleted",
        GitFileChangeStatus.Renamed => "renamed",
        GitFileChangeStatus.Copied => "copied",
        GitFileChangeStatus.Untracked => "untracked",
        GitFileChangeStatus.Unmerged => "unmerged",
        GitFileChangeStatus.TypeChanged => "typechanged",
        _ => "modified"
    };
}

public sealed record GitRepositoryInfo(
    string Root,
    string GitDir,
    string Name);

public sealed record GitStatusEntry(
    string Path,
    string? OriginalPath,
    char IndexStatus,
    char WorktreeStatus)
{
    public bool IsUntracked => IndexStatus == '?' && WorktreeStatus == '?';

    public bool IsUnmerged =>
        IndexStatus == 'U' ||
        WorktreeStatus == 'U' ||
        (IndexStatus == 'D' && WorktreeStatus == 'D') ||
        (IndexStatus == 'A' && WorktreeStatus == 'A');

    public bool HasStagedChanges => !IsUntracked && IndexStatus != ' ';

    public bool HasUnstagedChanges => IsUntracked || WorktreeStatus != ' ';

    public bool MatchesScope(GitDiffScope scope) => scope switch
    {
        GitDiffScope.Staged => HasStagedChanges,
        GitDiffScope.Unstaged => HasUnstagedChanges,
        _ => HasStagedChanges || HasUnstagedChanges
    };

    public GitFileChangeStatus StatusFor(GitDiffScope scope)
    {
        if (IsUnmerged) return GitFileChangeStatus.Unmerged;
        if (IsUntracked) return GitFileChangeStatus.Untracked;

        char code = scope switch
        {
            GitDiffScope.Staged => IndexStatus,
            GitDiffScope.Unstaged => WorktreeStatus,
            _ => IndexStatus == 'A' ? 'A'
                : WorktreeStatus == 'D' || IndexStatus == 'D' ? 'D'
                : IndexStatus == 'R' || WorktreeStatus == 'R' ? 'R'
                : IndexStatus == 'C' || WorktreeStatus == 'C' ? 'C'
                : IndexStatus == 'T' || WorktreeStatus == 'T' ? 'T'
                : 'M'
        };

        return code switch
        {
            'A' => GitFileChangeStatus.Added,
            'D' => GitFileChangeStatus.Deleted,
            'R' => GitFileChangeStatus.Renamed,
            'C' => GitFileChangeStatus.Copied,
            'U' => GitFileChangeStatus.Unmerged,
            '?' => GitFileChangeStatus.Untracked,
            'T' => GitFileChangeStatus.TypeChanged,
            _ => GitFileChangeStatus.Modified
        };
    }
}

public sealed record GitChangedFile(
    string Path,
    string? OriginalPath,
    GitFileChangeStatus Status,
    bool IsStaged,
    bool IsUnstaged,
    bool IsUntracked,
    bool IsConflicted,
    int Additions,
    int Deletions)
{
    [JsonIgnore]
    public char Badge => Status.Badge();

    [JsonIgnore]
    public string DisplayPath =>
        !string.IsNullOrEmpty(OriginalPath) && !string.Equals(OriginalPath, Path, StringComparison.Ordinal)
            ? $"{OriginalPath} → {Path}"
            : Path;

    [JsonIgnore]
    public string FileName
    {
        get
        {
            var trimmed = Path.TrimEnd('/', '\\');
            var slash = trimmed.LastIndexOfAny(['/', '\\']);
            return slash >= 0 ? trimmed[(slash + 1)..] : trimmed;
        }
    }

    [JsonIgnore]
    public string ParentDirectory
    {
        get
        {
            var trimmed = Path.TrimEnd('/', '\\');
            var slash = trimmed.LastIndexOfAny(['/', '\\']);
            return slash > 0 ? trimmed[..slash] : "";
        }
    }
}

/// <summary>
/// UTF-16 character offset and length for intraline word/character diff highlights.
/// </summary>
public readonly record struct GitDiffSpan(int Start, int Length)
{
    [JsonIgnore]
    public int End => Start + Length;
}

public sealed record GitUnifiedLine(
    GitDiffLineKind Kind,
    int? OldLineNumber,
    int? NewLineNumber,
    string Text,
    IReadOnlyList<GitDiffSpan> Highlights);

public sealed record GitSplitRow(
    GitUnifiedLine? Left,
    GitUnifiedLine? Right,
    bool IsHunkHeader,
    string? HunkHeaderText);

public sealed record GitDiffHunk(
    string Header,
    int OldStart,
    int OldCount,
    int NewStart,
    int NewCount,
    IReadOnlyList<GitUnifiedLine> Lines);

public sealed record GitFileDiff(
    string Path,
    string? OriginalPath,
    bool IsBinary,
    bool IsTruncated,
    int Additions,
    int Deletions,
    IReadOnlyList<GitDiffHunk> Hunks,
    IReadOnlyList<GitUnifiedLine> UnifiedLines,
    IReadOnlyList<GitSplitRow> SplitRows)
{
    public GitFileChangeStatus Status { get; init; } = GitFileChangeStatus.Modified;
    public string? Notice { get; init; }
    public string RawDiff { get; init; } = "";

    [JsonIgnore]
    public string DisplayPath =>
        !string.IsNullOrEmpty(OriginalPath) && !string.Equals(OriginalPath, Path, StringComparison.Ordinal)
            ? $"{OriginalPath} → {Path}"
            : Path;
}

public readonly record struct GitDiffScopeCounts(int All, int Unstaged, int Staged)
{
    public static readonly GitDiffScopeCounts Zero = new(0, 0, 0);
}

public sealed record GitDiffSnapshot(
    bool IsRepo,
    IReadOnlyList<GitRepositoryInfo> Repositories,
    string? RepositoryRoot,
    string? Branch,
    string? HeadShort,
    bool HasHead,
    int Ahead,
    int Behind,
    int TotalAdditions,
    int TotalDeletions,
    IReadOnlyList<GitChangedFile> Files,
    IReadOnlyList<GitFileDiff> Diffs,
    bool Truncated)
{
    public GitDiffScopeCounts ScopeCounts { get; init; } =
        new(
            All: Files.Count(f => f.IsStaged || f.IsUnstaged || f.IsUntracked || f.IsConflicted),
            Unstaged: Files.Count(f => f.IsUnstaged || f.IsUntracked),
            Staged: Files.Count(f => f.IsStaged));

    public IReadOnlyList<string> SearchedDirectories { get; init; } = [];

    [JsonIgnore]
    public string? ActiveGitDir =>
        RepositoryRoot is null
            ? null
            : Repositories.FirstOrDefault(r => string.Equals(r.Root, RepositoryRoot, StringComparison.Ordinal))?.GitDir;

    public static GitDiffSnapshot NotARepository(IReadOnlyList<string>? searchedDirectories = null) =>
        new(
            IsRepo: false,
            Repositories: [],
            RepositoryRoot: null,
            Branch: null,
            HeadShort: null,
            HasHead: false,
            Ahead: 0,
            Behind: 0,
            TotalAdditions: 0,
            TotalDeletions: 0,
            Files: [],
            Diffs: [],
            Truncated: false)
        {
            ScopeCounts = GitDiffScopeCounts.Zero,
            SearchedDirectories = searchedDirectories ?? []
        };
}
