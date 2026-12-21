using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;

namespace Termiable.Core.Chatable;

/// <summary>
/// Atomic JSON persistence for Chatable transcripts, pasted/copied image attachments,
/// and per-directory conversation history archives matching macOS Termiable storage layout:
/// <list type="bullet">
/// <item><c>&lt;ProfileDir&gt;/Chatable/&lt;tab-uuid-lower&gt;.json</c></item>
/// <item><c>&lt;ProfileDir&gt;/Chatable/Attachments/&lt;tab-uuid-lower&gt;/&lt;att-uuid-lower&gt;.&lt;ext&gt;</c></item>
/// <item><c>&lt;ProfileDir&gt;/Chatable/History/&lt;sha256_prefix_16B_hex&gt;.json</c></item>
/// </list>
/// </summary>
public sealed class ChatableStore
{
    public const int MaxHistoryEntriesPerFolder = 30;

    public static JsonSerializerOptions JsonOptions { get; } = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    public string ProfileDirectory { get; }
    public string ChatableRootDirectory { get; }
    public string AttachmentsRootDirectory { get; }
    public string HistoryRootDirectory { get; }

    public ChatableStore(string? profileDirectory = null)
    {
        ProfileDirectory = string.IsNullOrWhiteSpace(profileDirectory)
            ? WorkspaceStore.DefaultDirectory
            : Path.GetFullPath(profileDirectory);
        ChatableRootDirectory = Path.Combine(ProfileDirectory, "Chatable");
        AttachmentsRootDirectory = Path.Combine(ChatableRootDirectory, "Attachments");
        HistoryRootDirectory = Path.Combine(ChatableRootDirectory, "History");
    }

    // -------------------------------------------------------------------------
    // Transcripts (<ProfileDir>/Chatable/<tab-uuid-lower>.json)
    // -------------------------------------------------------------------------

    public string GetTranscriptPath(Guid tabId) =>
        Path.Combine(ChatableRootDirectory, $"{tabId.ToString("D").ToLowerInvariant()}.json");

    public ChatableTranscriptDocument LoadTranscript(Guid tabId)
    {
        var path = GetTranscriptPath(tabId);
        if (!File.Exists(path))
            return new ChatableTranscriptDocument();

        try
        {
            var bytes = File.ReadAllBytes(path);
            return JsonSerializer.Deserialize<ChatableTranscriptDocument>(bytes, JsonOptions)
                ?? new ChatableTranscriptDocument();
        }
        catch
        {
            return new ChatableTranscriptDocument();
        }
    }

    public void SaveTranscript(Guid tabId, ChatableTranscriptDocument document)
    {
        var path = GetTranscriptPath(tabId);
        WriteAtomicJson(path, document);
    }

    // -------------------------------------------------------------------------
    // Attachments (<ProfileDir>/Chatable/Attachments/<tab-uuid-lower>/<att-uuid-lower>.<ext>)
    // -------------------------------------------------------------------------

    public string GetTabAttachmentsDirectory(Guid tabId) =>
        Path.Combine(AttachmentsRootDirectory, tabId.ToString("D").ToLowerInvariant());

    public ChatableImageAttachment SaveAttachmentBytes(
        Guid tabId,
        ReadOnlySpan<byte> data,
        string filename,
        string fileExtension = "png")
    {
        var dir = GetTabAttachmentsDirectory(tabId);
        Directory.CreateDirectory(dir);

        var attachmentId = Guid.NewGuid();
        var cleanExt = SanitizeExtension(fileExtension);
        var destination = Path.Combine(dir, $"{attachmentId.ToString("D").ToLowerInvariant()}.{cleanExt}");

        WriteAtomicBytes(destination, data);

        var trimmedName = filename.Trim();
        var effectiveName = trimmedName.Length > 0 ? trimmedName : $"image.{cleanExt}";
        return new ChatableImageAttachment(
            id: attachmentId,
            filename: effectiveName,
            localPath: destination,
            mimeType: ChatableImageAttachment.MimeTypeForExtension(cleanExt));
    }

