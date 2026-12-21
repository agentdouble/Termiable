using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Termiable.Core.Control;

namespace Termiable.Core.Explorer;

public sealed record ExplorerRecoveryDraft(
    [property: JsonPropertyName("path")] string Path,
    [property: JsonPropertyName("originalBase64")] string OriginalBase64,
    [property: JsonPropertyName("editedBase64")] string EditedBase64)
{
    public byte[] GetOriginalBytes() => Convert.FromBase64String(OriginalBase64);
    public byte[] GetEditedBytes() => Convert.FromBase64String(EditedBase64);
    public string GetOriginalFingerprint() => ExplorerFiles.ComputeFingerprint(GetOriginalBytes());

    public static ExplorerRecoveryDraft Create(string path, ReadOnlySpan<byte> originalBytes, ReadOnlySpan<byte> editedBytes) =>
        new(path, Convert.ToBase64String(originalBytes), Convert.ToBase64String(editedBytes));
}

/// <summary>
/// Stores unsaved File Explorer buffers under &lt;ProfileDir&gt;/ExplorerRecovery/&lt;SessionId&gt;/&lt;sha256(path)&gt;.json
/// with private permissions (0700 directory, 0600 file), never inside workspace.json.
/// </summary>
public sealed class ExplorerRecovery
{
    public string ProfileDirectory { get; }
    public Guid SessionId { get; }
    public string SessionDirectory { get; }

    public ExplorerRecovery(string profileDir, Guid sessionId)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(profileDir);
        ProfileDirectory = profileDir;
        SessionId = sessionId;
        SessionDirectory = Path.Combine(profileDir, "ExplorerRecovery", sessionId.ToString("D"));
    }

    public static string ComputePathHash(string filePath) =>
        Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(filePath)));

    public string GetRecoveryFilePath(string filePath)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(filePath);
        return Path.Combine(SessionDirectory, ComputePathHash(filePath) + ".json");
    }

    public void Save(string filePath, ReadOnlySpan<byte> originalBytes, ReadOnlySpan<byte> editedBytes)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(filePath);

        if (originalBytes.SequenceEqual(editedBytes))
        {
            Remove(filePath);
            return;
        }

        var rootRecoveryDir = Path.Combine(ProfileDirectory, "ExplorerRecovery");
        EnsurePrivateDirectory(rootRecoveryDir);
        EnsurePrivateDirectory(SessionDirectory);

        var draft = ExplorerRecoveryDraft.Create(filePath, originalBytes, editedBytes);
        var targetPath = GetRecoveryFilePath(filePath);
        var tempPath = Path.Combine(SessionDirectory, $".tmp-{Guid.NewGuid():N}.json");

        try
        {
            var payload = JsonSerializer.SerializeToUtf8Bytes(draft, ControlWire.Json);
            File.WriteAllBytes(tempPath, payload);
            TrySetPrivateFileMode(tempPath);
            File.Move(tempPath, targetPath, overwrite: true);
        }
        finally
        {
            if (File.Exists(tempPath))
            {
                try { File.Delete(tempPath); } catch { }
            }
        }
    }

    public ExplorerRecoveryDraft? Load(string filePath)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(filePath);
        var targetPath = GetRecoveryFilePath(filePath);
        if (!File.Exists(targetPath))
            return null;

        try
        {
            var draft = JsonSerializer.Deserialize<ExplorerRecoveryDraft>(File.ReadAllBytes(targetPath), ControlWire.Json);
            if (draft is null || !string.Equals(draft.Path, filePath, StringComparison.Ordinal))
                return null;
            _ = Convert.FromBase64String(draft.OriginalBase64);
            _ = Convert.FromBase64String(draft.EditedBase64);
            return draft;
        }
        catch
        {
            return null;
        }
    }

    public IReadOnlyList<ExplorerRecoveryDraft> ListAll()
    {
        if (!Directory.Exists(SessionDirectory))
            return [];

        var drafts = new List<ExplorerRecoveryDraft>();
        try
        {
            foreach (var file in Directory.EnumerateFiles(SessionDirectory, "*.json"))
            {
                if (Path.GetFileName(file).StartsWith('.'))
                    continue;
                try
                {
                    var draft = JsonSerializer.Deserialize<ExplorerRecoveryDraft>(File.ReadAllBytes(file), ControlWire.Json);
                    if (draft is not null && !string.IsNullOrEmpty(draft.Path))
                        drafts.Add(draft);
                }
                catch { }
            }
        }
        catch { }

        return drafts;
    }

    public void Remove(string filePath)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(filePath);
        var targetPath = GetRecoveryFilePath(filePath);
        try
        {
            if (File.Exists(targetPath))
                File.Delete(targetPath);

            if (Directory.Exists(SessionDirectory) && !Directory.EnumerateFileSystemEntries(SessionDirectory).Any())
                Directory.Delete(SessionDirectory, recursive: false);
        }
        catch
        {
            // Ignore race if file or folder was already cleaned.
        }
    }

    public void CleanSession() => CleanSession(ProfileDirectory, SessionId);

    public static void CleanSession(string profileDir, Guid sessionId)
    {
        if (string.IsNullOrWhiteSpace(profileDir))
            return;

        var sessionDir = Path.Combine(profileDir, "ExplorerRecovery", sessionId.ToString("D"));
        try
        {
            if (Directory.Exists(sessionDir))
                Directory.Delete(sessionDir, recursive: true);
        }
        catch { }
    }

    public static void PruneOrphanedSessions(string profileDir, IReadOnlySet<Guid> activeSessionIds)
    {
        if (string.IsNullOrWhiteSpace(profileDir))
            return;

        var rootDir = Path.Combine(profileDir, "ExplorerRecovery");
        if (!Directory.Exists(rootDir))
            return;

        try
        {
            foreach (var dir in Directory.EnumerateDirectories(rootDir))
            {
                var name = Path.GetFileName(dir);
                if (Guid.TryParse(name, out var id) && !activeSessionIds.Contains(id))
                {
                    try { Directory.Delete(dir, recursive: true); } catch { }
                }
            }
        }
        catch { }
    }

    private static void EnsurePrivateDirectory(string path)
    {
        Directory.CreateDirectory(path);
        if (!OperatingSystem.IsWindows())
        {
            try
            {
                File.SetUnixFileMode(path, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            }
            catch { }
        }
    }

    private static void TrySetPrivateFileMode(string path)
    {
        if (OperatingSystem.IsWindows())
            return;
        try
        {
            File.SetUnixFileMode(path, UnixFileMode.UserRead | UnixFileMode.UserWrite);
        }
        catch { }
    }
}
