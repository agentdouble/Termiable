using System.IO;
using Termiable.Core.Execution;
using Termiable.Core.Identity;

namespace Termiable.Core.GitDiff;

/// <summary>
/// Watches a local repository working tree and <c>.git</c> metadata (<c>HEAD</c>, <c>index</c>, <c>refs</c>)
/// via debounced <see cref="FileSystemWatcher"/> (filtering out <c>.git/objects</c> and <c>.git/logs</c> noise),
/// paired with a visibility/occlusion-aware background polling timer that suspends when minimized or hidden.
/// </summary>
public sealed class GitDiffWatcher : IDisposable
{
    public static readonly TimeSpan LocalWatchedPollingInterval = TimeSpan.FromSeconds(20);
    public static readonly TimeSpan LocalFallbackPollingInterval = TimeSpan.FromSeconds(2);
    public static readonly TimeSpan RemotePollingInterval = TimeSpan.FromSeconds(3.5);
    public static readonly TimeSpan DefaultDebounceDelay = TimeSpan.FromMilliseconds(140);

    private readonly Lock sync = new();
    private readonly TimeSpan debounceDelay;
    private readonly List<FileSystemWatcher> watchers = [];
    private string[] watchedRoots = [];
    private HostKind watchedHostKind = HostKind.Local;
    private bool isMonitoring;
    private bool isVisible = true;
    private bool disposed;
    private Timer? debounceTimer;
    private Timer? pollTimer;
    private TimeSpan? activePollInterval;

    public event Action? Changed;

    public GitDiffWatcher(TimeSpan? debounceDelay = null)
    {
        this.debounceDelay = debounceDelay ?? DefaultDebounceDelay;
    }

    public bool IsWatchingFileSystem
    {
        get
        {
            lock (sync)
            {
                return watchers.Count > 0;
            }
        }
    }

    public bool IsVisible
    {
        get
        {
            lock (sync)
            {
                return isVisible;
            }
        }
    }

    public bool IsPollingActive
    {
        get
        {
            lock (sync)
            {
                return pollTimer is not null;
            }
        }
    }

    public TimeSpan EffectivePollingInterval
    {
        get
        {
            lock (sync)
            {
                return ComputePollingIntervalLocked();
            }
        }
    }

    /// <summary>
    /// Updates window/tab visibility. When <paramref name="visible"/> is <c>false</c> (minimized, hidden, or occluded),
    /// periodic polling is suspended immediately. Restoring visibility restarts polling and triggers an immediate refresh.
    /// </summary>
    public void SetVisible(bool visible)
    {
        var fireImmediateRefresh = false;
        lock (sync)
        {
            if (disposed || isVisible == visible)
                return;

            isVisible = visible;
            if (visible)
            {
                UpdatePollingTimerLocked();
                if (isMonitoring)
                    fireImmediateRefresh = true;
            }
            else
            {
                StopPollingTimerLocked();
                StopDebounceTimerLocked();
            }
        }

        if (fireImmediateRefresh)
            Changed?.Invoke();
    }

    /// <summary>
    /// Configures watching for a repository root and optional separate <c>.git</c> directory (e.g. linked worktrees).
    /// On WSL or SSH, skips local <see cref="FileSystemWatcher"/> and relies on visibility-aware polling.
    /// </summary>
    public void Watch(string? repositoryRoot, string? gitDir = null, HostKind hostKind = HostKind.Local)
    {
        List<string> candidates = [];
        if (!string.IsNullOrWhiteSpace(repositoryRoot))
            candidates.Add(repositoryRoot);
        if (!string.IsNullOrWhiteSpace(gitDir))
            candidates.Add(gitDir);
        Watch(candidates, hostKind);
    }

