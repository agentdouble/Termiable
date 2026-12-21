using System.Collections.Concurrent;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

namespace Termiable.Core.Kanban;

/// <summary>
/// Identifies which machine owns the active Kanban board and SoftwareFactory state:
/// the local host, a WSL distribution (<see cref="HostKind.Wsl"/>), or a remote SSH machine (<see cref="HostKind.Ssh"/>).
/// </summary>
public sealed record KanbanMachineTarget(
    HostKind Kind,
    SshConnection? Connection = null,
    string? Distribution = null,
    string? ProjectsRoot = null)
{
    public static readonly KanbanMachineTarget Local = new(HostKind.Local);

    public static KanbanMachineTarget ForSsh(SshConnection connection)
    {
        ArgumentNullException.ThrowIfNull(connection);
        return new KanbanMachineTarget(
            HostKind.Ssh,
            Connection: connection,
            Distribution: null,
            ProjectsRoot: string.IsNullOrWhiteSpace(connection.ProjectsRoot) ? "~/Projects" : connection.ProjectsRoot);
    }

    public static KanbanMachineTarget ForWsl(string distribution, string projectsRoot = "~/Projects")
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(distribution);
        return new KanbanMachineTarget(
            HostKind.Wsl,
            Connection: null,
            Distribution: distribution.Trim(),
            ProjectsRoot: string.IsNullOrWhiteSpace(projectsRoot) ? "~/Projects" : projectsRoot);
    }

    public static KanbanMachineTarget FromLocation(ExecutionLocation location, IReadOnlyList<SshConnection>? connections = null)
    {
        return location.Kind switch
        {
            HostKind.Ssh => ForSsh(location.Connection(connections ?? [])),
            HostKind.Wsl when !string.IsNullOrWhiteSpace(location.Distribution) => ForWsl(location.Distribution),
            _ => Local
        };
    }

    public static KanbanMachineTarget FromPreferences(Preferences preferences, IReadOnlyList<SshConnection> connections)
    {
        ArgumentNullException.ThrowIfNull(preferences);
        if (preferences.KanbanConnectionId is { } connId &&
            connections.FirstOrDefault(c => c.Id == connId) is { } conn)
        {
            return ForSsh(conn);
        }
        if (!string.IsNullOrWhiteSpace(preferences.KanbanDistribution))
            return ForWsl(preferences.KanbanDistribution);
        return Local;
    }

    public Guid? ConnectionId => Connection?.Id;

    public bool IsLocal => Kind == HostKind.Local;
    public bool IsWsl => Kind == HostKind.Wsl;
    public bool IsSsh => Kind == HostKind.Ssh;
    public bool IsRemote => Kind is HostKind.Ssh or HostKind.Wsl;

    public string DisplayName => Kind switch
    {
        HostKind.Ssh => Connection?.Name ?? "SSH",
        HostKind.Wsl => string.IsNullOrWhiteSpace(Distribution) ? "WSL" : $"WSL · {Distribution}",
        _ => OperatingSystem.IsWindows() ? "Ce PC" : OperatingSystem.IsLinux() ? "Ce PC Linux" : "Ce Mac"
    };

    public string EffectiveProjectsRoot =>
        !string.IsNullOrWhiteSpace(ProjectsRoot)
            ? ProjectsRoot
            : !string.IsNullOrWhiteSpace(Connection?.ProjectsRoot)
                ? Connection.ProjectsRoot
                : "~/Projects";

    public ExecutionLocation ToExecutionLocation(string directory = "~") => Kind switch
    {
        HostKind.Ssh => new ExecutionLocation(
            HostKind.Ssh,
            directory,
            ConnectionId: Connection?.Id ?? throw new InvalidOperationException("The SSH connection is missing.")),
        HostKind.Wsl => new ExecutionLocation(
            HostKind.Wsl,
            directory,
            Distribution: !string.IsNullOrWhiteSpace(Distribution)
                ? Distribution
                : throw new InvalidOperationException("Select a WSL distribution.")),
        _ => new ExecutionLocation(HostKind.Local, directory)
    };

    public IReadOnlyList<SshConnection> MergeConnections(IReadOnlyList<SshConnection>? connections = null)
    {
        if (Connection is null)
            return connections ?? [];
        if (connections is null || connections.Count == 0)
            return [Connection];
        if (connections.Any(c => c.Id == Connection.Id))
            return connections;
        return [Connection, .. connections];
    }
}