    public ChatableImageAttachment CopyAttachmentFile(Guid tabId, string sourceFilePath)
    {
        var fullSource = Path.GetFullPath(AppChannel.ExpandHome(sourceFilePath));
        if (!File.Exists(fullSource))
            throw new FileNotFoundException("Image attachment source file not found.", fullSource);

        var ext = Path.GetExtension(fullSource).TrimStart('.');
        if (!ChatableImageAttachment.IsSupportedExtension(ext))
            throw new InvalidOperationException($"Unsupported image attachment format '.{ext}'.");

        var bytes = File.ReadAllBytes(fullSource);
        return SaveAttachmentBytes(tabId, bytes, Path.GetFileName(fullSource), ext);
    }

    /// <summary>
    /// Deletes a tab's transcript JSON and cleans up its <c>Attachments/&lt;tab-uuid-lower&gt;</c> directory,
    /// strictly preserving any image attachment files still referenced by archived conversations in <c>History</c>.
    /// </summary>
    public void DeleteTranscript(Guid tabId, ExecutionLocation? folderLocation = null)
    {
        var transcriptPath = GetTranscriptPath(tabId);
        TryDeleteFile(transcriptPath);

        var attDir = GetTabAttachmentsDirectory(tabId);
        if (!Directory.Exists(attDir))
            return;

        var referencedPaths = CollectHistoryReferencedAttachmentPaths(folderLocation);
        var remaining = 0;

        foreach (var file in Directory.EnumerateFiles(attDir))
        {
            var full = Path.GetFullPath(file);
            if (referencedPaths.Contains(full))
            {
                remaining++;
                continue;
            }
            TryDeleteFile(full);
        }

        if (remaining == 0)
        {
            try { Directory.Delete(attDir, recursive: true); }
            catch { /* ignore concurrent cleanup */ }
        }
    }

    public void CleanupUnusedAttachments(
        IEnumerable<ChatableImageAttachment> candidates,
        ChatableTranscriptDocument? activeTranscript = null,
        IEnumerable<ChatableImageAttachment>? pendingAttachments = null,
        IEnumerable<ChatableQueuedPrompt>? queuedPrompts = null,
        ExecutionLocation? folderLocation = null)
    {
        var list = candidates.ToArray();
        if (list.Length == 0) return;

        var comparer = OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;
        var kept = CollectHistoryReferencedAttachmentPaths(folderLocation);

        if (activeTranscript is not null)
        {
            foreach (var att in activeTranscript.Messages.SelectMany(m => m.Attachments))
                AddNormalizedPath(kept, att.LocalPath);
        }
        if (pendingAttachments is not null)
        {
            foreach (var att in pendingAttachments)
                AddNormalizedPath(kept, att.LocalPath);
        }
        if (queuedPrompts is not null)
        {
            foreach (var att in queuedPrompts.SelectMany(q => q.Attachments))
                AddNormalizedPath(kept, att.LocalPath);
        }

        foreach (var item in list)
        {
            if (string.IsNullOrWhiteSpace(item.LocalPath)) continue;
            var full = SafeFullPath(item.LocalPath);
            if (!kept.Contains(full))
                TryDeleteFile(full);
        }
    }

    private HashSet<string> CollectHistoryReferencedAttachmentPaths(ExecutionLocation? specificLocation)
    {
        var comparer = OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;
        var referenced = new HashSet<string>(comparer);

        if (specificLocation is not null)
        {
            foreach (var conv in LoadHistory(specificLocation))
            {
                foreach (var att in conv.Messages.SelectMany(m => m.Attachments))
                    AddNormalizedPath(referenced, att.LocalPath);
            }
        }

        if (Directory.Exists(HistoryRootDirectory))
        {
            foreach (var historyFile in Directory.EnumerateFiles(HistoryRootDirectory, "*.json"))
            {
                foreach (var conv in LoadHistoryFromPath(historyFile))
                {
                    foreach (var att in conv.Messages.SelectMany(m => m.Attachments))
                        AddNormalizedPath(referenced, att.LocalPath);
                }
            }
        }

        return referenced;
    }