    public void Watch(IEnumerable<string> paths, HostKind hostKind = HostKind.Local)
    {
        var canonical = hostKind == HostKind.Local ? CanonicalWatchRoots(paths) : [];

        lock (sync)
        {
            if (disposed) return;

            var sameHost = watchedHostKind == hostKind;
            var sameRoots = watchedRoots.SequenceEqual(canonical, PathComparer);
            if (isMonitoring && sameHost && sameRoots)
            {
                UpdatePollingTimerLocked();
                return;
            }

            ClearFileWatchersLocked();
            watchedHostKind = hostKind;
            watchedRoots = canonical;
            isMonitoring = hostKind != HostKind.Local || canonical.Length > 0;

            if (hostKind == HostKind.Local)
            {
                foreach (var root in canonical)
                {
                    TryCreateFileWatcherLocked(root);
                }
            }

            UpdatePollingTimerLocked();
        }
    }

    public void Stop()
    {
        lock (sync)
        {
            isMonitoring = false;
            watchedRoots = [];
            ClearFileWatchersLocked();
            StopDebounceTimerLocked();
            StopPollingTimerLocked();
        }
    }

    /// <summary>
    /// Deduplicates and removes child directories already covered by a watched parent directory
    /// (such as <c>.git</c> inside <c>repoRoot</c>), while preserving external worktree <c>.git/worktrees/*</c> paths.
    /// </summary>
    public static string[] CanonicalWatchRoots(IEnumerable<string> rawPaths)
    {
        var resolved = new List<string>();
        foreach (var raw in rawPaths)
        {
            if (string.IsNullOrWhiteSpace(raw)) continue;
            string full;
            try
            {
                full = Path.TrimEndingDirectorySeparator(Path.GetFullPath(AppChannel.ExpandHome(raw)));
                if (full.Length == 0 && !OperatingSystem.IsWindows())
                    full = "/";
            }
            catch
            {
                continue;
            }

            if (!Directory.Exists(full)) continue;
            if (!resolved.Contains(full, PathComparer))
                resolved.Add(full);
        }

        resolved.Sort((a, b) => a.Length.CompareTo(b.Length));
        var minimal = new List<string>();
        foreach (var candidate in resolved)
        {
            var covered = minimal.Any(parent => IsSameOrChildPath(candidate, parent));
            if (!covered)
                minimal.Add(candidate);
        }
        return [.. minimal];
    }