public sealed record RemoteDiscoveredProject(
    [property: JsonPropertyName("id")] string? Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("path")] string Path);

public sealed record RemoteKanbanLoadResult(
    string KanbanFile,
    string Fingerprint,
    bool Unchanged,
    KanbanBoardDocument? Board,
    byte[]? RawBytes,
    IReadOnlyList<RemoteDiscoveredProject> DiscoveredProjects)
{
    public string KanbanPath => KanbanFile;
    public KanbanBoardDocument? Document => Board;
    public IReadOnlyList<RemoteDiscoveredProject> Projects => DiscoveredProjects;
}

public sealed record RemoteKanbanMutateResult(
    string KanbanFile,
    string Fingerprint,
    KanbanBoardDocument Board,
    byte[] RawBytes)
{
    public string KanbanPath => KanbanFile;
    public KanbanBoardDocument Document => Board;
}

public delegate Task<byte[]> RemoteScriptRunner(
    KanbanMachineTarget target,
    string pythonScript,
    byte[] stdinPayload,
    int timeoutSeconds,
    CancellationToken cancellation);

/// <summary>
/// Stateless bridge executing <c>scripts/remote-session/rpc/kanban_bridge.py</c> over SSH (<see cref="HostKind.Ssh"/>)
/// or WSL (<see cref="HostKind.Wsl"/>) via <see cref="CommandRunner"/> with JSON payloads on standard input.
/// </summary>
public sealed class RemoteKanbanBridge
{
    private static readonly ConcurrentDictionary<string, string> CachedScripts = new(StringComparer.Ordinal);
    private readonly RemoteScriptRunner runner;

    public static RemoteKanbanBridge Shared { get; } = new();

    public RemoteKanbanBridge(RemoteScriptRunner? runner = null)
    {
        this.runner = runner ?? DefaultRunPythonAsync;
    }

    public static string LoadRpcScript(string fileName)
    {
        return CachedScripts.GetOrAdd(fileName, static name =>
        {
            var root = SshSessions.LocateRemoteSessionAssets();
            var scriptPath = Path.Combine(root, "rpc", name);
            if (File.Exists(scriptPath))
                return File.ReadAllText(scriptPath, Encoding.UTF8);

            var dir = Environment.CurrentDirectory;
            for (var i = 0; i < 8 && dir is not null; i++, dir = Path.GetDirectoryName(dir))
            {
                var repoCandidate = Path.Combine(dir, "scripts", "remote-session", "rpc", name);
                if (File.Exists(repoCandidate))
                    return File.ReadAllText(repoCandidate, Encoding.UTF8);
                var bundledCandidate = Path.Combine(dir, "RemoteSession", "rpc", name);
                if (File.Exists(bundledCandidate))
                    return File.ReadAllText(bundledCandidate, Encoding.UTF8);
            }

            throw new FileNotFoundException($"Remote RPC script '{name}' not found at {scriptPath}.", scriptPath);
        });
    }

    public static string KanbanBridgeScript => LoadRpcScript("kanban_bridge.py");
    public static string ActivityBridgeScript => LoadRpcScript("sf_activity.py");
    public static string SfSettingsBridgeScript => LoadRpcScript("sf_settings.py");

    /// <summary>
    /// Deterministic RFC-4122 v5-shaped UUID for a remote project path so UI project filters stay stable across polls.
    /// Matches macOS <c>RemoteKanbanBridge.stableProjectUUID</c> bit-for-bit.
    /// </summary>
    public static Guid StableProjectUuid(Guid connectionId, string path) =>
        StableProjectUuid(connectionId.ToString("D").ToLowerInvariant(), path);