    // -------------------------------------------------------------------------
    // History (<ProfileDir>/Chatable/History/<sha256_prefix_16B_hex>.json)
    // -------------------------------------------------------------------------

    public static string ComputeHistoryKey(ExecutionLocation location)
    {
        var rawDir = location.Directory.Trim();
        switch (location.Kind)
        {
            case HostKind.Ssh:
            {
                var normalized = NormalizePosixFolderKey(rawDir);
                var connId = (location.ConnectionId ?? Guid.Empty).ToString("D").ToLowerInvariant();
                return $"ssh:{connId}:{normalized}";
            }
            case HostKind.Wsl:
            {
                var normalized = NormalizePosixFolderKey(rawDir);
                var distro = (location.Distribution ?? "").Trim().ToLowerInvariant();
                return $"wsl:{distro}:{normalized}";
            }
            default:
            {
                var expanded = AppChannel.ExpandHome(rawDir);
                string full;
                try
                {
                    full = Path.TrimEndingDirectorySeparator(Path.GetFullPath(expanded));
                    if (full.Length == 0 && !OperatingSystem.IsWindows())
                        full = "/";
                }
                catch
                {
                    full = expanded;
                }
                return OperatingSystem.IsWindows() ? full.ToLowerInvariant() : full;
            }
        }
    }

    public static string ComputeHistoryHashHex(ExecutionLocation location)
    {
        var key = ComputeHistoryKey(location);
        Span<byte> digest = stackalloc byte[32];
        SHA256.HashData(Encoding.UTF8.GetBytes(key), digest);
        return Convert.ToHexStringLower(digest[..16]);
    }

    public string GetHistoryFilePath(ExecutionLocation location) =>
        Path.Combine(HistoryRootDirectory, $"{ComputeHistoryHashHex(location)}.json");

    public IReadOnlyList<ChatableArchivedConversation> LoadHistory(ExecutionLocation location) =>
        LoadHistoryFromPath(GetHistoryFilePath(location));

    public void ArchiveConversation(ExecutionLocation location, ChatableArchivedConversation conversation)
    {
        if (conversation.Messages.Count == 0)
            return;

        var path = GetHistoryFilePath(location);
        var entries = LoadHistoryFromPath(path).ToList();
        entries.RemoveAll(c => c.Id == conversation.Id);
        entries.Insert(0, conversation);

        if (entries.Count > MaxHistoryEntriesPerFolder)
            entries.RemoveRange(MaxHistoryEntriesPerFolder, entries.Count - MaxHistoryEntriesPerFolder);

        WriteAtomicJson(path, entries);
    }

    public void ArchiveTabTranscript(
        ExecutionLocation location,
        ChatableTabState tabState,
        ChatableTranscriptDocument transcript)
    {
        if (transcript.Messages.Count == 0)
            return;

        var agent = tabState.GetAgentKind();
        var snapshot = new ChatableArchivedConversation
        {
            Id = transcript.ThreadId,
            Directory = tabState.Directory,
            Title = tabState.GetTabTitle(),
            Agent = agent,
            ConversationIds = new Dictionary<string, string>(tabState.ConversationIds, StringComparer.Ordinal),
            Messages = [.. transcript.Messages],
            Usage = transcript.GetUsage(agent),
            UpdatedAt = DateTimeOffset.UtcNow
        };
        ArchiveConversation(location, snapshot);
    }

