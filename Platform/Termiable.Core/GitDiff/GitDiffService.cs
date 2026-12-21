using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Terminal;

namespace Termiable.Core.GitDiff;

/// <summary>
/// Fetches Git repository snapshots and unified/split diffs and executes Stage / Unstage / Discard
/// across Local (Windows &amp; Linux), WSL, and SSH without contending on optional Git locks.
/// </summary>
public sealed class GitDiffService
{
    public const int MaxDiffBytes = 4 * 1024 * 1024;
    public const int MaxUntrackedBytes = GitDiffParser.MaxUntrackedFileBytes;
    public const string EmptyTreeHash = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";

    private static readonly string[] SanitizedGitVariables =
    [
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_PREFIX"
    ];

    public async Task<GitDiffSnapshot> GetSnapshotAsync(
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        IReadOnlyList<string>? candidateDirectories = null,
        IReadOnlyList<Guid>? sshPanes = null,
        string? preferredRoot = null,
        GitDiffScope scope = GitDiffScope.All,
        CancellationToken cancellation = default)
    {
        var dirs = DeduplicatePaths(candidateDirectories is { Count: > 0 }
            ? candidateDirectories
            : [location.Directory]);

        return location.Kind switch
        {
            HostKind.Ssh => await RemoteSnapshotAsync(location, connections, dirs, sshPanes ?? [], preferredRoot, scope, cancellation)
                .ConfigureAwait(false),
            HostKind.Wsl => await WslSnapshotAsync(location, dirs, preferredRoot, scope, cancellation)
                .ConfigureAwait(false),
            _ => await LocalSnapshotAsync(dirs, preferredRoot, scope, cancellation)
                .ConfigureAwait(false)
        };
    }

    public Task StageAsync(
        ExecutionLocation repoLocation,
        IReadOnlyList<SshConnection> connections,
        string filePath,
        CancellationToken cancellation = default) =>
        StageAsync(
            repoLocation,
            connections,
            new GitChangedFile(filePath, null, GitFileChangeStatus.Modified, false, true, false, false, 0, 0),
            cancellation);

    public async Task StageAsync(
        ExecutionLocation repoLocation,
        IReadOnlyList<SshConnection> connections,
        GitChangedFile file,
        CancellationToken cancellation = default)
    {
        if (repoLocation.Kind == HostKind.Ssh)
        {
            await RunSshRpcAsync(repoLocation, connections, "stage", repoLocation.Directory, file.Path, null, cancellation)
                .ConfigureAwait(false);
            if (!string.IsNullOrEmpty(file.OriginalPath) && !string.Equals(file.OriginalPath, file.Path, StringComparison.Ordinal))
            {
                await RunSshRpcAsync(repoLocation, connections, "stage", repoLocation.Directory, file.OriginalPath, null, cancellation)
                    .ConfigureAwait(false);
            }
            return;
        }

        List<string> paths = [file.Path];
        if (!string.IsNullOrEmpty(file.OriginalPath) && !string.Equals(file.OriginalPath, file.Path, StringComparison.Ordinal))
            paths.Add(file.OriginalPath);

        await RunGitCheckedAsync(repoLocation, repoLocation.Directory, ["add", "--", .. paths], allowOptionalLocks: true, cancellation: cancellation)
            .ConfigureAwait(false);
    }

    public Task UnstageAsync(
        ExecutionLocation repoLocation,
        IReadOnlyList<SshConnection> connections,
        string filePath,
        string? originalPath,
        bool hasHead,
        CancellationToken cancellation = default) =>
        UnstageAsync(
            repoLocation,
            connections,
            new GitChangedFile(filePath, originalPath, GitFileChangeStatus.Modified, true, false, false, false, 0, 0),
            hasHead,
            cancellation);

    public async Task UnstageAsync(
        ExecutionLocation repoLocation,
        IReadOnlyList<SshConnection> connections,
        GitChangedFile file,
        bool hasHead,
        CancellationToken cancellation = default)
    {
        List<string> paths = [file.Path];
        if (!string.IsNullOrEmpty(file.OriginalPath) && !string.Equals(file.OriginalPath, file.Path, StringComparison.Ordinal))
            paths.Add(file.OriginalPath);

        if (repoLocation.Kind == HostKind.Ssh)
        {
            var payload = JsonSerializer.SerializeToUtf8Bytes(new RemoteUnstageRequest(paths, hasHead));
            await RunSshRpcAsync(repoLocation, connections, "unstage", repoLocation.Directory, "", payload, cancellation)
                .ConfigureAwait(false);
            return;
        }

        string[] prefix = hasHead ? ["reset", "-q", "HEAD", "--"] : ["rm", "-q", "--cached", "--"];
        await RunGitCheckedAsync(repoLocation, repoLocation.Directory, [.. prefix, .. paths], allowOptionalLocks: true, cancellation: cancellation)
            .ConfigureAwait(false);
    }

    public async Task DiscardAsync(
        ExecutionLocation repoLocation,
        IReadOnlyList<SshConnection> connections,
        GitChangedFile file,
        GitDiffScope scope,
        bool hasHead,
        CancellationToken cancellation = default)
    {
        if (repoLocation.Kind == HostKind.Ssh)
        {
            var statusWire = file.IsUntracked ? "untracked" : file.Status.ToWireValue();
            var payload = JsonSerializer.SerializeToUtf8Bytes(new RemoteDiscardRequest(
                Path: file.Path,
                OldPath: file.OriginalPath ?? "",
                Status: statusWire,
                Scope: scope.ToWireValue(),
                HasHead: hasHead ? "1" : "0"));
            await RunSshRpcAsync(repoLocation, connections, "discard", repoLocation.Directory, "", payload, cancellation)
                .ConfigureAwait(false);
            return;
        }

        if (file.IsUntracked || file.Status == GitFileChangeStatus.Untracked)
        {
            await TrashUntrackedAsync(repoLocation, file.Path, cancellation).ConfigureAwait(false);
            return;
        }

        switch (scope)
        {
            case GitDiffScope.Staged:
                await UnstageAsync(repoLocation, connections, file, hasHead, cancellation).ConfigureAwait(false);
                return;

            case GitDiffScope.Unstaged:
                await RunGitCheckedAsync(
                    repoLocation,
                    repoLocation.Directory,
                    ["checkout", "--", file.Path],
                    allowOptionalLocks: true,
                    cancellation: cancellation).ConfigureAwait(false);
                return;

            case GitDiffScope.All:
            default:
            {
                var repoRoot = repoLocation.Directory;
                if (!string.IsNullOrEmpty(file.OriginalPath) && !string.Equals(file.OriginalPath, file.Path, StringComparison.Ordinal))
                {
                    try
                    {
                        await UnstageAsync(repoLocation, connections, file, hasHead, cancellation).ConfigureAwait(false);
                    }
                    catch
                    {
                        // Continue restoring HEAD / trashing new destination even if unstage was partial.
                    }

                    var oldInHead = hasHead && await ExistsInHeadAsync(repoLocation, repoRoot, file.OriginalPath, cancellation).ConfigureAwait(false);
                    if (oldInHead)
                    {
                        await RunGitCheckedAsync(
                            repoLocation,
                            repoRoot,
                            ["checkout", "HEAD", "--", file.OriginalPath],
                            allowOptionalLocks: true,
                            cancellation: cancellation).ConfigureAwait(false);
                    }

                    var newInHead = hasHead && await ExistsInHeadAsync(repoLocation, repoRoot, file.Path, cancellation).ConfigureAwait(false);
                    if (newInHead)
                    {
                        await RunGitCheckedAsync(
                            repoLocation,
                            repoRoot,
                            ["checkout", "HEAD", "--", file.Path],
                            allowOptionalLocks: true,
                            cancellation: cancellation).ConfigureAwait(false);
                    }
                    else
                    {
                        await TrashUntrackedAsync(repoLocation, file.Path, cancellation).ConfigureAwait(false);
                    }
                }
                else
                {
                    var existsInHead = hasHead && await ExistsInHeadAsync(repoLocation, repoRoot, file.Path, cancellation).ConfigureAwait(false);
                    if (existsInHead)
                    {
                        await RunGitCheckedAsync(
                            repoLocation,
                            repoRoot,
                            ["checkout", "HEAD", "--", file.Path],
                            allowOptionalLocks: true,
                            cancellation: cancellation).ConfigureAwait(false);
                    }
                    else
                    {
                        try
                        {
                            await UnstageAsync(repoLocation, connections, file, hasHead, cancellation).ConfigureAwait(false);
                        }
                        catch
                        {
                            // Already unstaged.
                        }
                        await TrashUntrackedAsync(repoLocation, file.Path, cancellation).ConfigureAwait(false);
                    }
                }
                return;
            }
        }
    }