    /// <summary>
    /// Filters out noisy internal Git object/reflog writes, transient index lock files, and OS metadata files
    /// while letting <c>.git/HEAD</c>, <c>.git/index</c>, <c>.git/MERGE_HEAD</c>, <c>.git/refs/**</c>, and worktree files through.
    /// </summary>
    public static bool ShouldIgnorePath(string? path)
    {
        if (string.IsNullOrEmpty(path)) return false;

        var normalized = path.Replace('\\', '/');
        if (normalized.EndsWith("/.DS_Store", StringComparison.OrdinalIgnoreCase) ||
            string.Equals(normalized, ".DS_Store", StringComparison.OrdinalIgnoreCase) ||
            normalized.EndsWith("/Thumbs.db", StringComparison.OrdinalIgnoreCase) ||
            string.Equals(normalized, "Thumbs.db", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        var comparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        if (normalized.Contains("/.git/objects/", comparison) ||
            normalized.EndsWith("/.git/objects", comparison) ||
            normalized.Contains("/.git/logs/", comparison) ||
            normalized.EndsWith("/.git/logs", comparison) ||
            normalized.Contains("/objects/pack/", comparison) ||
            normalized.Contains("/logs/refs/", comparison) ||
            normalized.EndsWith("/logs/HEAD", comparison))
        {
            return true;
        }

        if (normalized.EndsWith(".lock", StringComparison.OrdinalIgnoreCase) &&
            (normalized.Contains("/.git/", comparison) ||
             normalized.Contains("/worktrees/", comparison) ||
             normalized.EndsWith("/index.lock", comparison)))
        {
            return true;
        }

        return false;
    }

    private void TryCreateFileWatcherLocked(string directory)
    {
        try
        {
            var fsw = new FileSystemWatcher(directory)
            {
                IncludeSubdirectories = true,
                InternalBufferSize = 64 * 1024,
                NotifyFilter = NotifyFilters.FileName |
                               NotifyFilters.DirectoryName |
                               NotifyFilters.LastWrite |
                               NotifyFilters.Size |
                               NotifyFilters.Attributes
            };

            fsw.Changed += OnFileSystemEvent;
            fsw.Created += OnFileSystemEvent;
            fsw.Deleted += OnFileSystemEvent;
            fsw.Renamed += OnFileSystemRenamed;
            fsw.Error += OnFileSystemError;
            fsw.EnableRaisingEvents = true;
            watchers.Add(fsw);
        }
        catch
        {
            // Fall back smoothly to local fallback polling if OS watcher handle limit is reached.
        }
    }

    private void OnFileSystemEvent(object sender, FileSystemEventArgs e)
    {
        if (ShouldIgnorePath(e.FullPath)) return;
        ScheduleDebouncedChange();
    }

    private void OnFileSystemRenamed(object sender, RenamedEventArgs e)
    {
        if (ShouldIgnorePath(e.FullPath) && ShouldIgnorePath(e.OldFullPath)) return;
        ScheduleDebouncedChange();
    }

    private void OnFileSystemError(object sender, ErrorEventArgs e)
    {
        // Buffer overflow: coalesce into a single debounced refresh so no changes are missed.
        ScheduleDebouncedChange();
    }

    private void ScheduleDebouncedChange()
    {
        lock (sync)
        {
            if (disposed || !isVisible || !isMonitoring)
                return;

            if (debounceTimer is null)
                debounceTimer = new Timer(OnDebounceElapsed, null, debounceDelay, Timeout.InfiniteTimeSpan);
            else
                debounceTimer.Change(debounceDelay, Timeout.InfiniteTimeSpan);
        }
    }

    private void OnDebounceElapsed(object? state)
    {
        lock (sync)
        {
            if (disposed || !isVisible || !isMonitoring)
                return;
        }
        Changed?.Invoke();
    }

    private void OnPollElapsed(object? state)
    {
        lock (sync)
        {
            if (disposed || !isVisible || !isMonitoring)
                return;
        }
        Changed?.Invoke();
    }

    private TimeSpan ComputePollingIntervalLocked()
    {
        if (watchedHostKind == HostKind.Ssh)
            return RemotePollingInterval;
        return watchers.Count > 0 ? LocalWatchedPollingInterval : LocalFallbackPollingInterval;
    }

    private void UpdatePollingTimerLocked()
    {
        if (!isMonitoring || !isVisible || disposed)
        {
            StopPollingTimerLocked();
            return;
        }

        var target = ComputePollingIntervalLocked();
        if (pollTimer is not null && activePollInterval == target)
            return;

        StopPollingTimerLocked();
        activePollInterval = target;
        pollTimer = new Timer(OnPollElapsed, null, target, target);
    }

    private void StopPollingTimerLocked()
    {
        pollTimer?.Dispose();
        pollTimer = null;
        activePollInterval = null;
    }

    private void StopDebounceTimerLocked()
    {
        debounceTimer?.Dispose();
        debounceTimer = null;
    }

    private void ClearFileWatchersLocked()
    {
        foreach (var fsw in watchers)
        {
            try
            {
                fsw.EnableRaisingEvents = false;
                fsw.Changed -= OnFileSystemEvent;
                fsw.Created -= OnFileSystemEvent;
                fsw.Deleted -= OnFileSystemEvent;
                fsw.Renamed -= OnFileSystemRenamed;
                fsw.Error -= OnFileSystemError;
                fsw.Dispose();
            }
            catch
            {
                // Ignore teardown race.
            }
        }
        watchers.Clear();
    }

    private static StringComparer PathComparer =>
        OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;

    private static bool IsSameOrChildPath(string candidate, string parent)
    {
        var comparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        if (string.Equals(candidate, parent, comparison))
            return true;
        var sep = Path.DirectorySeparatorChar;
        var prefix = parent.EndsWith(sep) ? parent : parent + sep;
        return candidate.StartsWith(prefix, comparison);
    }

    public void Dispose()
    {
        lock (sync)
        {
            if (disposed) return;
            disposed = true;
            isMonitoring = false;
            watchedRoots = [];
            ClearFileWatchersLocked();
            StopDebounceTimerLocked();
            StopPollingTimerLocked();
        }
    }
}
