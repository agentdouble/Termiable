using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Termiable.Core.Identity;

namespace Termiable.Core.Kanban;

public sealed record KanbanLoadSnapshot(
    KanbanBoardDocument Document,
    byte[]? RawBytes,
    string Fingerprint);

public sealed record KanbanMutationResult<T>(
    T Value,
    KanbanBoardDocument Document,
    byte[] RawBytes,
    string Fingerprint);

internal static class PosixFlock
{
    private const int LOCK_SH = 0x01;
    private const int LOCK_EX = 0x02;
    private const int LOCK_NB = 0x04;
    private const int LOCK_UN = 0x08;
    private const int EINTR = 4;

    private static int EWouldBlock => OperatingSystem.IsMacOS() ? 35 : 11;

    [DllImport("libc", EntryPoint = "flock", SetLastError = true)]
    private static extern int Flock(int fd, int operation);

    public static void AcquireExclusive(SafeHandle handle)
    {
        if (OperatingSystem.IsWindows())
            return;

        var fd = (int)handle.DangerousGetHandle();
        while (Flock(fd, LOCK_EX) != 0)
        {
            var errno = Marshal.GetLastPInvokeError();
            if (errno == EINTR)
                continue;
            throw new IOException($"flock(LOCK_EX) failed with errno {errno}.");
        }
    }

    public static bool TryAcquireExclusiveNonBlocking(SafeHandle handle)
    {
        if (OperatingSystem.IsWindows())
            return true;

        var fd = (int)handle.DangerousGetHandle();
        while (Flock(fd, LOCK_EX | LOCK_NB) != 0)
        {
            var errno = Marshal.GetLastPInvokeError();
            if (errno == EINTR)
                continue;
            if (errno == EWouldBlock)
                return false;
            throw new IOException($"flock(LOCK_EX|LOCK_NB) failed with errno {errno}.");
        }
        return true;
    }

    public static void Release(SafeHandle handle)
    {
        if (OperatingSystem.IsWindows())
            return;
        try
        {
            var fd = (int)handle.DangerousGetHandle();
            _ = Flock(fd, LOCK_UN);
        }
        catch
        {
            // Ignore unlock errors on disposal.
        }
    }

