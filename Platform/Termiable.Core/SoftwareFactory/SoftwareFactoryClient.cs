using System.IO;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Kanban;
using Termiable.Core.Terminal;

namespace Termiable.Core.SoftwareFactory;

public delegate Task<byte[]> SoftwareFactoryRpcTransport(
    KanbanMachineTarget target,
    string method,
    byte[] stdinJsonPayload,
    int timeoutSeconds,
    CancellationToken cancellation);

/// <summary>
/// Unified local, WSL, and SSH SoftwareFactory RPC v1 client executing <c>sf rpc &lt;method&gt; --stdin</c>
/// for all 22 SoftwareFactory control &amp; inspection methods.
/// </summary>
public sealed class SoftwareFactoryClient
{
    public const string RemoteSfPathExport =
        "export PATH=\"$HOME/.local/bin:$HOME/.gemini/antigravity-cli/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH\"; ";

    private static readonly JsonSerializerOptions WireJsonOptions = new()
    {
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    private static readonly JsonSerializerOptions PrettyJsonOptions = new()
    {
        WriteIndented = true,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    private readonly string? explicitBinaryPath;
    private readonly SoftwareFactoryRpcTransport transport;

    public string SfHomePath { get; }

    public SoftwareFactoryClient(
        string? sfHomePath = null,
        string? binaryPath = null,
        SoftwareFactoryRpcTransport? transport = null)
    {
        SfHomePath = !string.IsNullOrWhiteSpace(sfHomePath)
            ? Path.GetFullPath(AppChannel.ExpandHome(sfHomePath))
            : AppChannel.SoftwareFactoryHome();
        explicitBinaryPath = binaryPath;
        this.transport = transport ?? DefaultTransportAsync;
    }

    public static string? ResolveLocalBinary(string? explicitPath = null)
    {
        if (!string.IsNullOrWhiteSpace(explicitPath))
        {
            var expanded = AppChannel.ExpandHome(explicitPath);
            return File.Exists(expanded) ? expanded : null;
        }

        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (!string.IsNullOrEmpty(home))
        {
            var localBin = Path.Combine(home, ".local", "bin", OperatingSystem.IsWindows() ? "sf.exe" : "sf");
            if (File.Exists(localBin))
                return localBin;
            if (OperatingSystem.IsWindows())
            {
                var localCmd = Path.Combine(home, ".local", "bin", "sf.cmd");
                if (File.Exists(localCmd))
                    return localCmd;
                var localPlain = Path.Combine(home, ".local", "bin", "sf");
                if (File.Exists(localPlain))
                    return localPlain;
            }
        }

        return Executable.TryFind("sf");
    }

    internal static Dictionary<string, string?> BuildLocalProcessEnvironment()
    {
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var existingPath = Environment.GetEnvironmentVariable("PATH") ?? "";
        var extraDirs = new List<string>();
        if (!string.IsNullOrEmpty(home))
        {
            extraDirs.Add(Path.Combine(home, ".local", "bin"));
            extraDirs.Add(Path.Combine(home, ".gemini", "antigravity-cli", "bin"));
        }
        if (!OperatingSystem.IsWindows())
        {
            extraDirs.Add("/opt/homebrew/bin");
            extraDirs.Add("/opt/homebrew/sbin");
            extraDirs.Add("/usr/local/bin");
            extraDirs.Add("/usr/bin");
            extraDirs.Add("/bin");
        }

        var seen = new HashSet<string>(OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal);
        var merged = new List<string>();
        foreach (var dir in extraDirs.Concat(existingPath.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries)))
        {
            var trimmed = dir.Trim();
            if (trimmed.Length > 0 && seen.Add(trimmed))
                merged.Add(trimmed);
        }

        return new Dictionary<string, string?>(StringComparer.Ordinal)
        {
            ["HOME"] = Environment.GetEnvironmentVariable("HOME") ?? home,
            ["PATH"] = string.Join(Path.PathSeparator, merged)
        };
    }

    private async Task<byte[]> DefaultTransportAsync(
        KanbanMachineTarget target,
        string method,
        byte[] stdinJsonPayload,
        int timeoutSeconds,
        CancellationToken cancellation)
    {
        ConsoleCommand command;
        switch (target.Kind)
        {
            case HostKind.Local:
            {
                var binary = ResolveLocalBinary(explicitBinaryPath)
                    ?? throw new SoftwareFactoryException(
                        SoftwareFactoryErrorKind.BinaryNotFound,
                        "Commande `sf` introuvable. Installe SoftwareFactory dans ~/.local/bin/sf.");

                command = new ConsoleCommand(
                    binary,
                    ["--home", SfHomePath, "rpc", method, "--stdin"],
                    Environment: BuildLocalProcessEnvironment());
                break;
            }

            case HostKind.Wsl:
            {
                var homeLocation = target.ToExecutionLocation("~");
                command = homeLocation.Command(
                    target.MergeConnections(),
                    "/bin/sh",
                    "-c",
                    RemoteSfPathExport + "exec sf rpc \"$1\" --stdin",
                    "mimpli",
                    method);
                break;
            }

            case HostKind.Ssh:
            {
                var conn = target.Connection
                    ?? throw new InvalidOperationException("The SSH connection is missing.");
                command = new ConsoleCommand(
                    ExecutionLocation.SshExe,
                    [
                        .. conn.Arguments(interactive: false),
                        RemoteSfPathExport + Posix.Command(["sf", "rpc", method, "--stdin"])
                    ]);
                break;
            }

            default:
                throw new InvalidOperationException($"Unsupported target kind: {target.Kind}.");
        }

        try
        {
            return await CommandRunner.Run(
                command,
                stdinJsonPayload,
                seconds: timeoutSeconds,
                cancellation: cancellation).ConfigureAwait(false);
        }
        catch (SoftwareFactoryException)
        {
            throw;
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception ex)
        {
            var msg = ex.GetBaseException().Message;
            if (msg.Contains("invalid choice: 'rpc'", StringComparison.OrdinalIgnoreCase))
            {
                throw new SoftwareFactoryException(
                    SoftwareFactoryErrorKind.RpcFailed,
                    $"Version ancienne de `sf` détectée sur {target.DisplayName}. Mets à jour SoftwareFactory pour activer l’API centralisée.",
                    ex);
            }
            if (msg.Contains("sf: not found", StringComparison.OrdinalIgnoreCase) ||
                msg.Contains("sf: command not found", StringComparison.OrdinalIgnoreCase))
            {
                throw new SoftwareFactoryException(
                    SoftwareFactoryErrorKind.BinaryNotFound,
                    $"Commande `sf` introuvable sur {target.DisplayName}. Installe SoftwareFactory dans ~/.local/bin/sf.",
                    ex);
            }
            throw new SoftwareFactoryException(SoftwareFactoryErrorKind.RpcFailed, msg, ex);
        }
    }

    public async Task<JsonElement> CallDataElementAsync(
        KanbanMachineTarget target,
        string method,
        object? parameters = null,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentNullException.ThrowIfNull(target);
        ArgumentException.ThrowIfNullOrWhiteSpace(method);

        var payloadBytes = parameters is null
            ? "{}"u8.ToArray()
            : JsonSerializer.SerializeToUtf8Bytes(parameters, WireJsonOptions);

        var rawStdout = await transport(target, method, payloadBytes, timeoutSeconds, cancellation).ConfigureAwait(false);

        JsonDocument doc;
        try
        {
            doc = JsonDocument.Parse(rawStdout);
        }
        catch (JsonException ex)
        {
            throw new SoftwareFactoryException(
                SoftwareFactoryErrorKind.DecodingFailed,
                $"Réponse SoftwareFactory invalide pour `{method}` : {ex.Message}",
                ex);
        }

        using (doc)
        {
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                throw new SoftwareFactoryException(
                    SoftwareFactoryErrorKind.DecodingFailed,
                    $"Réponse SoftwareFactory inattendue pour `{method}`.");
            }

            var ok = root.TryGetProperty("ok", out var okEl) && okEl.ValueKind == JsonValueKind.True;
            if (!ok)
            {
                var errorMessage = root.TryGetProperty("error", out var errEl) && errEl.ValueKind == JsonValueKind.String
                    ? errEl.GetString()
                    : null;
                throw new SoftwareFactoryException(
                    SoftwareFactoryErrorKind.RpcFailed,
                    !string.IsNullOrWhiteSpace(errorMessage) ? errorMessage : $"Erreur RPC SoftwareFactory ({method}).");
            }

            if (!root.TryGetProperty("data", out var dataEl))
            {
                throw new SoftwareFactoryException(
                    SoftwareFactoryErrorKind.DecodingFailed,
                    $"Champ `data` absent dans la réponse SoftwareFactory pour `{method}`.");
            }

            return dataEl.Clone();
        }
    }