    public ChatableTranscriptDocument RestoreConversation(
        ChatableArchivedConversation archived,
        ChatableTabState targetTabState)
    {
        targetTabState.SetAgentKind(archived.Agent);
        targetTabState.ConversationIds = new Dictionary<string, string>(archived.ConversationIds, StringComparer.Ordinal);
        targetTabState.Title = archived.Title;

        Dictionary<string, ChatableUsageSummary>? usageByAgent = archived.Usage is not null
            ? new Dictionary<string, ChatableUsageSummary>(StringComparer.Ordinal)
            {
                [archived.Agent.ToWireName()] = archived.Usage
            }
            : null;

        var restored = new ChatableTranscriptDocument
        {
            Version = 1,
            ThreadId = archived.Id,
            Messages = [.. archived.Messages],
            Usage = archived.Usage,
            UsageByAgent = usageByAgent,
            ActiveRemoteRun = null
        };

        SaveTranscript(targetTabState.Id, restored);
        return restored;
    }

    public void RemoveArchivedConversation(ExecutionLocation location, Guid conversationId)
    {
        var path = GetHistoryFilePath(location);
        if (!File.Exists(path)) return;
        var entries = LoadHistoryFromPath(path).Where(c => c.Id != conversationId).ToList();
        WriteAtomicJson(path, entries);
    }

    public void ClearHistory(ExecutionLocation location) =>
        TryDeleteFile(GetHistoryFilePath(location));

    // -------------------------------------------------------------------------
    // Internal File & Normalization Helpers
    // -------------------------------------------------------------------------

    private static IReadOnlyList<ChatableArchivedConversation> LoadHistoryFromPath(string path)
    {
        if (!File.Exists(path))
            return [];

        try
        {
            var bytes = File.ReadAllBytes(path);
            var list = JsonSerializer.Deserialize<List<ChatableArchivedConversation>>(bytes, JsonOptions);
            if (list is null || list.Count == 0)
                return [];
            list.Sort((a, b) => b.UpdatedAt.CompareTo(a.UpdatedAt));
            return list;
        }
        catch
        {
            return [];
        }
    }

    private static string NormalizePosixFolderKey(string path)
    {
        var cleaned = path.Trim();
        while (cleaned.Length > 1 && cleaned.EndsWith('/'))
            cleaned = cleaned[..^1];
        return cleaned;
    }

    private static string SanitizeExtension(string raw)
    {
        var chars = raw.Trim().TrimStart('.').ToLowerInvariant().Where(char.IsAsciiLetterOrDigit).ToArray();
        return chars.Length > 0 ? new string(chars) : "png";
    }

    private static void AddNormalizedPath(HashSet<string> set, string? rawPath)
    {
        if (string.IsNullOrWhiteSpace(rawPath)) return;
        set.Add(SafeFullPath(rawPath));
    }

    private static string SafeFullPath(string rawPath)
    {
        try { return Path.GetFullPath(rawPath); }
        catch { return rawPath; }
    }

    private static void WriteAtomicJson<T>(string destinationPath, T value)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(value, JsonOptions);
        WriteAtomicBytes(destinationPath, bytes);
    }

    private static void WriteAtomicBytes(string destinationPath, ReadOnlySpan<byte> bytes)
    {
        var parent = Path.GetDirectoryName(destinationPath);
        if (!string.IsNullOrEmpty(parent))
            Directory.CreateDirectory(parent);

        var tempPath = $"{destinationPath}.{Guid.NewGuid():N}.tmp";
        try
        {
            using (var stream = new FileStream(tempPath, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                stream.Write(bytes);
                stream.Flush(flushToDisk: true);
            }
            File.Move(tempPath, destinationPath, overwrite: true);
        }
        finally
        {
            TryDeleteFile(tempPath);
        }
    }

    private static void TryDeleteFile(string path)
    {
        try
        {
            if (File.Exists(path))
                File.Delete(path);
        }
        catch
        {
            // Ignore race on concurrent deletion.
        }
    }
}