    public static bool IsExclusiveLockHeld(string lockFilePath)
    {
        if (string.IsNullOrWhiteSpace(lockFilePath) || !File.Exists(lockFilePath))
            return false;

        if (OperatingSystem.IsWindows())
        {
            try
            {
                using var probe = new FileStream(lockFilePath, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
                return false;
            }
            catch (IOException)
            {
                return true;
            }
            catch
            {
                return false;
            }
        }

        try
        {
            using var stream = new FileStream(lockFilePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            var fd = (int)stream.SafeFileHandle.DangerousGetHandle();
            while (Flock(fd, LOCK_SH | LOCK_NB) != 0)
            {
                var errno = Marshal.GetLastPInvokeError();
                if (errno == EINTR)
                    continue;
                return errno == EWouldBlock;
            }
            _ = Flock(fd, LOCK_UN);
            return false;
        }
        catch
        {
            return false;
        }
    }
}

public static class KanbanBoardMutations
{
    public static KanbanTicket? ApplyUpdate(
        KanbanBoardDocument doc,
        Guid id,
        KanbanTicketDraft draft,
        DateTimeOffset? timestamp = null)
    {
        var index = doc.Tickets.FindIndex(t => t.Id == id);
        if (index < 0)
            return null;

        var now = timestamp ?? DateTimeOffset.UtcNow;
        var existing = doc.Tickets[index];
        var ticket = existing.Clone();
        var effectiveDraft = PrepareDraftForExisting(existing, draft);

        var (title, description) = KanbanTicket.SplitRequest(effectiveDraft.Request);
        if (title.Length > 0)
        {
            ticket.Title = title;
            ticket.Description = description;
        }

        bool ShouldApply(string field) =>
            effectiveDraft.ChangedFields is null || effectiveDraft.ChangedFields.Contains(field);

        if (ShouldApply("status"))
            ticket.Status = effectiveDraft.Status;

        if (ShouldApply("project"))
        {
            ticket.ProjectId = effectiveDraft.ProjectId;
            ticket.ProjectName = KanbanTicket.CleanedOptional(effectiveDraft.ProjectName);
            ticket.ProjectPath = KanbanTicket.CleanedOptional(effectiveDraft.ProjectPath);
        }

        if (ShouldApply("progress"))
            ticket.Progress = KanbanTicket.CleanedOptional(effectiveDraft.Progress);

        if (ShouldApply("pr_url"))
        {
            if (effectiveDraft.PrUrls is not null)
            {
                var primary = KanbanTicket.CleanedOptional(effectiveDraft.PrUrl);
                var normalized = KanbanTicket.NormalizedUrls(effectiveDraft.PrUrls, primary);
                ticket.PrUrl = primary ?? normalized.FirstOrDefault();
                ticket.PrUrls = normalized;
            }
            else
            {
                var prevPrimary = ticket.PrUrl ?? ticket.PrUrls.FirstOrDefault();
                var cleanedPr = KanbanTicket.CleanedOptional(effectiveDraft.PrUrl);
                var remaining = ticket.PrUrls.Where(u => !string.Equals(u, prevPrimary, StringComparison.Ordinal)).ToList();
                if (cleanedPr is not null)
                    remaining = KanbanTicket.NormalizedUrls(remaining, cleanedPr);
                else
                    remaining = KanbanTicket.NormalizedUrls(remaining, null);
                ticket.PrUrl = cleanedPr ?? remaining.FirstOrDefault();
                ticket.PrUrls = remaining;
            }
        }

        if (ShouldApply("branch"))
            ticket.Branch = KanbanTicket.CleanedOptional(effectiveDraft.Branch);

        if (KanbanTicket.CleanedOptional(effectiveDraft.JobId) is { } draftJobId)
            ticket.JobId = draftJobId;
        else if (effectiveDraft.ChangedFields?.Contains("job_id") == true)
            ticket.JobId = null;

        if (ShouldApply("paused"))
            ticket.Paused = effectiveDraft.Paused;

        if (effectiveDraft.ResumeRequested.HasValue && ShouldApply("resume_requested"))
            ticket.ResumeRequested = effectiveDraft.ResumeRequested.Value;

        if (ShouldApply("needs_attention"))
            ticket.NeedsAttention = effectiveDraft.NeedsAttention;

        if (ShouldApply("error"))
            ticket.Error = KanbanTicket.CleanedOptional(effectiveDraft.Error);

        if (effectiveDraft.AddedReply is { } addedReply && !string.IsNullOrWhiteSpace(addedReply.Text))
        {
            ticket.Replies.Add(addedReply.Clone());
            if (!string.IsNullOrWhiteSpace(ticket.JobId) &&
                ticket.Status is not (KanbanStatus.Done or KanbanStatus.Rejected))
            {
                ticket.ReviewFeedback = KanbanTicket.MergedFeedback(ticket.ReviewFeedback, addedReply.Text);
            }
        }
        else if (effectiveDraft.ReviewFeedback is not null || effectiveDraft.ChangedFields?.Contains("review_feedback") == true)
        {
            ticket.ReviewFeedback = KanbanTicket.CleanedOptional(effectiveDraft.ReviewFeedback);
        }

        ticket.UpdatedAt = now;
        doc.Tickets[index] = ticket;
        return ticket;
    }

    /// <summary>
    /// Applies automatic state transition rules when a user appends a reply / requests revision on a
    /// linked SoftwareFactory job in <c>review</c> or <c>needs_attention</c>: automatically moves back
    /// to <c>in_progress</c> and clears <c>needs_attention</c> and <c>error</c>.
    /// </summary>
    public static KanbanTicketDraft PrepareDraftForExisting(KanbanTicket existing, KanbanTicketDraft draft)
    {
        if (draft.AddedReply is null || string.IsNullOrWhiteSpace(draft.AddedReply.Text))
            return draft;

        var hasJob = !string.IsNullOrWhiteSpace(existing.JobId) || !string.IsNullOrWhiteSpace(draft.JobId);
        if (!hasJob)
            return draft;

        var userChoseDifferentStatus = draft.Status != existing.Status &&
            (draft.ChangedFields is null || draft.ChangedFields.Contains("status"));
        var isTerminalOrMergeChoice = userChoseDifferentStatus &&
            draft.Status is KanbanStatus.Done or KanbanStatus.Rejected or KanbanStatus.Merge;

        var shouldAutoResumeInProgress = !isTerminalOrMergeChoice &&
            (existing.Status == KanbanStatus.Review || existing.HasAttentionState);
        if (!shouldAutoResumeInProgress)
            return draft;

        var isRevisionRequest = existing.Status == KanbanStatus.Review && !existing.HasAttentionState;
        var nextProgress = !string.IsNullOrWhiteSpace(draft.Progress) &&
                           !string.Equals(draft.Progress, existing.Progress, StringComparison.Ordinal)
            ? draft.Progress
            : (isRevisionRequest ? "Revision requested…" : "Reply sent…");

        HashSet<string>? nextChanged = null;
        if (draft.ChangedFields is not null)
        {
            nextChanged = new HashSet<string>(draft.ChangedFields, StringComparer.Ordinal)
            {
                "status",
                "progress",
                "needs_attention",
                "error"
            };
        }

        return new KanbanTicketDraft
        {
            Request = string.IsNullOrWhiteSpace(draft.Request) ? existing.RequestText : draft.Request,
            Status = KanbanStatus.InProgress,
            ProjectId = draft.ProjectId,
            ProjectName = draft.ProjectName,
            ProjectPath = draft.ProjectPath,
            Progress = nextProgress,
            PrUrl = draft.PrUrl,
            PrUrls = draft.PrUrls,
            Branch = draft.Branch,
            JobId = draft.JobId ?? existing.JobId,
            Paused = draft.Paused,
            ResumeRequested = draft.ResumeRequested,
            NeedsAttention = false,
            Error = null,
            ReviewFeedback = KanbanTicket.MergedFeedback(existing.ReviewFeedback, draft.AddedReply.Text),
            AddedReply = draft.AddedReply,
            ChangedFields = nextChanged
        };
    }
}

public sealed class KanbanStore : IDisposable
{
    private readonly object gate = new();
    private readonly TimeSpan lockTimeout;
    private FileSystemWatcher? watcher;
    private Timer? debounceTimer;
    private string? lastKnownFingerprint;
    private bool disposed;

    public string FilePath { get; }
    public string LockFilePath { get; }

    public event Action? Changed;
    public event EventHandler<KanbanLoadSnapshot>? BoardChanged;

    public bool IsWatching => watcher?.EnableRaisingEvents == true;

    public KanbanStore(
        string? filePath = null,
        string? channel = null,
        string? customDataDirectory = null,
        bool isPrimaryStore = true,
        TimeSpan? lockTimeout = null)
    {
        FilePath = !string.IsNullOrWhiteSpace(filePath)
            ? Path.GetFullPath(AppChannel.ExpandHome(filePath))
            : AppChannel.KanbanFilePath(channel ?? AppChannel.Current, customDataDirectory, isPrimaryStore);

        var parent = Path.GetDirectoryName(FilePath)
            ?? throw new ArgumentException($"Invalid Kanban file path: {FilePath}", nameof(filePath));
        var name = Path.GetFileName(FilePath);
        LockFilePath = Path.Combine(parent, $".{name}.lock");
        this.lockTimeout = lockTimeout ?? TimeSpan.FromSeconds(15);
    }

    public static string ComputeFingerprint(byte[]? rawBytes)
    {
        if (rawBytes is null)
            return "missing";
        var hex = Convert.ToHexStringLower(SHA256.HashData(rawBytes));
        return $"{rawBytes.Length}:{hex[..24]}";
    }

    public KanbanLoadSnapshot Load()
    {
        var raw = ReadRawBytesWithRetry(FilePath);
        var fp = ComputeFingerprint(raw);
        var doc = raw is null || raw.Length == 0
            ? new KanbanBoardDocument()
            : KanbanModel.DeserializeBoard(raw);
        lock (gate)
        {
            lastKnownFingerprint = fp;
        }
        return new KanbanLoadSnapshot(doc, raw, fp);
    }

    public (byte[] RawBytes, string Fingerprint) Save(KanbanBoardDocument document)
    {
        ArgumentNullException.ThrowIfNull(document);
        var parent = Path.GetDirectoryName(FilePath)!;
        EnsureSecureDirectory(parent);

        var payload = KanbanModel.SerializeBoard(document);
        var tempPath = Path.Combine(parent, $".kanban-{Guid.NewGuid():N}.tmp");
        try
        {
            using (var tempStream = new FileStream(tempPath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 32768))
            {
                tempStream.Write(payload);
                tempStream.Flush(flushToDisk: true);
            }
            TryRestrictFilePermissions(tempPath, UnixFileMode.UserRead | UnixFileMode.UserWrite);
            File.Move(tempPath, FilePath, overwrite: true);
        }
        finally
        {
            if (File.Exists(tempPath))
            {
                try { File.Delete(tempPath); } catch { /* ignore cleanup failure */ }
            }
        }

        var fp = ComputeFingerprint(payload);
        lock (gate)
        {
            lastKnownFingerprint = fp;
        }
        return (payload, fp);
    }

    public KanbanMutationResult<T> Mutate<T>(Func<KanbanBoardDocument, T> transform)
    {
        ArgumentNullException.ThrowIfNull(transform);
        return WithFileLock(() =>
        {
            var current = Load().Document;
            var result = transform(current);
            var (raw, fp) = Save(current);
            return new KanbanMutationResult<T>(result, current, raw, fp);
        });
    }

    public KanbanLoadSnapshot Mutate(Action<KanbanBoardDocument> transform)
    {
        ArgumentNullException.ThrowIfNull(transform);
        var res = Mutate<int>(doc =>
        {
            transform(doc);
            return 0;
        });
        return new KanbanLoadSnapshot(res.Document, res.RawBytes, res.Fingerprint);
    }

    // MARK: - Complete Local Board Mutations

    public KanbanTicket CreateTicket(KanbanTicket ticket)
    {
        ArgumentNullException.ThrowIfNull(ticket);
        if (string.IsNullOrWhiteSpace(ticket.Title))
            throw new InvalidOperationException("Ticket title cannot be empty.");
        var toInsert = ticket.Clone();
        return Mutate(doc =>
        {
            doc.Tickets.Add(toInsert);
            return toInsert.Clone();
        }).Value;
    }

    public KanbanTicket CreateTicket(KanbanTicketDraft draft)
    {
        ArgumentNullException.ThrowIfNull(draft);
        var (title, description) = KanbanTicket.SplitRequest(draft.Request);
        if (string.IsNullOrWhiteSpace(title))
            throw new InvalidOperationException("Ticket title cannot be empty.");
        var now = DateTimeOffset.UtcNow;
        var ticket = new KanbanTicket(
            title: title,
            description: description,
            status: draft.Status,
            projectId: draft.ProjectId,
            projectName: draft.ProjectName,
            projectPath: draft.ProjectPath,
            progress: draft.Progress,
            prUrl: draft.PrUrl,
            prUrls: draft.PrUrls,
            branch: draft.Branch,
            jobId: draft.JobId,
            paused: draft.Paused,
            resumeRequested: draft.ResumeRequested ?? false,
            needsAttention: draft.NeedsAttention,
            error: draft.Error,
            reviewFeedback: draft.ReviewFeedback,
            replies: draft.AddedReply is { } reply ? [reply] : null,
            createdAt: now,
            updatedAt: now);
        return CreateTicket(ticket);
    }

    public IReadOnlyList<KanbanTicket> CreateTickets(IEnumerable<KanbanTicketDraft> drafts)
    {
        ArgumentNullException.ThrowIfNull(drafts);
        var now = DateTimeOffset.UtcNow;
        var prepared = new List<KanbanTicket>();
        foreach (var draft in drafts)
        {
            var (title, description) = KanbanTicket.SplitRequest(draft.Request);
            if (string.IsNullOrWhiteSpace(title))
                continue;
            prepared.Add(new KanbanTicket(
                title: title,
                description: description,
                status: draft.Status,
                projectId: draft.ProjectId,
                projectName: draft.ProjectName,
                projectPath: draft.ProjectPath,
                progress: draft.Progress,
                prUrl: draft.PrUrl,
                prUrls: draft.PrUrls,
                branch: draft.Branch,
                jobId: draft.JobId,
                paused: draft.Paused,
                resumeRequested: draft.ResumeRequested ?? false,
                needsAttention: draft.NeedsAttention,
                error: draft.Error,
                reviewFeedback: draft.ReviewFeedback,
                replies: draft.AddedReply is { } reply ? [reply] : null,
                createdAt: now,
                updatedAt: now));
        }
        if (prepared.Count == 0)
            return [];
        return Mutate(doc =>
        {
            foreach (var t in prepared)
                doc.Tickets.Add(t.Clone());
            return (IReadOnlyList<KanbanTicket>)prepared;
        }).Value;
    }

    public KanbanTicket? UpdateTicket(Guid id, KanbanTicketDraft draft)
    {
        ArgumentNullException.ThrowIfNull(draft);
        return Mutate(doc => KanbanBoardMutations.ApplyUpdate(doc, id, draft)?.Clone()).Value;
    }

    public KanbanTicket? MoveTicket(
        Guid id,
        KanbanStatus status,
        int? targetIndex = null,
        IReadOnlyCollection<Guid>? visibleIds = null)
    {
        return Mutate(doc =>
        {
            var sourceIndex = doc.Tickets.FindIndex(t => t.Id == id);
            if (sourceIndex < 0)
                return null;

            var ticket = doc.Tickets[sourceIndex];
            doc.Tickets.RemoveAt(sourceIndex);
            ticket.Status = status;
            ticket.UpdatedAt = DateTimeOffset.UtcNow;

            if (targetIndex is { } idx)
            {
                var visibleSet = visibleIds is { Count: > 0 } ? new HashSet<Guid>(visibleIds) : null;
                var columnIndices = new List<int>();
                for (var i = 0; i < doc.Tickets.Count; i++)
                {
                    var item = doc.Tickets[i];
                    if (item.Status == status && (visibleSet is null || visibleSet.Contains(item.Id)))
                        columnIndices.Add(i);
                }
                if (idx >= 0 && idx < columnIndices.Count)
                    doc.Tickets.Insert(columnIndices[idx], ticket);
                else if (columnIndices.Count > 0)
                    doc.Tickets.Insert(columnIndices[^1] + 1, ticket);
                else
                    doc.Tickets.Add(ticket);
            }
            else
            {
                doc.Tickets.Add(ticket);
            }
            return ticket.Clone();
        }).Value;
    }

    public bool DeleteTicket(Guid id) =>
        Mutate(doc => doc.Tickets.RemoveAll(t => t.Id == id) > 0).Value;

    public int DeleteTickets(IEnumerable<Guid> ids)
    {
        ArgumentNullException.ThrowIfNull(ids);
        var set = ids.ToHashSet();
        if (set.Count == 0)
            return 0;
        return Mutate(doc => doc.Tickets.RemoveAll(t => set.Contains(t.Id))).Value;
    }

    public int ClearIdeas(Guid? projectId = null, string? projectPath = null)
    {
        var normalizedPath = KanbanTicket.CleanedOptional(projectPath) is { } p
            ? KanbanTicket.StandardizeStoredPath(p)
            : null;

        return Mutate(doc =>
        {
            return doc.Tickets.RemoveAll(ticket =>
            {
                if (ticket.Status != KanbanStatus.Ideas)
                    return false;
                if (projectId is null && normalizedPath is null)
                    return true;
                if (projectId is not null && ticket.ProjectId == projectId)
                    return true;
                if (normalizedPath is not null &&
                    ticket.ProjectPath is { } tp &&
                    string.Equals(KanbanTicket.StandardizeStoredPath(tp), normalizedPath, StringComparison.Ordinal))
                {
                    return true;
                }
                return false;
            });
        }).Value;
    }

    public KanbanPauseState SetAllPause(bool paused, bool clearProjects = false)
    {
        return Mutate(doc =>
        {
            doc.Pause.SetAllPaused(paused, clearProjects);
            doc.HasExplicitPause = true;
            return doc.Pause.Clone();
        }).Value;
    }

    public KanbanPauseState SetProjectPause(string name, string? path, bool paused)
    {
        return Mutate(doc =>
        {
            doc.Pause.SetProjectPaused(paused, name, path);
            doc.HasExplicitPause = true;
            return doc.Pause.Clone();
        }).Value;
    }

    public KanbanTicket? SetTicketPause(Guid id, bool paused)
    {
        return Mutate(doc =>
        {
            var ticket = doc.Tickets.FirstOrDefault(t => t.Id == id);
            if (ticket is null)
                return null;
            if (ticket.Paused == paused)
                return ticket.Clone();

            ticket.Paused = paused;
            if (paused)
            {
                ticket.Progress = ticket.Status == KanbanStatus.Merge ? "En pause · Fusion" : "En pause";
            }
            else if (ticket.Progress is "En pause" or "En pause · Fusion" or "En pause · Échec")
            {
                ticket.Progress = null;
            }
            ticket.UpdatedAt = DateTimeOffset.UtcNow;
            return ticket.Clone();
        }).Value;
    }

    public KanbanTicket? ResumeBlockedTicket(Guid id)
    {
        return Mutate(doc =>
        {
            var ticket = doc.Tickets.FirstOrDefault(t => t.Id == id);
            if (ticket is null)
                return null;
            ticket.ResumeRequested = true;
            ticket.Paused = false;
            ticket.NeedsAttention = false;
            ticket.Error = null;
            ticket.Progress = ticket.Status == KanbanStatus.Merge ? "Reprise fusion…" : "Reprise…";
            ticket.UpdatedAt = DateTimeOffset.UtcNow;
            return ticket.Clone();
        }).Value;
    }

    public void SetProjectColor(string projectKey, KanbanProjectColor? color, IEnumerable<string>? removeKeys = null) =>
        SetProjectColor(projectKey, color?.WireName(), removeKeys);

    public void SetProjectColor(string projectKey, string? colorName, IEnumerable<string>? removeKeys = null)
    {
        if (KanbanProjectPaletteResolver.NormalizeStorageKey(projectKey) is not { } normalizedKey)
            return;

        KanbanProjectColor? parsedColor = null;
        if (!string.IsNullOrWhiteSpace(colorName))
        {
            if (!KanbanProjectColorExtensions.TryParse(colorName, out var valid))
                throw new ArgumentException($"Unknown Kanban project color '{colorName}'.", nameof(colorName));
            parsedColor = valid;
        }

        Mutate(doc =>
        {
            if (removeKeys is not null)
            {
                foreach (var rk in removeKeys)
                {
                    doc.ProjectColors.Remove(rk);
                    if (KanbanProjectPaletteResolver.NormalizeStorageKey(rk) is { } nrk)
                        doc.ProjectColors.Remove(nrk);
                }
            }
            if (normalizedKey.StartsWith('/') || normalizedKey.StartsWith('~'))
            {
                var fallbackName = KanbanTicket.LastPathComponent(normalizedKey).ToLowerInvariant();
                if (fallbackName.Length > 0)
                    doc.ProjectColors.Remove($"name:{fallbackName}");
            }

            if (parsedColor is { } chosen)
                doc.ProjectColors[normalizedKey] = chosen.WireName();
            else
                doc.ProjectColors.Remove(normalizedKey);
        });
    }

    // MARK: - Live FileSystemWatcher + SHA-256 Deduplication

    public void StartWatching()
    {
        ObjectDisposedException.ThrowIf(disposed, this);
        lock (gate)
        {
            if (watcher is not null)
                return;

            var parent = Path.GetDirectoryName(FilePath)!;
            EnsureSecureDirectory(parent);

            var fsw = new FileSystemWatcher(parent)
            {
                IncludeSubdirectories = false,
                NotifyFilter = NotifyFilters.FileName |
                               NotifyFilters.LastWrite |
                               NotifyFilters.CreationTime |
                               NotifyFilters.Size
            };
            fsw.Created += OnFileSystemEvent;
            fsw.Changed += OnFileSystemEvent;
            fsw.Deleted += OnFileSystemEvent;
            fsw.Renamed += OnFileSystemRenamed;
            fsw.EnableRaisingEvents = true;
            watcher = fsw;
        }
    }

    public void StopWatching()
    {
        lock (gate)
        {
            debounceTimer?.Dispose();
            debounceTimer = null;
            if (watcher is not null)
            {
                watcher.EnableRaisingEvents = false;
                watcher.Created -= OnFileSystemEvent;
                watcher.Changed -= OnFileSystemEvent;
                watcher.Deleted -= OnFileSystemEvent;
                watcher.Renamed -= OnFileSystemRenamed;
                watcher.Dispose();
                watcher = null;
            }
        }
    }

    private void OnFileSystemEvent(object sender, FileSystemEventArgs e)
    {
        if (MatchesTargetName(e.Name))
            ScheduleDebouncedCheck();
    }

    private void OnFileSystemRenamed(object sender, RenamedEventArgs e)
    {
        if (MatchesTargetName(e.Name) || MatchesTargetName(e.OldName))
            ScheduleDebouncedCheck();
    }

    private bool MatchesTargetName(string? candidateName)
    {
        if (string.IsNullOrEmpty(candidateName))
            return true;
        var expected = Path.GetFileName(FilePath);
        var comparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        return string.Equals(candidateName, expected, comparison);
    }

    private void ScheduleDebouncedCheck()
    {
        lock (gate)
        {
            if (disposed || watcher is null)
                return;
            if (debounceTimer is null)
                debounceTimer = new Timer(OnDebounceElapsed, null, 120, Timeout.Infinite);
            else
                debounceTimer.Change(120, Timeout.Infinite);
        }
    }

    private void OnDebounceElapsed(object? state)
    {
        KanbanLoadSnapshot? changedSnapshot = null;
        try
        {
            var raw = ReadRawBytesWithRetry(FilePath);
            var fp = ComputeFingerprint(raw);
            lock (gate)
            {
                if (disposed || string.Equals(fp, lastKnownFingerprint, StringComparison.Ordinal))
                    return;
            }

            var doc = raw is null || raw.Length == 0
                ? new KanbanBoardDocument()
                : KanbanModel.DeserializeBoard(raw);

            lock (gate)
            {
                if (disposed || string.Equals(fp, lastKnownFingerprint, StringComparison.Ordinal))
                    return;
                lastKnownFingerprint = fp;
            }
            changedSnapshot = new KanbanLoadSnapshot(doc, raw, fp);
        }
        catch
        {
            // An external non-atomic writer may still be flushing; retry once after 200ms.
            lock (gate)
            {
                if (!disposed && watcher is not null)
                    debounceTimer?.Change(200, Timeout.Infinite);
            }
            return;
        }

        if (changedSnapshot is not null)
        {
            Changed?.Invoke();
            BoardChanged?.Invoke(this, changedSnapshot);
        }
    }

    // MARK: - Lock & IO internals

    private T WithFileLock<T>(Func<T> action)
    {
        var parent = Path.GetDirectoryName(FilePath)!;
        EnsureSecureDirectory(parent);

        var sw = Stopwatch.StartNew();
        var delayMs = 5;

        lock (gate)
        {
            while (true)
            {
                FileStream? lockStream = null;
                var posixLocked = false;
                try
                {
                    lockStream = new FileStream(
                        LockFilePath,
                        FileMode.OpenOrCreate,
                        FileAccess.ReadWrite,
                        FileShare.None);

                    TryRestrictFilePermissions(LockFilePath, UnixFileMode.UserRead | UnixFileMode.UserWrite);

                    if (!OperatingSystem.IsWindows())
                    {
                        if (!PosixFlock.TryAcquireExclusiveNonBlocking(lockStream.SafeFileHandle))
                        {
                            lockStream.Dispose();
                            lockStream = null;
                            if (sw.Elapsed >= lockTimeout)
                                throw new TimeoutException($"Timed out waiting for Kanban flock on {LockFilePath}.");
                            Thread.Sleep(delayMs);
                            delayMs = Math.Min(50, delayMs * 2);
                            continue;
                        }
                        posixLocked = true;
                    }

                    return action();
                }
                catch (IOException) when (lockStream is null && sw.Elapsed < lockTimeout)
                {
                    Thread.Sleep(delayMs);
                    delayMs = Math.Min(50, delayMs * 2);
                }
                finally
                {
                    if (lockStream is not null)
                    {
                        if (posixLocked)
                            PosixFlock.Release(lockStream.SafeFileHandle);
                        lockStream.Dispose();
                    }
                }
            }
        }
    }

    private static byte[]? ReadRawBytesWithRetry(string path)
    {
        if (!File.Exists(path))
            return null;

        for (var attempt = 0; attempt < 3; attempt++)
        {
            try
            {
                return File.ReadAllBytes(path);
            }
            catch (FileNotFoundException)
            {
                return null;
            }
            catch (DirectoryNotFoundException)
            {
                return null;
            }
            catch (IOException) when (attempt < 2)
            {
                Thread.Sleep(35);
            }
        }
        return File.Exists(path) ? File.ReadAllBytes(path) : null;
    }

    private static void EnsureSecureDirectory(string directory)
    {
        if (!Directory.Exists(directory))
        {
            Directory.CreateDirectory(directory);
            TryRestrictFilePermissions(
                directory,
                UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        }
    }

    private static void TryRestrictFilePermissions(string path, UnixFileMode mode)
    {
        if (OperatingSystem.IsWindows())
            return;
        try
        {
            File.SetUnixFileMode(path, mode);
        }
        catch
        {
            // Ignore filesystems that do not support chmod.
        }
    }

    public void Dispose()
    {
        if (disposed)
            return;
        disposed = true;
        StopWatching();
    }
}