    public async Task<T> CallAsync<T>(
        KanbanMachineTarget target,
        string method,
        Func<JsonElement, T> mapper,
        object? parameters = null,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        var element = await CallDataElementAsync(target, method, parameters, timeoutSeconds, cancellation).ConfigureAwait(false);
        try
        {
            return mapper(element);
        }
        catch (SoftwareFactoryException)
        {
            throw;
        }
        catch (Exception ex)
        {
            throw new SoftwareFactoryException(
                SoftwareFactoryErrorKind.DecodingFailed,
                $"Réponse SoftwareFactory invalide ({method}) : {ex.Message}",
                ex);
        }
    }

    public async Task<string> CallPrettyJsonAsync(
        KanbanMachineTarget target,
        string method,
        object? parameters = null,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        var data = await CallDataElementAsync(target, method, parameters, timeoutSeconds, cancellation).ConfigureAwait(false);
        return JsonSerializer.Serialize(data, PrettyJsonOptions);
    }

    // MARK: - All 22 SoftwareFactory RPC Methods

    /// <summary>1. <c>overview</c></summary>
    public Task<SFOverviewSnapshot> GetOverviewAsync(
        KanbanMachineTarget target,
        string? project = null,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        var args = new Dictionary<string, object?>(StringComparer.Ordinal);
        if (!string.IsNullOrWhiteSpace(project))
            args["project"] = project.Trim();
        return CallAsync(target, "overview", SFOverviewSnapshot.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>2. <c>service.launch</c> (with fallback to <c>service.start</c> if daemon speaks <c>service.start</c>).</summary>
    public async Task<SFServiceStatus> LaunchServiceAsync(
        KanbanMachineTarget target,
        IReadOnlyDictionary<string, object?>? parameters = null,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        try
        {
            return await CallAsync(target, "service.launch", SFServiceStatus.FromJson, parameters, timeoutSeconds, cancellation)
                .ConfigureAwait(false);
        }
        catch (SoftwareFactoryException ex) when (IsUnknownMethodError(ex, "service.launch"))
        {
            return await CallAsync(target, "service.start", SFServiceStatus.FromJson, parameters, timeoutSeconds, cancellation)
                .ConfigureAwait(false);
        }
    }

    /// <summary>3. <c>service.stop</c></summary>
    public Task<SFServiceStatus> StopServiceAsync(
        KanbanMachineTarget target,
        IReadOnlyDictionary<string, object?>? parameters = null,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default) =>
        CallAsync(target, "service.stop", SFServiceStatus.FromJson, parameters, timeoutSeconds, cancellation);

    /// <summary>Generic <c>service.&lt;action&gt;</c> helper (<c>launch</c>, <c>start</c>, <c>stop</c>, <c>restart</c>, <c>install</c>, <c>uninstall</c>).</summary>
    public Task<SFServiceStatus> ServiceActionAsync(
        KanbanMachineTarget target,
        string action,
        IReadOnlyDictionary<string, object?>? parameters = null,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(action);
        if (string.Equals(action, "launch", StringComparison.OrdinalIgnoreCase))
            return LaunchServiceAsync(target, parameters, timeoutSeconds, cancellation);
        return CallAsync(target, $"service.{action.Trim()}", SFServiceStatus.FromJson, parameters, timeoutSeconds, cancellation);
    }

    /// <summary>4. <c>service.sync</c></summary>
    public Task<SFActionAck> SyncServiceAsync(
        KanbanMachineTarget target,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default) =>
        CallAsync(target, "service.sync", SFActionAck.FromJson, null, timeoutSeconds, cancellation);

    /// <summary>5. <c>job.submit</c></summary>
    public Task<SFActionAck> SubmitJobAsync(
        KanbanMachineTarget target,
        string project,
        string request,
        bool runNow = true,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(project);
        ArgumentException.ThrowIfNullOrWhiteSpace(request);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["project"] = project.Trim(),
            ["request"] = request.Trim(),
            ["run"] = runNow
        };
        return CallAsync(target, "job.submit", SFActionAck.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>6. <c>job.resume</c></summary>
    public Task<SFActionAck> ResumeJobAsync(
        KanbanMachineTarget target,
        string jobId,
        string feedback = "",
        bool runNow = true,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(jobId);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["job_id"] = jobId.Trim(),
            ["feedback"] = feedback ?? "",
            ["run"] = runNow
        };
        return CallAsync(target, "job.resume", SFActionAck.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>7. <c>job.revise</c></summary>
    public Task<SFActionAck> ReviseJobAsync(
        KanbanMachineTarget target,
        string jobId,
        string feedback,
        bool runNow = true,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(jobId);
        ArgumentException.ThrowIfNullOrWhiteSpace(feedback);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["job_id"] = jobId.Trim(),
            ["feedback"] = feedback.Trim(),
            ["run"] = runNow
        };
        return CallAsync(target, "job.revise", SFActionAck.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>8. <c>job.answer</c></summary>
    public Task<SFActionAck> AnswerJobAsync(
        KanbanMachineTarget target,
        string jobId,
        string text,
        bool runNow = true,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(jobId);
        ArgumentException.ThrowIfNullOrWhiteSpace(text);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["job_id"] = jobId.Trim(),
            ["text"] = text.Trim(),
            ["run"] = runNow
        };
        return CallAsync(target, "job.answer", SFActionAck.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>9. <c>policy.pause.set</c></summary>
    public Task<SFActionAck> SetPauseAsync(
        KanbanMachineTarget target,
        bool paused,
        bool all = false,
        string? project = null,
        string? jobId = null,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["paused"] = paused
        };
        if (all)
            args["all"] = true;
        if (!string.IsNullOrWhiteSpace(project))
            args["project"] = project.Trim();
        if (!string.IsNullOrWhiteSpace(jobId))
            args["job_id"] = jobId.Trim();
        return CallAsync(target, "policy.pause.set", SFActionAck.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>10. <c>policy.auto_merge.set</c></summary>
    public Task<SFActionAck> SetAutoMergeAsync(
        KanbanMachineTarget target,
        bool enabled,
        bool all = false,
        string? project = null,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["enabled"] = enabled
        };
        if (all)
            args["all"] = true;
        if (!string.IsNullOrWhiteSpace(project))
            args["project"] = project.Trim();
        return CallAsync(target, "policy.auto_merge.set", SFActionAck.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>11. <c>policy.full_auto.set</c></summary>
    public Task<SFActionAck> SetFullAutoAsync(
        KanbanMachineTarget target,
        string project,
        bool enabled,
        string? branch = null,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(project);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["project"] = project.Trim(),
            ["enabled"] = enabled
        };
        if (!string.IsNullOrWhiteSpace(branch))
            args["branch"] = branch.Trim();
        return CallAsync(target, "policy.full_auto.set", SFActionAck.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>12. <c>policy.branch.set</c></summary>
    public Task<SFActionAck> SetProjectBranchAsync(
        KanbanMachineTarget target,
        string project,
        string branch,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(project);
        ArgumentException.ThrowIfNullOrWhiteSpace(branch);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["project"] = project.Trim(),
            ["branch"] = branch.Trim()
        };
        return CallAsync(target, "policy.branch.set", SFActionAck.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>13. <c>policy.qa.set</c></summary>
    public Task<SFActionAck> SetQaPolicyAsync(
        KanbanMachineTarget target,
        string project,
        bool bugHunt,
        bool webHealth,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(project);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["project"] = project.Trim(),
            ["bug_hunt"] = bugHunt,
            ["web_health"] = webHealth
        };
        return CallAsync(target, "policy.qa.set", SFActionAck.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>14. <c>qa.run</c></summary>
    public Task<SFActionAck> RunQaAsync(
        KanbanMachineTarget target,
        string project,
        bool staticOnly = false,
        bool createKanban = true,
        bool createJobs = false,
        bool runAsync = true,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(project);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["project"] = project.Trim(),
            ["static_only"] = staticOnly,
            ["create_kanban"] = createKanban,
            ["create_jobs"] = createJobs,
            ["async"] = runAsync
        };
        return CallAsync(target, "qa.run", SFActionAck.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>15. <c>qa.report</c> (with fallback to <c>qa.show</c> if daemon aliases it as <c>qa.show</c>).</summary>
    public async Task<JsonElement> GetQaReportAsync(
        KanbanMachineTarget target,
        string runId,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(runId);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal) { ["run_id"] = runId.Trim() };
        try
        {
            return await CallDataElementAsync(target, "qa.report", args, timeoutSeconds, cancellation)
                .ConfigureAwait(false);
        }
        catch (SoftwareFactoryException ex) when (IsUnknownMethodError(ex, "qa.report"))
        {
            return await CallDataElementAsync(target, "qa.show", args, timeoutSeconds, cancellation)
                .ConfigureAwait(false);
        }
    }

    public async Task<string> GetQaReportJsonAsync(
        KanbanMachineTarget target,
        string runId,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        var element = await GetQaReportAsync(target, runId, timeoutSeconds, cancellation).ConfigureAwait(false);
        return JsonSerializer.Serialize(element, PrettyJsonOptions);
    }

    /// <summary>16. <c>bugs.report</c></summary>
    public Task<SFActionAck> ReportBugAsync(
        KanbanMachineTarget target,
        SFBugReportDraft draft,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentNullException.ThrowIfNull(draft);
        ArgumentException.ThrowIfNullOrWhiteSpace(draft.Project);
        ArgumentException.ThrowIfNullOrWhiteSpace(draft.Title);

        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["project"] = draft.Project.Trim(),
            ["title"] = draft.Title.Trim(),
            ["observed"] = (draft.Observed ?? "").Trim(),
            ["expected"] = (draft.Expected ?? "").Trim(),
            ["severity"] = string.IsNullOrWhiteSpace(draft.Severity) ? "high" : draft.Severity.Trim(),
            ["category"] = string.IsNullOrWhiteSpace(draft.Category) ? "logic" : draft.Category.Trim(),
            ["file"] = (draft.File ?? "").Trim(),
            ["guardrail"] = (draft.Guardrail ?? "").Trim(),
            ["submit_job"] = draft.SubmitJob,
            ["run"] = draft.SubmitJob
        };
        return CallAsync(target, "bugs.report", SFActionAck.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>17. <c>bugs.resolve</c></summary>
    public Task<SFBugItem> ResolveBugAsync(
        KanbanMachineTarget target,
        string bugId,
        string status = "fixed",
        string? guardrail = null,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(bugId);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["bug_id"] = bugId.Trim(),
            ["status"] = string.IsNullOrWhiteSpace(status) ? "fixed" : status.Trim()
        };
        if (!string.IsNullOrWhiteSpace(guardrail))
            args["guardrail"] = guardrail.Trim();
        return CallAsync(target, "bugs.resolve", SFBugItem.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>18. <c>policy.unblock.set</c></summary>
    public Task<SFUnblockPolicy> SetUnblockPolicyAsync(
        KanbanMachineTarget target,
        SFUnblockPolicy policy,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentNullException.ThrowIfNull(policy);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["enabled"] = policy.Enabled,
            ["auto_fix_sf"] = policy.AutoFixSf,
            ["max_attempts_per_job"] = policy.MaxAttemptsPerJob,
            ["cooldown_seconds"] = policy.CooldownSeconds,
            ["max_parallel"] = policy.MaxParallel
        };
        return CallAsync(target, "policy.unblock.set", SFUnblockPolicy.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>19. <c>unblock.run</c></summary>
    public Task<SFActionAck> RunUnblockAsync(
        KanbanMachineTarget target,
        string? jobId = null,
        bool force = false,
        bool runAsync = true,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["force"] = force,
            ["async"] = runAsync
        };
        if (!string.IsNullOrWhiteSpace(jobId))
            args["job_id"] = jobId.Trim();
        return CallAsync(target, "unblock.run", SFActionAck.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>20. <c>unblock.show</c></summary>
    public Task<JsonElement> ShowUnblockAsync(
        KanbanMachineTarget target,
        string runId,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(runId);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal) { ["run_id"] = runId.Trim() };
        return CallDataElementAsync(target, "unblock.show", args, timeoutSeconds, cancellation);
    }

    public async Task<string> ShowUnblockJsonAsync(
        KanbanMachineTarget target,
        string runId,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        var element = await ShowUnblockAsync(target, runId, timeoutSeconds, cancellation).ConfigureAwait(false);
        return JsonSerializer.Serialize(element, PrettyJsonOptions);
    }

    /// <summary>21. <c>merge_queue.cancel</c></summary>
    public Task<SFActionAck> CancelMergeQueueAsync(
        KanbanMachineTarget target,
        string slug,
        int prNumber,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default) =>
        CancelMergeQueueAsync(target, slug, [prNumber], timeoutSeconds, cancellation);

    public Task<SFActionAck> CancelMergeQueueAsync(
        KanbanMachineTarget target,
        string slug,
        IReadOnlyList<int> prNumbers,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(slug);
        ArgumentNullException.ThrowIfNull(prNumbers);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["slug"] = slug.Trim(),
            ["numbers"] = prNumbers
        };
        return CallAsync(target, "merge_queue.cancel", SFActionAck.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>22. <c>memory.list</c></summary>
    public Task<SFMemoryResponse> ListMemoryAsync(
        KanbanMachineTarget target,
        string project,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(project);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal) { ["project"] = project.Trim() };
        return CallAsync(target, "memory.list", SFMemoryResponse.FromJson, args, timeoutSeconds, cancellation);
    }

    /// <summary>23. <c>design.show</c></summary>
    public Task<SFDesignResponse> ShowDesignAsync(
        KanbanMachineTarget target,
        string project,
        int timeoutSeconds = 30,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(project);
        var args = new Dictionary<string, object?>(StringComparer.Ordinal) { ["project"] = project.Trim() };
        return CallAsync(target, "design.show", SFDesignResponse.FromJson, args, timeoutSeconds, cancellation);
    }

    private static bool IsUnknownMethodError(SoftwareFactoryException ex, string method) =>
        ex.Kind == SoftwareFactoryErrorKind.RpcFailed &&
        ex.Message.Contains(method, StringComparison.OrdinalIgnoreCase) &&
        (ex.Message.Contains("unknown", StringComparison.OrdinalIgnoreCase) ||
         ex.Message.Contains("unsupported", StringComparison.OrdinalIgnoreCase) ||
         ex.Message.Contains("inconnu", StringComparison.OrdinalIgnoreCase));
}