    public static Guid StableProjectUuid(KanbanMachineTarget target, string path)
    {
        var scope = target.Kind switch
        {
            HostKind.Ssh when target.ConnectionId is { } id => id.ToString("D").ToLowerInvariant(),
            HostKind.Wsl => $"wsl:{(target.Distribution ?? "").Trim().ToLowerInvariant()}",
            _ => "local"
        };
        return StableProjectUuid(scope, path);
    }

    public static Guid StableProjectUuid(string scopeKey, string path)
    {
        var normalized = KanbanTicket.StandardizeStoredPath(path);
        var seed = $"mimpli-remote-project:{scopeKey}:{normalized}";
        Span<byte> digest = stackalloc byte[32];
        SHA256.HashData(Encoding.UTF8.GetBytes(seed), digest);
        Span<byte> uuidBytes = stackalloc byte[16];
        digest[..16].CopyTo(uuidBytes);
        uuidBytes[6] = (byte)((uuidBytes[6] & 0x0F) | 0x50);
        uuidBytes[8] = (byte)((uuidBytes[8] & 0x3F) | 0x80);
        return new Guid(uuidBytes, bigEndian: true);
    }

    public static async Task<byte[]> DefaultRunPythonAsync(
        KanbanMachineTarget target,
        string pythonScript,
        byte[] stdinPayload,
        int timeoutSeconds,
        CancellationToken cancellation)
    {
        if (!target.IsRemote)
            throw new InvalidOperationException("RemoteKanbanBridge requires an SSH or WSL target.");

        var homeLocation = target.ToExecutionLocation("~");
        var connections = target.MergeConnections();

        // Ensure PATH includes ~/.local/bin and standard POSIX locations on both SSH and WSL.
        var command = target.Kind == HostKind.Wsl
            ? homeLocation.Command(
                connections,
                "/bin/sh",
                "-c",
                ExecutionLocation.RemotePathExport + "exec python3 -c \"$1\"",
                "mimpli",
                pythonScript)
            : homeLocation.Command(connections, "python3", "-c", pythonScript);

        return await CommandRunner.Run(command, stdinPayload, seconds: timeoutSeconds, cancellation: cancellation)
            .ConfigureAwait(false);
    }

    internal Task<byte[]> RunRpcScriptAsync(
        KanbanMachineTarget target,
        string scriptFileName,
        object payload,
        int timeoutSeconds = 20,
        CancellationToken cancellation = default)
    {
        var script = LoadRpcScript(scriptFileName);
        var input = JsonSerializer.SerializeToUtf8Bytes(payload, KanbanModel.JsonOptions);
        return runner(target, script, input, timeoutSeconds, cancellation);
    }

    // MARK: - Board Load & Mutations

    public async Task<RemoteKanbanLoadResult> LoadAsync(
        KanbanMachineTarget target,
        string? previousFingerprint = null,
        string? projectsRoot = null,
        int timeoutSeconds = 20,
        CancellationToken cancellation = default)
    {
        var payload = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["op"] = "load",
            ["projects_root"] = !string.IsNullOrWhiteSpace(projectsRoot) ? projectsRoot : target.EffectiveProjectsRoot
        };
        if (!string.IsNullOrWhiteSpace(previousFingerprint))
            payload["previous_fingerprint"] = previousFingerprint;

        var stdout = await RunRpcScriptAsync(target, "kanban_bridge.py", payload, timeoutSeconds, cancellation)
            .ConfigureAwait(false);

        using var doc = JsonDocument.Parse(stdout);
        var root = doc.RootElement;

        var kanbanFile = root.TryGetProperty("kanban_path", out var pathEl) && pathEl.ValueKind == JsonValueKind.String
            ? pathEl.GetString() ?? ""
            : "";
        var fingerprint = root.TryGetProperty("fingerprint", out var fpEl) && fpEl.ValueKind == JsonValueKind.String
            ? fpEl.GetString() ?? "missing"
            : "missing";
        var unchanged = root.TryGetProperty("unchanged", out var unEl) && unEl.ValueKind == JsonValueKind.True;