    // -------------------------------------------------------------------------
    // Local Snapshot (Windows & Linux)
    // -------------------------------------------------------------------------

    private async Task<GitDiffSnapshot> LocalSnapshotAsync(
        IReadOnlyList<string> directories,
        string? preferredRoot,
        GitDiffScope scope,
        CancellationToken cancellation)
    {
        var repos = new List<GitRepositoryInfo>();
        var seenRoots = new HashSet<string>(OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal);

        foreach (var rawDir in directories)
        {
            var expanded = Path.GetFullPath(AppChannel.ExpandHome(rawDir));
            if (!Directory.Exists(expanded)) continue;
            var discovered = await DiscoverLocalRepositoryAsync(expanded, cancellation).ConfigureAwait(false);
            if (discovered is not null && seenRoots.Add(discovered.Root))
                repos.Add(discovered);
        }

        var rootComparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        var active = (!string.IsNullOrEmpty(preferredRoot)
            ? repos.FirstOrDefault(r => string.Equals(r.Root, preferredRoot, rootComparison))
            : null) ?? repos.FirstOrDefault();

        if (active is null)
            return GitDiffSnapshot.NotARepository(directories);

        var localLocation = new ExecutionLocation(HostKind.Local, active.Root);
        return await BuildHostSnapshotAsync(localLocation, repos, active, directories, scope, cancellation).ConfigureAwait(false);
    }

    private async Task<GitRepositoryInfo?> DiscoverLocalRepositoryAsync(string directory, CancellationToken cancellation)
    {
        var location = new ExecutionLocation(HostKind.Local, directory);
        var res = await RunGitAsync(location, directory, ["rev-parse", "--show-toplevel", "--git-dir"],
            allowOptionalLocks: false, maxBytes: 64 * 1024, cancellation: cancellation).ConfigureAwait(false);
        if (res.ExitCode != 0) return null;

        var lines = res.Text.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries);
        if (lines.Length < 2) return null;

        var rawRoot = lines[0].Trim();
        var root = OperatingSystem.IsWindows()
            ? Path.GetFullPath(rawRoot.Replace('/', Path.DirectorySeparatorChar))
            : Path.GetFullPath(rawRoot);
        var rawGitDir = lines[1].Trim();
        var gitDir = Path.IsPathFullyQualified(rawGitDir)
            ? Path.GetFullPath(rawGitDir)
            : Path.GetFullPath(Path.Combine(directory, rawGitDir));
        var name = Path.GetFileName(Path.TrimEndingDirectorySeparator(root));
        if (string.IsNullOrEmpty(name)) name = root;