        var projects = new List<RemoteDiscoveredProject>();
        if (root.TryGetProperty("projects", out var projEl) && projEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in projEl.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object)
                    continue;
                var id = item.TryGetProperty("id", out var idEl) && idEl.ValueKind == JsonValueKind.String
                    ? idEl.GetString()
                    : null;
                var name = item.TryGetProperty("name", out var nameEl) && nameEl.ValueKind == JsonValueKind.String
                    ? nameEl.GetString() ?? ""
                    : "";
                var p = item.TryGetProperty("path", out var pEl) && pEl.ValueKind == JsonValueKind.String
                    ? pEl.GetString() ?? ""
                    : "";
                if (p.Length > 0)
                    projects.Add(new RemoteDiscoveredProject(id, name, p));
            }
        }

        if (unchanged)
            return new RemoteKanbanLoadResult(kanbanFile, fingerprint, true, null, null, projects);

        byte[]? rawBytes = null;
        KanbanBoardDocument board;
        if (root.TryGetProperty("raw_b64", out var b64El) &&
            b64El.ValueKind == JsonValueKind.String &&
            b64El.GetString() is { Length: > 0 } b64)
        {
            rawBytes = Convert.FromBase64String(b64);
            board = rawBytes.Length == 0 ? new KanbanBoardDocument() : KanbanModel.DeserializeBoard(rawBytes);
        }
        else
        {
            board = new KanbanBoardDocument();
        }

        return new RemoteKanbanLoadResult(kanbanFile, fingerprint, false, board, rawBytes, projects);
    }

    public async Task<RemoteKanbanMutateResult> MutateAsync(
        KanbanMachineTarget target,
        IReadOnlyDictionary<string, object?> payload,
        int timeoutSeconds = 25,
        CancellationToken cancellation = default)
    {
        var stdout = await RunRpcScriptAsync(target, "kanban_bridge.py", payload, timeoutSeconds, cancellation)
            .ConfigureAwait(false);

        using var doc = JsonDocument.Parse(stdout);
        var root = doc.RootElement;
        var kanbanFile = root.TryGetProperty("kanban_path", out var pathEl) && pathEl.ValueKind == JsonValueKind.String
            ? pathEl.GetString() ?? ""
            : "";
        var fingerprint = root.TryGetProperty("fingerprint", out var fpEl) && fpEl.ValueKind == JsonValueKind.String
            ? fpEl.GetString() ?? "missing"
            : "missing";

        var rawBytes = root.TryGetProperty("raw_b64", out var b64El) &&
                       b64El.ValueKind == JsonValueKind.String &&
                       b64El.GetString() is { Length: > 0 } b64
            ? Convert.FromBase64String(b64)
            : [];
        var board = rawBytes.Length == 0 ? new KanbanBoardDocument() : KanbanModel.DeserializeBoard(rawBytes);
        return new RemoteKanbanMutateResult(kanbanFile, fingerprint, board, rawBytes);
    }

    public Task<RemoteKanbanMutateResult> CreateAsync(
        KanbanMachineTarget target,
        KanbanTicket ticket,
        int timeoutSeconds = 25,
        CancellationToken cancellation = default)
    {
        ArgumentNullException.ThrowIfNull(ticket);
        var ticketElement = JsonSerializer.SerializeToElement(ticket, KanbanModel.JsonOptions);
        var payload = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["op"] = "create",
            ["ticket"] = ticketElement
        };
        return MutateAsync(target, payload, timeoutSeconds, cancellation);
    }

    public Task<RemoteKanbanMutateResult> CreateAsync(
        KanbanMachineTarget target,
        KanbanTicketDraft draft,
        int timeoutSeconds = 25,
        CancellationToken cancellation = default)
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
        return CreateAsync(target, ticket, timeoutSeconds, cancellation);
    }

    public Task<RemoteKanbanMutateResult> UpdateAsync(
        KanbanMachineTarget target,
        Guid id,
        KanbanTicketDraft draft,
        KanbanTicket? existingTicket = null,
        DateTimeOffset? updatedAt = null,
        int timeoutSeconds = 25,
        CancellationToken cancellation = default)
    {
        ArgumentNullException.ThrowIfNull(draft);
        var effectiveDraft = existingTicket is not null
            ? KanbanBoardMutations.PrepareDraftForExisting(existingTicket, draft)
            : draft;

        var (title, description) = KanbanTicket.SplitRequest(effectiveDraft.Request);
        if (string.IsNullOrWhiteSpace(title))
        {
            if (existingTicket is not null)
            {
                title = existingTicket.Title;
                description = existingTicket.Description;
            }
            else
            {
                throw new InvalidOperationException("Ticket title cannot be empty.");
            }
        }

        var patch = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["title"] = title,
            ["description"] = description,
            ["status"] = effectiveDraft.Status.ToWireValue(),
            ["paused"] = effectiveDraft.Paused,
            ["needs_attention"] = effectiveDraft.NeedsAttention,
            ["updated_at"] = KanbanDateCodec.Format(updatedAt ?? DateTimeOffset.UtcNow),
            ["project_id"] = effectiveDraft.ProjectId?.ToString("D"),
            ["project_name"] = KanbanTicket.CleanedOptional(effectiveDraft.ProjectName),
            ["project_path"] = KanbanTicket.CleanedOptional(effectiveDraft.ProjectPath),
            ["progress"] = KanbanTicket.CleanedOptional(effectiveDraft.Progress),
            ["pr_url"] = KanbanTicket.CleanedOptional(effectiveDraft.PrUrl),
            ["branch"] = KanbanTicket.CleanedOptional(effectiveDraft.Branch),
            ["error"] = KanbanTicket.CleanedOptional(effectiveDraft.Error)
        };

        if (KanbanTicket.CleanedOptional(effectiveDraft.JobId) is { } jobId)
            patch["job_id"] = jobId;

        if (effectiveDraft.ChangedFields is { } changed)
            patch["changed_fields"] = changed.OrderBy(static f => f, StringComparer.Ordinal).ToArray();

        if (effectiveDraft.AddedReply is { } reply && !string.IsNullOrWhiteSpace(reply.Text))
            patch["added_reply"] = reply.ToControlDictionary();
        else if (KanbanTicket.CleanedOptional(effectiveDraft.ReviewFeedback) is { } feedback)
            patch["review_feedback"] = feedback;

        var payload = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["op"] = "update",
            ["id"] = id.ToString("D"),
            ["patch"] = patch
        };
        return MutateAsync(target, payload, timeoutSeconds, cancellation);
    }

    public Task<RemoteKanbanMutateResult> MoveAsync(
        KanbanMachineTarget target,
        Guid id,
        KanbanStatus status,
        int? targetIndex = null,
        IEnumerable<Guid>? visibleIds = null,
        DateTimeOffset? updatedAt = null,
        int timeoutSeconds = 25,
        CancellationToken cancellation = default)
    {
        var payload = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["op"] = "move",
            ["id"] = id.ToString("D"),
            ["status"] = status.ToWireValue(),
            ["visible_ids"] = visibleIds?.Select(static v => v.ToString("D")).ToArray() ?? [],
            ["updated_at"] = KanbanDateCodec.Format(updatedAt ?? DateTimeOffset.UtcNow)
        };
        if (targetIndex is { } idx)
            payload["target_index"] = idx;
        return MutateAsync(target, payload, timeoutSeconds, cancellation);
    }

    public Task<RemoteKanbanMutateResult> DeleteAsync(
        KanbanMachineTarget target,
        Guid id,
        int timeoutSeconds = 25,
        CancellationToken cancellation = default)
    {
        var payload = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["op"] = "delete",
            ["id"] = id.ToString("D")
        };
        return MutateAsync(target, payload, timeoutSeconds, cancellation);
    }

    public Task<RemoteKanbanMutateResult> DeleteManyAsync(
        KanbanMachineTarget target,
        IEnumerable<Guid> ids,
        int timeoutSeconds = 25,
        CancellationToken cancellation = default)
    {
        ArgumentNullException.ThrowIfNull(ids);
        var payload = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["op"] = "delete_many",
            ["ids"] = ids.Select(static id => id.ToString("D")).ToArray()
        };
        return MutateAsync(target, payload, timeoutSeconds, cancellation);
    }

    public Task<RemoteKanbanMutateResult> SetProjectPauseAsync(
        KanbanMachineTarget target,
        string name,
        string? path,
        bool paused,
        DateTimeOffset? updatedAt = null,
        int timeoutSeconds = 25,
        CancellationToken cancellation = default)
    {
        var payload = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["op"] = "set_project_pause",
            ["paused"] = paused,
            ["name"] = name ?? "",
            ["updated_at"] = KanbanDateCodec.Format(updatedAt ?? DateTimeOffset.UtcNow)
        };
        if (KanbanTicket.CleanedOptional(path) is { } cleanedPath)
            payload["path"] = cleanedPath;
        return MutateAsync(target, payload, timeoutSeconds, cancellation);
    }

    public Task<RemoteKanbanMutateResult> SetAllPauseAsync(
        KanbanMachineTarget target,
        bool paused,
        bool clearProjects = false,
        DateTimeOffset? updatedAt = null,
        int timeoutSeconds = 25,
        CancellationToken cancellation = default)
    {
        var payload = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["op"] = "set_all_pause",
            ["paused"] = paused,
            ["clear_projects"] = clearProjects,
            ["updated_at"] = KanbanDateCodec.Format(updatedAt ?? DateTimeOffset.UtcNow)
        };
        return MutateAsync(target, payload, timeoutSeconds, cancellation);
    }

    public Task<RemoteKanbanMutateResult> SetTicketPauseAsync(
        KanbanMachineTarget target,
        Guid id,
        bool paused,
        DateTimeOffset? updatedAt = null,
        int timeoutSeconds = 25,
        CancellationToken cancellation = default)
    {
        var payload = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["op"] = "set_ticket_pause",
            ["id"] = id.ToString("D"),
            ["paused"] = paused,
            ["updated_at"] = KanbanDateCodec.Format(updatedAt ?? DateTimeOffset.UtcNow)
        };
        return MutateAsync(target, payload, timeoutSeconds, cancellation);
    }

    public Task<RemoteKanbanMutateResult> ResumeTicketAsync(
        KanbanMachineTarget target,
        Guid id,
        DateTimeOffset? updatedAt = null,
        int timeoutSeconds = 25,
        CancellationToken cancellation = default)
    {
        var payload = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["op"] = "resume_ticket",
            ["id"] = id.ToString("D"),
            ["updated_at"] = KanbanDateCodec.Format(updatedAt ?? DateTimeOffset.UtcNow)
        };
        return MutateAsync(target, payload, timeoutSeconds, cancellation);
    }

    public Task<RemoteKanbanMutateResult> SetProjectColorAsync(
        KanbanMachineTarget target,
        string projectKey,
        KanbanProjectColor? color,
        IEnumerable<string>? removeKeys = null,
        int timeoutSeconds = 25,
        CancellationToken cancellation = default) =>
        SetProjectColorAsync(target, projectKey, color?.WireName(), removeKeys, timeoutSeconds, cancellation);

    public Task<RemoteKanbanMutateResult> SetProjectColorAsync(
        KanbanMachineTarget target,
        string projectKey,
        string? colorName,
        IEnumerable<string>? removeKeys = null,
        int timeoutSeconds = 25,
        CancellationToken cancellation = default)
    {
        var normalizedKey = KanbanProjectPaletteResolver.NormalizeStorageKey(projectKey)
            ?? throw new ArgumentException($"Invalid project color key '{projectKey}'.", nameof(projectKey));

        string? validatedColor = null;
        if (!string.IsNullOrWhiteSpace(colorName))
        {
            if (!KanbanProjectColorExtensions.TryParse(colorName, out var parsed))
                throw new ArgumentException($"Unknown Kanban project color '{colorName}'.", nameof(colorName));
            validatedColor = parsed.WireName();
        }

        var payload = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["op"] = "set_project_color",
            ["key"] = normalizedKey,
            ["remove_keys"] = removeKeys?.ToArray() ?? []
        };
        if (validatedColor is not null)
            payload["color"] = validatedColor;

        return MutateAsync(target, payload, timeoutSeconds, cancellation);
    }
}