        return new GitRepositoryInfo(root, gitDir, name);
    }

    // -------------------------------------------------------------------------
    // WSL Snapshot
    // -------------------------------------------------------------------------

    private async Task<GitDiffSnapshot> WslSnapshotAsync(
        ExecutionLocation baseLocation,
        IReadOnlyList<string> directories,
        string? preferredRoot,
        GitDiffScope scope,
        CancellationToken cancellation)
    {
        var repos = new List<GitRepositoryInfo>();
        var seenRoots = new HashSet<string>(StringComparer.Ordinal);

        foreach (var dir in directories)
        {
            var res = await RunGitAsync(baseLocation, dir, ["rev-parse", "--show-toplevel", "--git-dir"],
                allowOptionalLocks: false, maxBytes: 64 * 1024, cancellation: cancellation).ConfigureAwait(false);
            if (res.ExitCode != 0) continue;

            var lines = res.Text.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries);
            if (lines.Length < 2) continue;

            var root = lines[0].Trim();
            var rawGitDir = lines[1].Trim();
            var gitDir = rawGitDir.StartsWith('/')
                ? NormalizePosixPath(rawGitDir)
                : NormalizePosixPath(dir.TrimEnd('/') + "/" + rawGitDir);
            var name = root.TrimEnd('/').Split('/').LastOrDefault();
            if (string.IsNullOrEmpty(name)) name = root;

            if (seenRoots.Add(root))
                repos.Add(new GitRepositoryInfo(root, gitDir, name));
        }

        var active = (!string.IsNullOrEmpty(preferredRoot)
            ? repos.FirstOrDefault(r => string.Equals(r.Root, preferredRoot, StringComparison.Ordinal))
            : null) ?? repos.FirstOrDefault();

        if (active is null)
            return GitDiffSnapshot.NotARepository(directories);

        var activeLocation = baseLocation with { Directory = active.Root };
        return await BuildHostSnapshotAsync(activeLocation, repos, active, directories, scope, cancellation).ConfigureAwait(false);
    }

    private async Task<GitDiffSnapshot> BuildHostSnapshotAsync(
        ExecutionLocation repoLocation,
        IReadOnlyList<GitRepositoryInfo> repos,
        GitRepositoryInfo active,
        IReadOnlyList<string> searchedDirectories,
        GitDiffScope scope,
        CancellationToken cancellation)
    {
        var root = active.Root;

        var headRes = await RunGitAsync(
            repoLocation,
            root,
            ["rev-parse", "--verify", "--quiet", "--short", "HEAD^{commit}"],
            allowOptionalLocks: false,
            maxBytes: 4096,
            cancellation: cancellation).ConfigureAwait(false);
        var headShort = headRes.ExitCode == 0 ? headRes.Text.Trim() : "";
        var hasHead = headShort.Length > 0;

        var branchRes = await RunGitAsync(
            repoLocation,
            root,
            ["symbolic-ref", "--quiet", "--short", "HEAD"],
            allowOptionalLocks: false,
            maxBytes: 4096,
            cancellation: cancellation).ConfigureAwait(false);
        var symBranch = branchRes.ExitCode == 0 ? branchRes.Text.Trim() : "";
        var branch = symBranch.Length > 0
            ? symBranch
            : hasHead ? $"HEAD @ {headShort}" : "HEAD";

        int ahead = 0, behind = 0;
        if (hasHead)
        {
            var abRes = await RunGitAsync(
                repoLocation,
                root,
                ["rev-list", "--left-right", "--count", "HEAD...@{upstream}"],
                allowOptionalLocks: false,
                maxBytes: 4096,
                cancellation: cancellation).ConfigureAwait(false);
            if (abRes.ExitCode == 0)
            {
                var parts = abRes.Text.Trim().Split([' ', '\t', '\r', '\n'], StringSplitOptions.RemoveEmptyEntries);
                if (parts.Length == 2 &&
                    int.TryParse(parts[0], NumberStyles.Integer, CultureInfo.InvariantCulture, out var parsedAhead) &&
                    int.TryParse(parts[1], NumberStyles.Integer, CultureInfo.InvariantCulture, out var parsedBehind))
                {
                    ahead = parsedAhead;
                    behind = parsedBehind;
                }
            }
        }

        var statusRes = await RunGitCheckedAsync(
            repoLocation,
            root,
            ["status", "--porcelain=v1", "-z", "-uall"],
            allowOptionalLocks: false,
            maxBytes: 16 * 1024 * 1024,
            cancellation: cancellation).ConfigureAwait(false);
        var entries = GitDiffParser.ParseStatusPorcelainZ(statusRes.Data);
        var scopeCounts = ComputeScopeCounts(entries);

        var diffArgs = new List<string> { "-c", "core.quotepath=false", "diff", "--no-ext-diff", "--no-color", "-M" };
        switch (scope)
        {
            case GitDiffScope.Staged:
                diffArgs.Add("--cached");
                break;
            case GitDiffScope.Unstaged:
                break;
            case GitDiffScope.All:
                diffArgs.Add(hasHead ? "HEAD" : await ResolveEmptyTreeHashAsync(repoLocation, root, cancellation).ConfigureAwait(false));
                break;
        }

        var diffRes = await RunGitAsync(
            repoLocation,
            root,
            diffArgs,
            allowOptionalLocks: false,
            maxBytes: MaxDiffBytes,
            cancellation: cancellation).ConfigureAwait(false);
        if (diffRes.ExitCode != 0 && !diffRes.Truncated)
        {
            // Retry with well-known SHA-1 empty tree failed or diff error; surface meaningful stderr.
            var errMsg = diffRes.ErrorText.Trim();
            throw new InvalidOperationException(errMsg.Length > 0 ? errMsg : $"git diff exited with code {diffRes.ExitCode}.");
        }

        var diffs = new List<GitFileDiff>(GitDiffParser.ParseUnifiedDiff(diffRes.Text, entries, scope));
        var seenPaths = new HashSet<string>(diffs.Select(d => d.Path), StringComparer.Ordinal);

        if (scope is GitDiffScope.All or GitDiffScope.Unstaged)
        {
            foreach (var entry in entries)
            {
                if (!entry.IsUntracked || !seenPaths.Add(entry.Path)) continue;
                var untrackedDiff = repoLocation.Kind == HostKind.Wsl
                    ? await ReadWslUntrackedAsync(repoLocation, root, entry.Path, cancellation).ConfigureAwait(false)
                    : await ReadLocalUntrackedAsync(root, entry.Path, cancellation).ConfigureAwait(false);
                diffs.Add(untrackedDiff);
            }
        }

        foreach (var entry in entries)
        {
            if (!entry.MatchesScope(scope) || !seenPaths.Add(entry.Path)) continue;
            diffs.Add(GitDiffParser.CreateStatusFallbackDiff(entry, scope));
        }

        return AssembleSnapshot(
            repos: repos,
            activeRoot: root,
            branch: branch,
            headShort: hasHead ? headShort : null,
            hasHead: hasHead,
            ahead: ahead,
            behind: behind,
            entries: entries,
            diffs: diffs,
            scope: scope,
            scopeCounts: scopeCounts,
            truncated: diffRes.Truncated,
            searchedDirectories: searchedDirectories);
    }

    // -------------------------------------------------------------------------
    // SSH Snapshot & RPC (~/.local/share/termish/ssh-v1/rpc/git_diff.py + inline fallback)
    // -------------------------------------------------------------------------

    private async Task<GitDiffSnapshot> RemoteSnapshotAsync(
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        IReadOnlyList<string> directories,
        IReadOnlyList<Guid> sshPanes,
        string? preferredRoot,
        GitDiffScope scope,
        CancellationToken cancellation)
    {
        var req = new RemoteSnapshotRequest(
            Directories: directories,
            Panes: sshPanes.Select(p => p.ToString("D").ToLowerInvariant()).ToArray(),
            PreferredRoot: preferredRoot ?? "",
            Scope: scope.ToWireValue(),
            MaxDiffBytes: MaxDiffBytes,
            MaxUntrackedBytes: MaxUntrackedBytes);

        var input = JsonSerializer.SerializeToUtf8Bytes(req);
        var rawOutput = await RunSshRpcAsync(location, connections, "snapshot", "", "", input, cancellation)
            .ConfigureAwait(false);

        var payload = JsonSerializer.Deserialize<RemoteSnapshotResponse>(rawOutput, RpcJsonOptions)
            ?? throw new InvalidDataException("Invalid Git Diff RPC payload from SSH host.");

        if (string.IsNullOrEmpty(payload.ActiveRoot))
            return GitDiffSnapshot.NotARepository(payload.Searched ?? directories);

        var statusBytes = string.IsNullOrEmpty(payload.StatusBase64)
            ? []
            : Convert.FromBase64String(payload.StatusBase64);
        var entries = GitDiffParser.ParseStatusPorcelainZ(statusBytes);
        var scopeCounts = ComputeScopeCounts(entries);

        var diffs = new List<GitFileDiff>(GitDiffParser.ParseUnifiedDiff(payload.Diff ?? "", entries, scope));
        var seenPaths = new HashSet<string>(diffs.Select(d => d.Path), StringComparer.Ordinal);

        if (scope is GitDiffScope.All or GitDiffScope.Unstaged && payload.Untracked is not null)
        {
            foreach (var item in payload.Untracked)
            {
                if (string.IsNullOrEmpty(item.Path) || !seenPaths.Add(item.Path)) continue;
                var decoded = !string.IsNullOrEmpty(item.Base64) ? Convert.FromBase64String(item.Base64) : null;
                diffs.Add(GitDiffParser.SynthesizeUntrackedDiff(item.Path, decoded, item.Size, MaxUntrackedBytes));
            }
        }

        foreach (var entry in entries)
        {
            if (!entry.MatchesScope(scope) || !seenPaths.Add(entry.Path)) continue;
            diffs.Add(GitDiffParser.CreateStatusFallbackDiff(entry, scope));
        }

        var repos = (payload.Repositories ?? [])
            .Select(r => new GitRepositoryInfo(r.Root, r.GitDir, r.Name))
            .ToArray();

        return AssembleSnapshot(
            repos: repos,
            activeRoot: payload.ActiveRoot,
            branch: payload.Branch ?? "HEAD",
            headShort: string.IsNullOrEmpty(payload.HeadShort) ? null : payload.HeadShort,
            hasHead: payload.HasHead,
            ahead: payload.Ahead,
            behind: payload.Behind,
            entries: entries,
            diffs: diffs,
            scope: scope,
            scopeCounts: scopeCounts,
            truncated: payload.Truncated,
            searchedDirectories: payload.Searched ?? directories);
    }

    private static GitDiffSnapshot AssembleSnapshot(
        IReadOnlyList<GitRepositoryInfo> repos,
        string activeRoot,
        string branch,
        string? headShort,
        bool hasHead,
        int ahead,
        int behind,
        IReadOnlyList<GitStatusEntry> entries,
        List<GitFileDiff> diffs,
        GitDiffScope scope,
        GitDiffScopeCounts scopeCounts,
        bool truncated,
        IReadOnlyList<string> searchedDirectories)
    {
        diffs.Sort((a, b) => NaturalPathCompare(a.Path, b.Path));

        var entryByPath = new Dictionary<string, GitStatusEntry>(StringComparer.Ordinal);
        foreach (var e in entries)
            entryByPath.TryAdd(e.Path, e);

        var changedFiles = new List<GitChangedFile>(diffs.Count);
        var totalAdd = 0;
        var totalDel = 0;

        foreach (var diff in diffs)
        {
            totalAdd += diff.Additions;
            totalDel += diff.Deletions;

            entryByPath.TryGetValue(diff.Path, out var entry);
            var status = entry?.StatusFor(scope) ?? diff.Status;
            var isUntracked = entry?.IsUntracked ?? (status == GitFileChangeStatus.Untracked);
            var isConflicted = entry?.IsUnmerged ?? (status == GitFileChangeStatus.Unmerged);
            var isStaged = entry?.HasStagedChanges ?? (scope == GitDiffScope.Staged);
            var isUnstaged = entry?.HasUnstagedChanges ?? (scope != GitDiffScope.Staged);

            changedFiles.Add(new GitChangedFile(
                Path: diff.Path,
                OriginalPath: diff.OriginalPath ?? entry?.OriginalPath,
                Status: status,
                IsStaged: isStaged,
                IsUnstaged: isUnstaged,
                IsUntracked: isUntracked,
                IsConflicted: isConflicted,
                Additions: diff.Additions,
                Deletions: diff.Deletions));
        }

        return new GitDiffSnapshot(
            IsRepo: true,
            Repositories: repos,
            RepositoryRoot: activeRoot,
            Branch: branch,
            HeadShort: headShort,
            HasHead: hasHead,
            Ahead: ahead,
            Behind: behind,
            TotalAdditions: totalAdd,
            TotalDeletions: totalDel,
            Files: changedFiles,
            Diffs: diffs,
            Truncated: truncated)
        {
            ScopeCounts = scopeCounts,
            SearchedDirectories = searchedDirectories
        };
    }

    private static GitDiffScopeCounts ComputeScopeCounts(IReadOnlyList<GitStatusEntry> entries)
    {
        int all = 0, unstaged = 0, staged = 0;
        foreach (var e in entries)
        {
            if (e.HasStagedChanges || e.HasUnstagedChanges) all++;
            if (e.HasUnstagedChanges) unstaged++;
            if (e.HasStagedChanges) staged++;
        }
        return new GitDiffScopeCounts(all, unstaged, staged);
    }

    private static int NaturalPathCompare(string a, string b) =>
        string.Compare(a, b, StringComparison.OrdinalIgnoreCase) is var ci and not 0
            ? ci
            : string.CompareOrdinal(a, b);

    // -------------------------------------------------------------------------
    // Untracked Read & Trash Helpers (Windows Recycle Bin + XDG Trash)
    // -------------------------------------------------------------------------

    private static async Task<GitFileDiff> ReadLocalUntrackedAsync(string repoRoot, string relativePath, CancellationToken cancellation)
    {
        var fullPath = Path.Combine(repoRoot, relativePath.Replace('/', Path.DirectorySeparatorChar));
        try
        {
            var fileInfo = new FileInfo(fullPath);
            if (fileInfo.LinkTarget is { } symlinkTarget)
            {
                return GitDiffParser.SynthesizeUntrackedDiff(relativePath, Encoding.UTF8.GetBytes(symlinkTarget));
            }
            if (!fileInfo.Exists)
            {
                return GitDiffParser.SynthesizeUntrackedDiff(relativePath, null);
            }
            if (fileInfo.Length > MaxUntrackedBytes)
            {
                return GitDiffParser.SynthesizeUntrackedDiff(relativePath, null, fileInfo.Length, MaxUntrackedBytes);
            }

            await using var stream = new FileStream(fullPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            var buffer = new byte[MaxUntrackedBytes + 1];
            var total = 0;
            while (total < buffer.Length)
            {
                var read = await stream.ReadAsync(buffer.AsMemory(total, buffer.Length - total), cancellation).ConfigureAwait(false);
                if (read == 0) break;
                total += read;
            }
            if (total > MaxUntrackedBytes)
                return GitDiffParser.SynthesizeUntrackedDiff(relativePath, null, total, MaxUntrackedBytes);

            return GitDiffParser.SynthesizeUntrackedDiff(relativePath, buffer[..total], total, MaxUntrackedBytes);
        }
        catch
        {
            return GitDiffParser.SynthesizeUntrackedDiff(relativePath, null);
        }
    }

    private static async Task<GitFileDiff> ReadWslUntrackedAsync(
        ExecutionLocation wslLocation,
        string repoRoot,
        string relativePath,
        CancellationToken cancellation)
    {
        const string script = """
            import base64, json, os, sys
            full = os.path.join(sys.argv[1], sys.argv[2])
            limit = int(sys.argv[3])
            try:
                st = os.lstat(full)
                if os.path.islink(full):
                    t = os.readlink(full).encode('utf-8')
                    print(json.dumps({'b64': base64.b64encode(t).decode('ascii'), 'size': len(t)}))
                elif st.st_size > limit:
                    print(json.dumps({'b64': None, 'size': st.st_size}))
                else:
                    with open(full, 'rb') as f:
                        blob = f.read(limit + 1)
                    if len(blob) > limit:
                        print(json.dumps({'b64': None, 'size': len(blob)}))
                    else:
                        print(json.dumps({'b64': base64.b64encode(blob).decode('ascii'), 'size': len(blob)}))
            except OSError:
                print(json.dumps({'b64': None, 'size': None}))
            """;

        try
        {
            var cmd = BuildWslCommand(wslLocation.Distribution!, repoRoot, "python3",
                ["-c", script, repoRoot, relativePath, MaxUntrackedBytes.ToString(CultureInfo.InvariantCulture)]);
            var output = await CommandRunner.Run(cmd, seconds: 10, cancellation: cancellation).ConfigureAwait(false);
            using var doc = JsonDocument.Parse(output);
            var rootEl = doc.RootElement;
            byte[]? bytes = rootEl.TryGetProperty("b64", out var b64El) && b64El.ValueKind == JsonValueKind.String
                ? Convert.FromBase64String(b64El.GetString()!)
                : null;
            long? size = rootEl.TryGetProperty("size", out var szEl) && szEl.ValueKind == JsonValueKind.Number
                ? szEl.GetInt64()
                : null;
            return GitDiffParser.SynthesizeUntrackedDiff(relativePath, bytes, size, MaxUntrackedBytes);
        }
        catch
        {
            return GitDiffParser.SynthesizeUntrackedDiff(relativePath, null);
        }
    }

    private static async Task TrashUntrackedAsync(ExecutionLocation repoLocation, string relativePath, CancellationToken cancellation)
    {
        if (repoLocation.Kind == HostKind.Wsl)
        {
            const string wslTrashScript = """
                import datetime, os, shutil, sys, urllib.parse, uuid
                full = os.path.join(sys.argv[1], sys.argv[2])
                if not os.path.lexists(full):
                    raise SystemExit(0)
                xdg = os.environ.get('XDG_DATA_HOME') or os.path.expanduser('~/.local/share')
                trash_root = os.path.join(xdg, 'Trash')
                files_dir = os.path.join(trash_root, 'files')
                info_dir = os.path.join(trash_root, 'info')
                os.makedirs(files_dir, mode=0o700, exist_ok=True)
                os.makedirs(info_dir, mode=0o700, exist_ok=True)
                base = os.path.basename(full.rstrip('/')) or 'item'
                name = f"{base}-{uuid.uuid4().hex[:8]}"
                info_path = os.path.join(info_dir, name + '.trashinfo')
                now = datetime.datetime.now().strftime('%Y-%m-%dT%H:%M:%S')
                encoded = urllib.parse.quote(os.path.abspath(full), safe='/')
                with open(info_path, 'w', encoding='utf-8') as f:
                    f.write(f"[Trash Info]\nPath={encoded}\nDeletionDate={now}\n")
                shutil.move(full, os.path.join(files_dir, name))
                """;
            var cmd = BuildWslCommand(repoLocation.Distribution!, repoLocation.Directory, "python3",
                ["-c", wslTrashScript, repoLocation.Directory, relativePath]);
            await CommandRunner.Run(cmd, seconds: 15, cancellation: cancellation).ConfigureAwait(false);
            return;
        }

        var fullPath = Path.GetFullPath(Path.Combine(
            AppChannel.ExpandHome(repoLocation.Directory),
            relativePath.Replace('/', Path.DirectorySeparatorChar)));

        if (!File.Exists(fullPath) && !Directory.Exists(fullPath) && new FileInfo(fullPath).LinkTarget is null)
            return;

        if (OperatingSystem.IsWindows())
        {
            MoveToWindowsRecycleBin(fullPath);
            return;
        }

        MoveToXdgTrash(fullPath);
    }

    private static void MoveToWindowsRecycleBin(string fullPath)
    {
        // SHFileOperationW requires pFrom to be double-NUL terminated.
        var doubleNullPath = fullPath + "\0\0";
        const uint FO_DELETE = 0x0003;
        const ushort FOF_SILENT = 0x0004;
        const ushort FOF_NOCONFIRMATION = 0x0010;
        const ushort FOF_ALLOWUNDO = 0x0040;
        const ushort FOF_NOERRORUI = 0x0400;
        const ushort flags = FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_NOERRORUI | FOF_SILENT;

        var handle = GCHandle.Alloc(doubleNullPath.ToCharArray(), GCHandleType.Pinned);
        try
        {
            var ptr = handle.AddrOfPinnedObject();
            int rc;
            if (IntPtr.Size == 8)
            {
                var op = new SHFILEOPSTRUCTW64
                {
                    wFunc = FO_DELETE,
                    pFrom = ptr,
                    fFlags = flags
                };
                rc = SHFileOperationW64(ref op);
            }
            else
            {
                var op = new SHFILEOPSTRUCTW32
                {
                    wFunc = FO_DELETE,
                    pFrom = ptr,
                    fFlags = flags
                };
                rc = SHFileOperationW32(ref op);
            }

            if (rc != 0)
            {
                throw new IOException($"Failed to move '{fullPath}' to the Windows Recycle Bin (error 0x{rc:X}).");
            }
        }
        finally
        {
            handle.Free();
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SHFILEOPSTRUCTW64
    {
        public IntPtr hwnd;
        public uint wFunc;
        public IntPtr pFrom;
        public IntPtr pTo;
        public ushort fFlags;
        public int fAnyOperationsAborted;
        public IntPtr hNameMappings;
        public IntPtr lpszProgressTitle;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    private struct SHFILEOPSTRUCTW32
    {
        public IntPtr hwnd;
        public uint wFunc;
        public IntPtr pFrom;
        public IntPtr pTo;
        public ushort fFlags;
        public int fAnyOperationsAborted;
        public IntPtr hNameMappings;
        public IntPtr lpszProgressTitle;
    }

    [DllImport("shell32.dll", EntryPoint = "SHFileOperationW", CharSet = CharSet.Unicode)]
    private static extern int SHFileOperationW64(ref SHFILEOPSTRUCTW64 lpFileOp);

    [DllImport("shell32.dll", EntryPoint = "SHFileOperationW", CharSet = CharSet.Unicode)]
    private static extern int SHFileOperationW32(ref SHFILEOPSTRUCTW32 lpFileOp);

    private static void MoveToXdgTrash(string fullPath)
    {
        var xdgData = Environment.GetEnvironmentVariable("XDG_DATA_HOME");
        if (string.IsNullOrWhiteSpace(xdgData))
            xdgData = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".local", "share");

        var trashRoot = Path.Combine(xdgData, "Trash");
        var filesDir = Path.Combine(trashRoot, "files");
        var infoDir = Path.Combine(trashRoot, "info");
        Directory.CreateDirectory(filesDir);
        Directory.CreateDirectory(infoDir);

        var baseName = Path.GetFileName(Path.TrimEndingDirectorySeparator(fullPath));
        if (string.IsNullOrEmpty(baseName)) baseName = "item";

        var uniqueName = baseName;
        var counter = 1;
        while (File.Exists(Path.Combine(filesDir, uniqueName)) ||
               Directory.Exists(Path.Combine(filesDir, uniqueName)) ||
               File.Exists(Path.Combine(infoDir, uniqueName + ".trashinfo")))
        {
            uniqueName = $"{baseName}.{counter++}.{Guid.NewGuid().ToString("N")[..6]}";
        }

        var encodedPath = string.Join('/', fullPath.Split('/').Select(Uri.EscapeDataString));
        var deletionDate = DateTime.Now.ToString("yyyy-MM-dd'T'HH:mm:ss", CultureInfo.InvariantCulture);
        var trashInfoContent = $"[Trash Info]\nPath={encodedPath}\nDeletionDate={deletionDate}\n";
        var trashInfoPath = Path.Combine(infoDir, uniqueName + ".trashinfo");
        var trashDestPath = Path.Combine(filesDir, uniqueName);

        File.WriteAllText(trashInfoPath, trashInfoContent, Encoding.UTF8);
        try
        {
            if (Directory.Exists(fullPath) && new DirectoryInfo(fullPath).LinkTarget is null)
                Directory.Move(fullPath, trashDestPath);
            else
                File.Move(fullPath, trashDestPath);
        }
        catch (IOException)
        {
            // Cross-device rename fallback (EXDEV).
            if (Directory.Exists(fullPath) && new DirectoryInfo(fullPath).LinkTarget is null)
            {
                CopyDirectoryRecursive(fullPath, trashDestPath);
                Directory.Delete(fullPath, recursive: true);
            }
            else
            {
                File.Copy(fullPath, trashDestPath, overwrite: true);
                File.Delete(fullPath);
            }
        }
    }

    private static void CopyDirectoryRecursive(string sourceDir, string destDir)
    {
        Directory.CreateDirectory(destDir);
        foreach (var file in Directory.EnumerateFiles(sourceDir))
            File.Copy(file, Path.Combine(destDir, Path.GetFileName(file)), overwrite: true);
        foreach (var sub in Directory.EnumerateDirectories(sourceDir))
            CopyDirectoryRecursive(sub, Path.Combine(destDir, Path.GetFileName(sub)));
    }

    // -------------------------------------------------------------------------
    // Bounded Git Subprocess Execution (Local, WSL, SSH)
    // -------------------------------------------------------------------------

    private readonly record struct GitProcessOutput(int ExitCode, byte[] Data, byte[] Error, bool Truncated)
    {
        public string Text => Encoding.UTF8.GetString(Data);
        public string ErrorText => Encoding.UTF8.GetString(Error);
    }

    private static async Task<bool> ExistsInHeadAsync(
        ExecutionLocation repoLocation,
        string repoRoot,
        string path,
        CancellationToken cancellation)
    {
        var res = await RunGitAsync(
            repoLocation,
            repoRoot,
            ["cat-file", "-e", $"HEAD:{path}"],
            allowOptionalLocks: false,
            maxBytes: 1024,
            cancellation: cancellation).ConfigureAwait(false);
        return res.ExitCode == 0;
    }

    private static async Task<string> ResolveEmptyTreeHashAsync(
        ExecutionLocation repoLocation,
        string repoRoot,
        CancellationToken cancellation)
    {
        var res = await RunGitAsync(
            repoLocation,
            repoRoot,
            ["hash-object", "-t", "tree", "--stdin"],
            allowOptionalLocks: false,
            maxBytes: 256,
            stdin: [],
            cancellation: cancellation).ConfigureAwait(false);
        var trimmed = res.ExitCode == 0 ? res.Text.Trim() : "";
        return trimmed.Length >= 40 ? trimmed : EmptyTreeHash;
    }

    private static async Task<GitProcessOutput> RunGitCheckedAsync(
        ExecutionLocation location,
        string workingDirectory,
        IReadOnlyList<string> gitArguments,
        bool allowOptionalLocks,
        int maxBytes = 8 * 1024 * 1024,
        CancellationToken cancellation = default)
    {
        var result = await RunGitAsync(location, workingDirectory, gitArguments, allowOptionalLocks, maxBytes, cancellation: cancellation)
            .ConfigureAwait(false);
        if (!result.Truncated && result.ExitCode != 0)
        {
            var err = result.ErrorText.Trim();
            if (err.Length == 0) err = result.Text.Trim();
            throw new InvalidOperationException(err.Length > 0 ? err : $"git exited with code {result.ExitCode}.");
        }
        return result;
    }

    private static async Task<GitProcessOutput> RunGitAsync(
        ExecutionLocation location,
        string workingDirectory,
        IReadOnlyList<string> gitArguments,
        bool allowOptionalLocks,
        int maxBytes = 8 * 1024 * 1024,
        byte[]? stdin = null,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ConsoleCommand command;
        if (location.Kind == HostKind.Wsl)
        {
            var envArgs = new List<string> { "-u", "GIT_DIR", "-u", "GIT_WORK_TREE", "-u", "GIT_INDEX_FILE", "-u", "GIT_COMMON_DIR", "-u", "GIT_OBJECT_DIRECTORY", "-u", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "-u", "GIT_PREFIX", "GIT_TERMINAL_PROMPT=0" };
            if (!allowOptionalLocks)
                envArgs.Add("GIT_OPTIONAL_LOCKS=0");
            envArgs.Add("git");
            envArgs.Add("-C");
            envArgs.Add(workingDirectory);
            envArgs.AddRange(gitArguments);
            command = BuildWslCommand(location.Distribution!, "~", "/usr/bin/env", envArgs);
        }
        else
        {
            var expandedDir = AppChannel.ExpandHome(workingDirectory);
            var env = new Dictionary<string, string?>(StringComparer.Ordinal)
            {
                ["GIT_TERMINAL_PROMPT"] = "0"
            };
            foreach (var key in SanitizedGitVariables)
                env[key] = null;
            if (!allowOptionalLocks)
                env["GIT_OPTIONAL_LOCKS"] = "0";

            var gitExe = Executable.Find("git");
            command = new ConsoleCommand(gitExe, ["-C", expandedDir, .. gitArguments], expandedDir, env);
        }

        return await ExecuteBoundedProcessAsync(command, maxBytes, stdin, timeoutSeconds, cancellation).ConfigureAwait(false);
    }

    private static ConsoleCommand BuildWslCommand(
        string distribution,
        string directory,
        string executable,
        IReadOnlyList<string> arguments)
    {
        if (string.IsNullOrWhiteSpace(distribution) || distribution.StartsWith('-') || distribution.Contains('\0'))
            throw new InvalidOperationException("Select a WSL distribution.");
        return new ConsoleCommand(
            ExecutionLocation.WslExe,
            ["--distribution", distribution, "--cd", directory, "--exec", executable, .. arguments]);
    }

    private static async Task<GitProcessOutput> ExecuteBoundedProcessAsync(
        ConsoleCommand command,
        int maxStdoutBytes,
        byte[]? stdin,
        int timeoutSeconds,
        CancellationToken cancellation)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        timeout.CancelAfter(TimeSpan.FromSeconds(timeoutSeconds));
        var token = timeout.Token;

        var start = new ProcessStartInfo(command.Executable)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        if (!string.IsNullOrEmpty(command.Directory) && Directory.Exists(command.Directory))
            start.WorkingDirectory = command.Directory;
        if (command.Environment is not null)
        {
            foreach (var (k, v) in command.Environment)
            {
                if (v is null) start.Environment.Remove(k);
                else start.Environment[k] = v;
            }
        }
        foreach (var arg in command.Arguments)
            start.ArgumentList.Add(arg);

        using var process = Process.Start(start)
            ?? throw new InvalidOperationException($"Could not start '{command.Executable}'.");

        using var stdout = new MemoryStream();
        using var stderr = new MemoryStream();
        var truncated = false;

        var readOut = Task.Run(async () =>
        {
            var buf = new byte[65536];
            while (true)
            {
                var read = await process.StandardOutput.BaseStream.ReadAsync(buf, token).ConfigureAwait(false);
                if (read == 0) break;
                if (stdout.Length + read > maxStdoutBytes)
                {
                    var remaining = (int)Math.Max(0, maxStdoutBytes - stdout.Length);
                    if (remaining > 0)
                        stdout.Write(buf, 0, remaining);
                    truncated = true;
                    try { process.Kill(entireProcessTree: true); } catch { /* exited */ }
                    break;
                }
                stdout.Write(buf, 0, read);
            }
        }, token);

        var readErr = Task.Run(async () =>
        {
            var buf = new byte[16384];
            const int maxErr = 512 * 1024;
            while (true)
            {
                var read = await process.StandardError.BaseStream.ReadAsync(buf, token).ConfigureAwait(false);
                if (read == 0) break;
                var remaining = (int)Math.Max(0, maxErr - stderr.Length);
                if (remaining > 0)
                    stderr.Write(buf, 0, Math.Min(read, remaining));
            }
        }, token);

        try
        {
            await using (var stdinStream = process.StandardInput.BaseStream)
            {
                if (stdin is { Length: > 0 })
                    await stdinStream.WriteAsync(stdin, token).ConfigureAwait(false);
            }
            await process.WaitForExitAsync(token).ConfigureAwait(false);
            await Task.WhenAll(readOut, readErr).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (!cancellation.IsCancellationRequested)
        {
            throw new TimeoutException("Git command timed out.");
        }
        finally
        {
            if (!process.HasExited)
            {
                try { process.Kill(entireProcessTree: true); } catch { /* exited */ }
            }
        }

        var outBytes = stdout.ToArray();
        if (truncated && outBytes.Length > 0)
        {
            // Trim cleanly to the last newline boundary so multi-byte UTF-8 sequences are never cut mid-character.
            var lastNewline = Array.LastIndexOf(outBytes, (byte)'\n');
            if (lastNewline > 0)
                outBytes = outBytes[..(lastNewline + 1)];
        }

        return new GitProcessOutput(process.ExitCode, outBytes, stderr.ToArray(), truncated);
    }

    private static async Task<byte[]> RunSshRpcAsync(
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        string action,
        string repoRoot,
        string extra,
        byte[]? input,
        CancellationToken cancellation)
    {
        var connection = location.Connection(connections);
        const string remoteRpcPath = "$HOME/.local/share/termish/ssh-v1/rpc/git_diff.py";
        var remoteCommand =
            ExecutionLocation.RemotePathExport +
            $"if [ -f \"{remoteRpcPath}\" ]; then " +
            $"exec python3 \"{remoteRpcPath}\" {Posix.Command([action, repoRoot, extra])}; " +
            $"else exec {Posix.Command(["python3", "-c", InlineRemoteGitDiffPy, action, repoRoot, extra])}; fi";

        var sshCmd = new ConsoleCommand(ExecutionLocation.SshExe, [.. connection.Arguments(false), remoteCommand]);
        return await CommandRunner.Run(sshCmd, input, seconds: 30, cancellation: cancellation).ConfigureAwait(false);
    }

    private static string[] DeduplicatePaths(IEnumerable<string> paths)
    {
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var list = new List<string>();
        foreach (var p in paths)
        {
            var trimmed = p?.Trim();
            if (!string.IsNullOrEmpty(trimmed) && seen.Add(trimmed))
                list.Add(trimmed);
        }
        return [.. list];
    }

    private static string NormalizePosixPath(string path)
    {
        var parts = new List<string>();
        var rooted = path.StartsWith('/');
        foreach (var segment in path.Split('/', StringSplitOptions.RemoveEmptyEntries))
        {
            if (segment == ".") continue;
            if (segment == "..")
            {
                if (parts.Count > 0) parts.RemoveAt(parts.Count - 1);
            }
            else
            {
                parts.Add(segment);
            }
        }
        var joined = string.Join('/', parts);
        return rooted ? "/" + joined : joined;
    }

    private static readonly JsonSerializerOptions RpcJsonOptions = new(JsonSerializerDefaults.Web);

    private sealed record RemoteUnstageRequest(
        [property: JsonPropertyName("paths")] IReadOnlyList<string> Paths,
        [property: JsonPropertyName("hasHead")] bool HasHead);

    private sealed record RemoteDiscardRequest(
        [property: JsonPropertyName("path")] string Path,
        [property: JsonPropertyName("oldPath")] string OldPath,
        [property: JsonPropertyName("status")] string Status,
        [property: JsonPropertyName("scope")] string Scope,
        [property: JsonPropertyName("hasHead")] string HasHead);

    private sealed record RemoteSnapshotRequest(
        [property: JsonPropertyName("directories")] IReadOnlyList<string> Directories,
        [property: JsonPropertyName("panes")] IReadOnlyList<string> Panes,
        [property: JsonPropertyName("preferredRoot")] string PreferredRoot,
        [property: JsonPropertyName("scope")] string Scope,
        [property: JsonPropertyName("maxDiffBytes")] int MaxDiffBytes,
        [property: JsonPropertyName("maxUntrackedBytes")] int MaxUntrackedBytes);

    private sealed record RemoteRepoPayload(
        [property: JsonPropertyName("root")] string Root,
        [property: JsonPropertyName("gitDir")] string GitDir,
        [property: JsonPropertyName("name")] string Name);

    private sealed record RemoteUntrackedPayload(
        [property: JsonPropertyName("path")] string Path,
        [property: JsonPropertyName("base64")] string? Base64,
        [property: JsonPropertyName("size")] long? Size);

    private sealed record RemoteSnapshotResponse(
        [property: JsonPropertyName("searched")] IReadOnlyList<string>? Searched,
        [property: JsonPropertyName("repositories")] IReadOnlyList<RemoteRepoPayload>? Repositories,
        [property: JsonPropertyName("activeRoot")] string? ActiveRoot,
        [property: JsonPropertyName("activeGitDir")] string? ActiveGitDir,
        [property: JsonPropertyName("branch")] string? Branch,
        [property: JsonPropertyName("headShort")] string? HeadShort,
        [property: JsonPropertyName("hasHead")] bool HasHead,
        [property: JsonPropertyName("ahead")] int Ahead,
        [property: JsonPropertyName("behind")] int Behind,
        [property: JsonPropertyName("statusBase64")] string? StatusBase64,
        [property: JsonPropertyName("diff")] string? Diff,
        [property: JsonPropertyName("truncated")] bool Truncated,
        [property: JsonPropertyName("untracked")] IReadOnlyList<RemoteUntrackedPayload>? Untracked);

    // Inline fallback replica of scripts/remote-session/rpc/git_diff.py used when ~/.local/share/termish/ssh-v1 is not yet prepared.
    private const string InlineRemoteGitDiffPy = """
        import base64, json, os, shutil, subprocess, sys, threading, uuid

        action, repo_root, extra = sys.argv[1:]
        base_env = {k: v for k, v in os.environ.items() if k not in (
            'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR',
            'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_PREFIX'
        )}
        base_env['GIT_TERMINAL_PROMPT'] = '0'

        def run_git(cwd, args, optional_locks=False, max_bytes=None):
            env = dict(base_env)
            if not optional_locks:
                env['GIT_OPTIONAL_LOCKS'] = '0'
            proc = subprocess.Popen(['git', '-C', cwd] + args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
            err_chunks = []
            def drain_stderr():
                try:
                    while True:
                        c = proc.stderr.read(65536)
                        if not c: break
                        if sum(len(x) for x in err_chunks) < 2 * 1024 * 1024: err_chunks.append(c)
                except Exception: pass
            stderr_thread = threading.Thread(target=drain_stderr, daemon=True)
            stderr_thread.start()
            chunks = []; total = 0; truncated = False
            try:
                while True:
                    chunk = proc.stdout.read(65536)
                    if not chunk: break
                    if max_bytes is not None and total + len(chunk) > max_bytes:
                        rem = max_bytes - total
                        if rem > 0: chunks.append(chunk[:rem])
                        truncated = True
                        proc.terminate()
                        break
                    chunks.append(chunk); total += len(chunk)
            finally:
                try: proc.stdout.close()
                except Exception: pass
            proc.wait()
            stderr_thread.join(timeout=2.0)
            return proc.returncode, b''.join(chunks), b''.join(err_chunks), truncated

        try:
            if action == 'stage':
                code, _, err, _ = run_git(repo_root, ['add', '--', extra], optional_locks=True)
                if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git add failed')
            elif action == 'unstage':
                raw_in = sys.stdin.buffer.read()
                if raw_in:
                    req = json.loads(raw_in.decode('utf-8'))
                    has_head = bool(req.get('hasHead'))
                    paths = [p for p in req.get('paths', []) if p]
                else:
                    hh, path = extra.split('\n', 1)
                    has_head = hh == '1'; paths = [path]
                args = (['reset', '-q', 'HEAD', '--'] if has_head else ['rm', '-q', '--cached', '--']) + paths
                code, _, err, _ = run_git(repo_root, args, optional_locks=True)
                if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git unstage failed')
            elif action == 'discard':
                req = json.loads(sys.stdin.buffer.read().decode('utf-8'))
                path = req['path']; old_path = req.get('oldPath') or ''; status = req['status']; scope = req['scope']; has_head = req['hasHead'] == '1'
                full = os.path.join(repo_root, path)
                def move_trash():
                    if os.path.lexists(full):
                        trash = os.path.expanduser('~/.local/share/Trash/files')
                        os.makedirs(trash, mode=0o700, exist_ok=True)
                        shutil.move(full, os.path.join(trash, os.path.basename(full) + '-' + uuid.uuid4().hex))
                if status == 'untracked':
                    move_trash()
                elif scope == 'staged':
                    paths = [path] + ([old_path] if old_path and old_path != path else [])
                    args = (['reset', '-q', 'HEAD', '--'] if has_head else ['rm', '-q', '--cached', '--']) + paths
                    code, _, err, _ = run_git(repo_root, args, optional_locks=True)
                    if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git unstage failed')
                elif scope == 'unstaged':
                    code, _, err, _ = run_git(repo_root, ['checkout', '--', path], optional_locks=True)
                    if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git checkout failed')
                else:
                    if old_path and old_path != path:
                        paths = [path, old_path]
                        args = (['reset', '-q', 'HEAD', '--'] if has_head else ['rm', '-q', '--cached', '--']) + paths
                        run_git(repo_root, args, optional_locks=True)
                        if has_head and run_git(repo_root, ['cat-file', '-e', 'HEAD:' + old_path])[0] == 0:
                            code, _, err, _ = run_git(repo_root, ['checkout', 'HEAD', '--', old_path], optional_locks=True)
                            if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git checkout failed')
                        if has_head and run_git(repo_root, ['cat-file', '-e', 'HEAD:' + path])[0] == 0:
                            code, _, err, _ = run_git(repo_root, ['checkout', 'HEAD', '--', path], optional_locks=True)
                            if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git checkout failed')
                        else:
                            move_trash()
                    else:
                        if has_head and run_git(repo_root, ['cat-file', '-e', 'HEAD:' + path])[0] == 0:
                            code, _, err, _ = run_git(repo_root, ['checkout', 'HEAD', '--', path], optional_locks=True)
                            if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git checkout failed')
                        else:
                            args = ['reset', '-q', 'HEAD', '--', path] if has_head else ['rm', '-q', '--cached', '--', path]
                            run_git(repo_root, args, optional_locks=True)
                            move_trash()
            elif action == 'snapshot':
                req = json.loads(sys.stdin.buffer.read().decode('utf-8'))
                dirs = []
                for pane in req.get('panes', []):
                    res = subprocess.run(['tmux', '-L', 'termish', 'display-message', '-p', '-t', 'termish-' + pane, '#{pane_current_path}'], capture_output=True, text=True)
                    value = res.stdout.strip() if res.returncode == 0 else ''
                    if value and value not in dirs: dirs.append(value)
                for d in req.get('directories', []):
                    expanded = os.path.abspath(os.path.expanduser(d))
                    if expanded not in dirs: dirs.append(expanded)
                repos = []; seen = set()
                for d in dirs:
                    if not os.path.isdir(d): continue
                    code, out, _, _ = run_git(d, ['rev-parse', '--show-toplevel', '--git-dir'])
                    if code != 0: continue
                    lines = [l for l in out.decode('utf-8', 'replace').splitlines() if l]
                    if len(lines) < 2: continue
                    root = lines[0]
                    gdir = lines[1] if os.path.isabs(lines[1]) else os.path.normpath(os.path.join(d, lines[1]))
                    if root in seen: continue
                    seen.add(root)
                    repos.append({'root': root, 'gitDir': gdir, 'name': os.path.basename(root) or root})
                pref = req.get('preferredRoot', '')
                active = next((r for r in repos if r['root'] == pref), repos[0] if repos else None)
                if not active:
                    print(json.dumps({
                        'searched': dirs, 'repositories': [], 'activeRoot': None, 'activeGitDir': None,
                        'branch': '', 'headShort': None, 'hasHead': False, 'ahead': 0, 'behind': 0,
                        'statusBase64': '', 'diff': '', 'truncated': False, 'untracked': []
                    }))
                    sys.exit(0)
                root = active['root']
                scope = req.get('scope', 'all')
                max_diff = int(req.get('maxDiffBytes', 4 * 1024 * 1024))
                max_untracked = int(req.get('maxUntrackedBytes', 512 * 1024))
                hc, hout, _, _ = run_git(root, ['rev-parse', '--verify', '--quiet', '--short', 'HEAD^{commit}'])
                head_short = hout.decode('utf-8', 'replace').strip() if hc == 0 else ''
                has_head = bool(head_short)
                bc, bout, _, _ = run_git(root, ['symbolic-ref', '--quiet', '--short', 'HEAD'])
                branch = bout.decode('utf-8', 'replace').strip() if bc == 0 else ''
                if not branch:
                    branch = ('HEAD @ ' + head_short) if has_head else 'HEAD'
                ahead = 0; behind = 0
                if has_head:
                    ac, aout, _, _ = run_git(root, ['rev-list', '--left-right', '--count', '@{upstream}...HEAD'])
                    if ac == 0:
                        parts = aout.decode('utf-8', 'replace').strip().split()
                        if len(parts) == 2: behind, ahead = int(parts[0]), int(parts[1])
                sc, sout, serr, _ = run_git(root, ['status', '--porcelain=v1', '-z', '-uall'])
                if sc != 0: raise RuntimeError(serr.decode('utf-8', 'replace').strip() or 'git status failed')
                diff_args = ['-c', 'core.quotepath=false', 'diff', '--no-ext-diff', '--no-color', '-M']
                run_diff = True
                if scope == 'staged': diff_args.append('--cached')
                elif scope == 'all':
                    if has_head: diff_args.append('HEAD')
                    else:
                        ec, eout, _, _ = run_git(root, ['hash-object', '-t', 'tree', '/dev/null'])
                        et = eout.decode('utf-8', 'replace').strip() if ec == 0 else '4b825dc642cb6eb9a060e54bf8d69288fbee4904'
                        diff_args.append(et)
                diff_text = ''; truncated = False
                if run_diff:
                    dc, dout, derr, truncated = run_git(root, diff_args, max_bytes=max_diff)
                    if dc != 0 and not truncated: raise RuntimeError(derr.decode('utf-8', 'replace').strip() or 'git diff failed')
                    diff_text = dout.decode('utf-8', 'replace')
                untracked = []
                if scope in ('all', 'unstaged'):
                    raw_parts = sout.split(b'\x00')
                    idx = 0
                    while idx < len(raw_parts):
                        item = raw_parts[idx]; idx += 1
                        if len(item) < 4: continue
                        code_pair = item[:2].decode('ascii', 'replace')
                        if code_pair[0] in ('R', 'C') or code_pair[1] in ('R', 'C'): idx += 1
                        if code_pair == '??':
                            rel = item[3:].decode('utf-8', 'replace')
                            full = os.path.join(root, rel)
                            try:
                                st = os.lstat(full)
                                if os.path.islink(full):
                                    target = os.readlink(full).encode('utf-8')
                                    untracked.append({'path': rel, 'base64': base64.b64encode(target).decode('ascii'), 'size': len(target)})
                                elif st.st_size > max_untracked:
                                    untracked.append({'path': rel, 'base64': None, 'size': st.st_size})
                                else:
                                    with open(full, 'rb') as f: blob = f.read(max_untracked + 1)
                                    if len(blob) > max_untracked:
                                        untracked.append({'path': rel, 'base64': None, 'size': len(blob)})
                                    else:
                                        untracked.append({'path': rel, 'base64': base64.b64encode(blob).decode('ascii'), 'size': len(blob)})
                            except OSError:
                                untracked.append({'path': rel, 'base64': None, 'size': None})
                print(json.dumps({
                    'searched': dirs, 'repositories': repos, 'activeRoot': root, 'activeGitDir': active['gitDir'],
                    'branch': branch, 'headShort': head_short or None, 'hasHead': has_head, 'ahead': ahead, 'behind': behind,
                    'statusBase64': base64.b64encode(sout).decode('ascii'), 'diff': diff_text, 'truncated': truncated,
                    'untracked': untracked
                }))
        except Exception as error:
            print(str(error), file=sys.stderr)
            sys.exit(1)
        """;
}
