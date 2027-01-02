using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Terminal;
using Termiable.Core.Workspace;

namespace Termiable.Core.Chatable;

public sealed record ChatableTurnRequest(
    ChatableAgentKind Agent,
    string Prompt,
    ExecutionLocation Location,
    IReadOnlyList<SshConnection> Connections,
    string? ConversationId = null,
    Guid? TabId = null,
    IReadOnlyList<string>? ImagePaths = null,
    string? Model = null,
    string? Effort = null,
    string? RunId = null,
    long ResumeOffset = 0,
    string InitialResponseText = "",
    IReadOnlyDictionary<string, string?>? ExtraEnvironment = null,
    IReadOnlyList<string>? AdditionalDirectories = null)
{
    /// <summary>For a Windows folder, the WSL distribution whose agent must be used; <c>null</c> = Windows, else WSL.</summary>
    public string? RuntimeDistribution { get; init; }

    /// <summary>
    /// Creates a re-attach request from a persisted <see cref="ChatableRemoteRunRef"/> after an app restart or tab reload.
    /// </summary>
    public static ChatableTurnRequest ForRemoteReattach(
        ChatableRemoteRunRef remoteRun,
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        string? conversationId = null,
        Guid? tabId = null,
        string? model = null,
        string? effort = null,
        string initialResponseText = "") =>
        new(
            Agent: remoteRun.Agent,
            Prompt: "",
            Location: location,
            Connections: connections,
            ConversationId: conversationId,
            TabId: tabId,
            ImagePaths: null,
            Model: model,
            Effort: effort,
            RunId: remoteRun.RunId,
            ResumeOffset: Math.Max(0, remoteRun.StdoutOffset),
            InitialResponseText: initialResponseText);
}

public sealed record ChatableTurnResult(
    string? ConversationId,
    string ResponseText,
    ChatableUsageSummary? Usage,
    IReadOnlyList<ChatableQuestionPrompt> PromptChoices)
{
    /// <summary>The last message of the turn: <see cref="ResponseText"/> without what the agent said between its tools.</summary>
    public string Conclusion { get; init; } = ResponseText;
}

public abstract record ChatableStreamUpdate
{
    public sealed record ConversationId(string Id) : ChatableStreamUpdate;
    public sealed record TextDelta(string Delta) : ChatableStreamUpdate;
    public sealed record Activity(string? Label) : ChatableStreamUpdate;
    /// <summary>Transient 6-line live tool stdout tail (shown only during active turn, cleared on turn completion).</summary>
    public sealed record LiveOutput(string? Preview) : ChatableStreamUpdate;
    public sealed record ActivityLog(string Entry) : ChatableStreamUpdate;
    public sealed record Usage(ChatableUsageSummary Summary) : ChatableStreamUpdate;
    public sealed record QuestionPrompts(IReadOnlyList<ChatableQuestionPrompt> Prompts) : ChatableStreamUpdate;
    /// <summary>Said first: where the agent runs, <c>null</c> being the machine of the folder itself.</summary>
    public sealed record RuntimeResolved(string? Distribution) : ChatableStreamUpdate;
    /// <summary>The model that really answers, for the agents that tell it.</summary>
    public sealed record Model(string Id) : ChatableStreamUpdate;
    public sealed record RemoteRunStarted(string RunId) : ChatableStreamUpdate;
    public sealed record RemoteRunProgress(string RunId, long StdoutOffset) : ChatableStreamUpdate;
}

public abstract record ChatableTurnOutcome
{
    public sealed record Succeeded(ChatableTurnResult Result) : ChatableTurnOutcome;
    public sealed record Failed(string ErrorMessage) : ChatableTurnOutcome;
    public sealed record Cancelled() : ChatableTurnOutcome;
}

public interface IChatableTurnHandle
{
    Task<ChatableTurnOutcome> Completion { get; }
    bool IsCancelled { get; }
    bool IsDetached { get; }

    /// <summary>Cancels the active turn, terminating the local subprocess or remote SSH process group.</summary>
    void Cancel();

    /// <summary>
    /// Detaches the local viewer without killing an in-flight detached remote SSH run
    /// (e.g. when closing the app or sleeping), allowing seamless re-attach from <c>stdoutOffset</c>.
    /// For local/WSL turns where no remote daemon exists, falls back to <see cref="Cancel"/>.
    /// </summary>
    void Detach();
}

/// <summary>
/// Executes streaming NDJSON turns for <c>agy</c>, <c>claude</c>, <c>codex</c>, <c>opencode</c>, and <c>pi</c> across
/// Local (Windows &amp; Linux), WSL, and SSH (with detached <c>os.setsid()</c> remote runner &amp; auto-reconnect).
/// </summary>
public sealed partial class ChatableAgentClient
{
    private readonly IReadOnlyList<int> reconnectDelaySeconds;

    public ChatableAgentClient(IReadOnlyList<int>? reconnectDelaySeconds = null)
    {
        this.reconnectDelaySeconds = reconnectDelaySeconds is { Count: > 0 }
            ? reconnectDelaySeconds
            : [1, 2, 4, 8, 15];
    }

    public IChatableTurnHandle StartTurn(
        ChatableTurnRequest request,
        Action<ChatableStreamUpdate> onUpdate,
        Action<ChatableTurnOutcome>? onComplete = null)
    {
        var handle = new TurnHandle(isRemoteSsh: request.Location.Kind == HostKind.Ssh);
        var task = Task.Run(async () =>
        {
            ChatableTurnOutcome outcome;
            try
            {
                outcome = await ExecuteTurnCoreAsync(request, handle, onUpdate).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                outcome = new ChatableTurnOutcome.Cancelled();
            }
            catch (Exception ex)
            {
                outcome = handle.IsStopped
                    ? new ChatableTurnOutcome.Cancelled()
                    : new ChatableTurnOutcome.Failed(ex.Message);
            }
            finally
            {
                // Always clear transient live tool output when a turn ends.
                try { onUpdate(new ChatableStreamUpdate.LiveOutput(null)); } catch { /* listener disposed */ }
                handle.MarkFinished();
            }

            onComplete?.Invoke(outcome);
            return outcome;
        });

        handle.AttachCompletion(task);
        return handle;
    }

    public Task<ChatableTurnOutcome> RunTurnAsync(
        ChatableTurnRequest request,
        Action<ChatableStreamUpdate> onUpdate,
        CancellationToken cancellation = default)
    {
        var handle = StartTurn(request, onUpdate);
        if (cancellation.CanBeCanceled)
        {
            var reg = cancellation.Register(() => handle.Cancel());
            return handle.Completion.ContinueWith(t =>
            {
                reg.Dispose();
                return t.GetAwaiter().GetResult();
            }, TaskScheduler.Default);
        }
        return handle.Completion;
    }

    // -------------------------------------------------------------------------
    // "Reprendre dans un terminal" Command Builder
    // -------------------------------------------------------------------------

    /// <summary>
    /// Builds the interactive shell command string to resume an agent conversation for the
    /// "Reprendre dans un terminal" button across Windows PowerShell and Linux/WSL/SSH POSIX shells.
    /// </summary>
    public static string BuildResumeTerminalCommand(string agent, string conversationId, string directory)
    {
        var usesPowerShell = LooksLikeWindowsPath(directory) ||
                             (OperatingSystem.IsWindows() &&
                              !directory.StartsWith('/') &&
                              !directory.StartsWith("~/", StringComparison.Ordinal) &&
                              directory != "~");
        return BuildResumeTerminalCommand(agent, conversationId, directory, usesPowerShell);
    }

    public static string BuildResumeTerminalCommand(
        string agent,
        string conversationId,
        ExecutionLocation location) =>
        BuildResumeTerminalCommand(
            agent, conversationId,
            location.Kind == HostKind.Wsl ? WslPaths.ToWslPath(location.Directory) : location.Directory,
            usesPowerShell: location.UsesWindowsPaths);

    public static string BuildResumeTerminalCommand(
        string agent,
        string conversationId,
        string directory,
        bool usesPowerShell)
    {
        var kind = ChatableAgentExtensions.ParseAgent(agent);
        var cleanId = conversationId?.Trim() ?? "";
        var cleanDir = directory?.Trim() ?? "";

        if (usesPowerShell)
        {
            var expandedDir = cleanDir.Length > 0 ? AppChannel.ExpandHome(cleanDir) : "";
            var cdPart = expandedDir.Length > 0 ? $"Set-Location -LiteralPath {PowerShellQuote(expandedDir)}; " : "";
            var agentCmd = (kind, cleanId.Length > 0) switch
            {
                (ChatableAgentKind.Codex, true) =>
                    expandedDir.Length > 0
                        ? $"codex resume {PowerShellQuote(cleanId)} --cd {PowerShellQuote(expandedDir)}"
                        : $"codex resume {PowerShellQuote(cleanId)}",
                (ChatableAgentKind.Claude, true) => $"claude --resume {PowerShellQuote(cleanId)}",
                (ChatableAgentKind.Agy, true) => $"agy --resume {PowerShellQuote(cleanId)}",
                (ChatableAgentKind.OpenCode or ChatableAgentKind.Pi, true) => $"{kind.ToWireName()} --session {PowerShellQuote(cleanId)}",
                _ => kind.ToWireName()
            };
            return cdPart + agentCmd;
        }
        else
        {
            var cdPart = cleanDir.Length > 0 ? $"cd {Posix.Path(cleanDir)} && " : "";
            var agentCmd = (kind, cleanId.Length > 0) switch
            {
                (ChatableAgentKind.Codex, true) =>
                    cleanDir.Length > 0
                        ? $"codex resume {Posix.Quote(cleanId)} --cd {Posix.Path(cleanDir)}"
                        : $"codex resume {Posix.Quote(cleanId)}",
                (ChatableAgentKind.Claude, true) => $"claude --resume {Posix.Quote(cleanId)}",
                (ChatableAgentKind.Agy, true) => $"agy --resume {Posix.Quote(cleanId)}",
                (ChatableAgentKind.OpenCode or ChatableAgentKind.Pi, true) => $"{kind.ToWireName()} --session {Posix.Quote(cleanId)}",
                _ => kind.ToWireName()
            };
            return cdPart + agentCmd;
        }
    }

    private static string PowerShellQuote(string value) =>
        "'" + value.Replace("'", "''", StringComparison.Ordinal) + "'";

    private static bool LooksLikeWindowsPath(string? path) =>
        !string.IsNullOrEmpty(path) &&
        ((path.Length >= 2 && char.IsAsciiLetter(path[0]) && path[1] == ':') ||
         path.StartsWith(@"\\", StringComparison.Ordinal));

    // -------------------------------------------------------------------------
    // CLI Argument Construction
    // -------------------------------------------------------------------------

    public static string BuildPromptWithImageContext(
        string prompt,
        IReadOnlyList<string> imagePaths,
        ChatableAgentKind agent)
    {
        var valid = imagePaths.Where(p => !string.IsNullOrWhiteSpace(p)).Select(p => p.Trim()).ToArray();
        if (valid.Length == 0)
            return prompt;

        var trimmed = prompt.Trim();
        var effectivePrompt = trimmed.Length == 0 ? "Analyze the attached image." : trimmed;
        // These take the images as arguments.
        if (agent is ChatableAgentKind.Codex or ChatableAgentKind.OpenCode or ChatableAgentKind.Pi)
            return effectivePrompt;

        var list = string.Join('\n', valid.Select(p => $"- {p}"));
        return $"[Attached user image(s) — read/inspect these files directly:]\n{list}\n\n{effectivePrompt}";
    }

    public static (IReadOnlyList<string> Arguments, string? StdinPrompt) BuildCliInvocation(
        ChatableAgentKind agent,
        string prompt,
        string directory,
        string? conversationId,
        IReadOnlyList<string> hostImagePaths,
        string? model,
        string? effort,
        bool posixPaths,
        IReadOnlyList<string>? additionalDirectories = null)
    {
        var cid = string.IsNullOrWhiteSpace(conversationId) ? null : conversationId.Trim();
        var validModel = string.IsNullOrWhiteSpace(model) ? null : model.Trim();
        var validEffort = string.IsNullOrWhiteSpace(effort) ? null : effort.Trim();
        var validImages = hostImagePaths.Where(p => !string.IsNullOrWhiteSpace(p)).Select(p => p.Trim()).ToArray();

        var dirComparer = posixPaths
            ? StringComparer.Ordinal
            : (OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal);
        var addDirs = validImages
            .Select(p => posixPaths ? PosixDirName(p) : (Path.GetDirectoryName(p) ?? ""))
            .Concat(additionalDirectories ?? [])
            .Where(d => !string.IsNullOrWhiteSpace(d))
            .Select(d => d.Trim())
            .Distinct(dirComparer)
            .OrderBy(d => d, StringComparer.Ordinal)
            .ToArray();

        var finalPrompt = BuildPromptWithImageContext(prompt, validImages, agent);

        switch (agent)
        {
            case ChatableAgentKind.Agy:
            {
                var args = new List<string> { "--output-format", "stream-json" };
                if (cid is not null) args.AddRange(["--resume", cid]);
                if (validModel is not null) args.AddRange(["--model", validModel]);
                if (validEffort is not null) args.AddRange(["--effort", validEffort]);
                foreach (var dir in addDirs)
                    args.AddRange(["--add-dir", dir]);
                args.AddRange(["-p", finalPrompt]);
                return (args, null);
            }

            case ChatableAgentKind.Claude:
            {
                var args = new List<string>
                {
                    "-p",
                    "--output-format", "stream-json",
                    "--verbose",
                    "--include-partial-messages"
                };
                if (cid is not null) args.AddRange(["--resume", cid]);
                if (validModel is not null) args.AddRange(["--model", validModel]);
                if (validEffort is not null) args.AddRange(["--effort", validEffort]);
                foreach (var dir in addDirs)
                    args.AddRange(["--add-dir", dir]);
                args.AddRange(["--", finalPrompt]);
                return (args, null);
            }

            case ChatableAgentKind.OpenCode:
            {
                var args = new List<string> { "run", "--format", "json", "--auto" };
                if (cid is not null) args.AddRange(["--session", cid]);
                if (validModel is not null)
                {
                    // OpenCode writes the effort after the model.
                    var modelSpec = validEffort is not null && !validModel.Contains('#') ? $"{validModel}#{validEffort}" : validModel;
                    args.AddRange(["--model", modelSpec]);
                }
                foreach (var img in validImages)
                    args.AddRange(["--file", img]);
                // As an argument, OpenCode would put a message holding spaces between quotes, and escape its own.
                return (args, finalPrompt);
            }

            case ChatableAgentKind.Pi:
            {
                var args = new List<string> { "--mode", "json", "-p" };
                if (cid is not null) args.AddRange(["--session", cid]);
                if (validModel is not null) args.AddRange(["--model", validModel]);
                if (validEffort is not null) args.AddRange(["--thinking", validEffort]);
                args.AddRange(validImages.Select(static img => "@" + img));
                // As an argument, Pi would take a message starting with « @ » for a file.
                return (args, finalPrompt);
            }

            case ChatableAgentKind.Codex:
            default:
            {
                var args = new List<string>();
                if (cid is not null)
                {
                    args.AddRange(["exec", "resume", cid, "--json", "--skip-git-repo-check"]);
                }
                else
                {
                    var targetDir = posixPaths ? directory : AppChannel.ExpandHome(directory);
                    args.AddRange(["exec", "--json", "--skip-git-repo-check"]);
                    // On WSL & SSH, the wrapper shell already runs `cd "$HOME/..."` before `exec codex`;
                    // omit literal `-C ~/...` which Codex does not tilde-expand on POSIX.
                    if (!string.IsNullOrWhiteSpace(targetDir) &&
                        !(posixPaths && (targetDir == "~" || targetDir.StartsWith("~/", StringComparison.Ordinal))))
                    {
                        args.AddRange(["-C", targetDir]);
                    }
                }
                if (validModel is not null)
                    args.AddRange(["-m", validModel]);
                if (validEffort is not null)
                    args.AddRange(["-c", $"model_reasoning_effort=\"{validEffort}\""]);
                foreach (var img in validImages)
                    args.AddRange(["-i", img]);
                args.Add("-");
                return (args, finalPrompt);
            }
        }
    }

    private static string PosixDirName(string path)
    {
        var idx = path.LastIndexOf('/');
        return idx <= 0 ? (path.StartsWith('/') ? "/" : "") : path[..idx];
    }

    public static string ConvertWindowsPathToWslMount(string path) =>
        WslPaths.ToWslPath(path);

    // -------------------------------------------------------------------------
    // Local, WSL, and Detached Remote SSH Turn Execution
    // -------------------------------------------------------------------------

    private async Task<ChatableTurnOutcome> ExecuteTurnCoreAsync(
        ChatableTurnRequest request,
        TurnHandle handle,
        Action<ChatableStreamUpdate> onUpdate)
    {
        var accumulator = new StreamAccumulator(
            request.Agent,
            request.ConversationId,
            request.InitialResponseText,
            onUpdate);

        var runtime = await ChatableAgentRuntime.ResolveAsync(
            request.Agent, request.Location, request.RuntimeDistribution, cancellation: handle.ProcessToken).ConfigureAwait(false);
        if (runtime.Error is not null)
            return new ChatableTurnOutcome.Failed(runtime.Error);
        onUpdate(new ChatableStreamUpdate.RuntimeResolved(runtime.Location.Distribution));

        return runtime.Location.Kind switch
        {
            HostKind.Ssh => await RunRemoteSshTurnAsync(request, handle, accumulator, onUpdate).ConfigureAwait(false),
            HostKind.Wsl => await RunWslTurnAsync(request, runtime, handle, accumulator).ConfigureAwait(false),
            _ => await RunLocalTurnAsync(request, handle, accumulator, onUpdate).ConfigureAwait(false)
        };
    }

    private static async Task<ChatableTurnOutcome> RunLocalTurnAsync(
        ChatableTurnRequest request,
        TurnHandle handle,
        StreamAccumulator accumulator,
        Action<ChatableStreamUpdate> onUpdate)
    {
        var agentName = request.Agent.ToWireName();
        var rawExe = Executable.TryFind(agentName);
        if (rawExe is null)
            return new ChatableTurnOutcome.Failed($"Command `{agentName}` is unavailable. Install it or add it to PATH.");

        var workDir = Path.GetFullPath(AppChannel.ExpandHome(request.Location.Directory));
        if (!Directory.Exists(workDir))
            return new ChatableTurnOutcome.Failed($"Folder not found: {request.Location.Directory}");

        var (cliArgs, stdinPrompt) = BuildCliInvocation(
            request.Agent,
            request.Prompt,
            workDir,
            request.ConversationId,
            request.ImagePaths ?? [],
            request.Model,
            request.Effort,
            posixPaths: !OperatingSystem.IsWindows(),
            additionalDirectories: request.AdditionalDirectories);

        var (resolvedExe, finalArgs) = NpmShim.Resolve(rawExe, cliArgs);

        var env = new Dictionary<string, string?>(StringComparer.Ordinal)
        {
            ["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        };
        if (OperatingSystem.IsLinux() &&
            string.IsNullOrEmpty(Environment.GetEnvironmentVariable("AGY_CLI_FORCE_FILE_TOKEN_STORAGE")))
        {
            env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1";
        }
        if (request.ExtraEnvironment is not null)
        {
            foreach (var (key, val) in request.ExtraEnvironment)
                env[key] = val;
        }

        var cmd = new ConsoleCommand(resolvedExe, finalArgs, workDir, env);
        var stdinBytes = stdinPrompt is not null ? Encoding.UTF8.GetBytes(stdinPrompt) : null;

        var (exitCode, stderrText, stopped) = await StreamProcessLinesAsync(
            cmd,
            stdinBytes,
            handle,
            lineBytes => accumulator.HandleLine(lineBytes)).ConfigureAwait(false);

        if (stopped || handle.IsStopped)
            return new ChatableTurnOutcome.Cancelled();

        var outcome = accumulator.Finish(exitCode, stderrText);
        if (request.Agent == ChatableAgentKind.Codex &&
            outcome is ChatableTurnOutcome.Succeeded ok &&
            !string.IsNullOrWhiteSpace(ok.Result.ConversationId) &&
            CodexSessionUsageReader.LatestContextUsage(ok.Result.ConversationId) is { } exactUsage)
        {
            var refined = ok.Result.Usage is { } existing ? exactUsage.MergingMetadata(existing) : exactUsage;
            onUpdate(new ChatableStreamUpdate.Usage(refined));
            return new ChatableTurnOutcome.Succeeded(ok.Result with { Usage = refined });
        }
        return outcome;
    }

    // -------------------------------------------------------------------------
    // Detached Remote SSH Runner (~/.local/state/termish/chatable-runs/<runId>/)
    // -------------------------------------------------------------------------

    public sealed record RemoteRunDoneSentinel(int ExitCode, string Stderr, bool Missing);

    public static RemoteRunDoneSentinel? TryParseRemoteDoneSentinel(ReadOnlySpan<byte> lineBytes)
    {
        if (lineBytes.IsEmpty || lineBytes[0] != (byte)'{')
            return null;

        try
        {
            using var doc = JsonDocument.Parse(lineBytes.ToArray());
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object ||
                !root.TryGetProperty("__termia_remote_run_done__", out var marker) ||
                marker.ValueKind != JsonValueKind.True)
            {
                return null;
            }

            var exitCode = root.TryGetProperty("exit_code", out var ecEl) && ecEl.TryGetInt32(out var ec) ? ec : 0;
            var stderr = root.TryGetProperty("stderr", out var errEl) && errEl.ValueKind == JsonValueKind.String
                ? (errEl.GetString() ?? "").Trim()
                : "";
            var missing = root.TryGetProperty("missing", out var mEl) && mEl.ValueKind == JsonValueKind.True;
            return new RemoteRunDoneSentinel(exitCode, stderr, missing);
        }
        catch
        {
            return null;
        }
    }

    public static string BuildRemoteCancelCommand(string runId)
    {
        const string cancelScript = """
            import json, os, re, signal, sys, time
            run_id = sys.argv[1]
            if not re.fullmatch(r"[a-z0-9-]+", run_id):
                raise SystemExit(0)
            run_dir = os.path.join(os.path.expanduser("~/.local/state/termish/chatable-runs"), run_id)
            meta_path = os.path.join(run_dir, "meta.json")
            done_path = os.path.join(run_dir, "done.json")
            if not os.path.isfile(meta_path):
                raise SystemExit(0)
            try:
                meta = json.load(open(meta_path, "r", encoding="utf-8"))
                pgid = int(meta.get("pgid") or 0)
                pid = int(meta.get("pid") or 0)
            except Exception:
                raise SystemExit(0)
            def kill_target(sig):
                if pgid > 1:
                    try:
                        os.killpg(pgid, sig)
                        return
                    except OSError:
                        pass
                if pid > 1:
                    try:
                        os.kill(pid, sig)
                    except OSError:
                        pass
            kill_target(signal.SIGTERM)
            deadline = time.time() + 1.0
            while time.time() < deadline and not os.path.isfile(done_path):
                if pid > 1:
                    try:
                        os.kill(pid, 0)
                    except OSError:
                        break
                time.sleep(0.05)
            if not os.path.isfile(done_path):
                kill_target(signal.SIGKILL)
                try:
                    tmp = done_path + ".tmp"
                    with open(tmp, "w", encoding="utf-8") as f:
                        json.dump({"exit_code": 143, "cancelled": True, "finished_at": time.time()}, f)
                    os.replace(tmp, done_path)
                except OSError:
                    pass
            """;

        return ExecutionLocation.RemotePathExport + Posix.Command(["python3", "-c", cancelScript, runId]);
    }

    public static string BuildRemoteDetachedCommand(
        ChatableTurnRequest request,
        IReadOnlyList<string> remoteImagePaths,
        string runId,
        long offset,
        bool attachOnly)
    {
        var cid = request.ConversationId?.Trim() ?? "";
        var model = request.Model?.Trim() ?? "";
        var effort = request.Effort?.Trim() ?? "";
        var imagesJson = JsonSerializer.Serialize(remoteImagePaths);
        var mode = attachOnly ? "attach" : "start";

        var workerEncoded = Convert.ToBase64String(Encoding.UTF8.GetBytes(DetachedRemoteWorkerPy));
        var envPrefix =
            ExecutionLocation.RemotePathExport +
            "export AGY_CLI_DISABLE_AUTO_UPDATE=true AGY_CLI_FORCE_FILE_TOKEN_STORAGE=\"${AGY_CLI_FORCE_FILE_TOKEN_STORAGE:-1}\"; ";

        return envPrefix + Posix.Command([
            "python3", "-c", DetachedRemoteLauncherPy,
            request.Agent.ToWireName(),
            request.Location.Directory,
            cid,
            imagesJson,
            model,
            effort,
            runId,
            Math.Max(0, offset).ToString(CultureInfo.InvariantCulture),
            mode,
            workerEncoded
        ]);
    }

    private const string DetachedRemoteWorkerPy = """
        import json, os, signal, subprocess, sys, time
        try:
            os.setsid()
        except OSError:
            pass
        run_dir = sys.argv[1]
        cfg = json.load(open(os.path.join(run_dir, "config.json"), "r", encoding="utf-8"))
        prompt = open(os.path.join(run_dir, "prompt.txt"), "r", encoding="utf-8").read()
        agent, exe, target = cfg["agent"], cfg["exe"], cfg["target"]
        cid, images, add_dirs = cfg["cid"], cfg["images"], cfg["add_dirs"]
        model, effort = cfg["model"], cfg["effort"]
        os.chdir(target)
        if agent == "agy":
            argv = [exe, "--output-format", "stream-json"]
            if cid:
                argv += ["--resume", cid]
            if model:
                argv += ["--model", model]
            if effort:
                argv += ["--effort", effort]
            for d in add_dirs:
                argv += ["--add-dir", d]
            argv += ["-p", prompt]
            use_stdin = False
        elif agent == "claude":
            argv = [exe, "-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages"]
            if cid:
                argv += ["--resume", cid]
            if model:
                argv += ["--model", model]
            if effort:
                argv += ["--effort", effort]
            for d in add_dirs:
                argv += ["--add-dir", d]
            argv += ["--", prompt]
            use_stdin = False
        elif agent == "codex":
            if cid:
                argv = [exe, "exec", "resume", cid, "--json", "--skip-git-repo-check"]
            else:
                argv = [exe, "exec", "--json", "--skip-git-repo-check", "-C", target]
            if model:
                argv += ["-m", model]
            if effort:
                argv += ["-c", f'model_reasoning_effort="{effort}"']
            for img in images:
                argv += ["-i", img]
            argv.append("-")
            use_stdin = True
        elif agent == "opencode":
            argv = [exe, "run", "--format", "json", "--auto"]
            if cid:
                argv += ["--session", cid]
            if model:
                argv += ["--model", f"{model}#{effort}" if effort and "#" not in model else model]
            for img in images:
                argv += ["--file", img]
            use_stdin = True
        elif agent == "pi":
            argv = [exe, "--mode", "json", "-p"]
            if cid:
                argv += ["--session", cid]
            if model:
                argv += ["--model", model]
            if effort:
                argv += ["--thinking", effort]
            argv += ["@" + img for img in images]
            use_stdin = True
        else:
            raise SystemExit(2)

        out_f = open(os.path.join(run_dir, "stdout.jsonl"), "ab", buffering=0)
        err_f = open(os.path.join(run_dir, "stderr.log"), "ab", buffering=0)
        proc = None

        def write_done(rc, cancelled=False):
            tmp = os.path.join(run_dir, "done.json.tmp")
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump({"exit_code": int(rc), "cancelled": bool(cancelled), "finished_at": time.time()}, f)
            os.replace(tmp, os.path.join(run_dir, "done.json"))

        def on_term(_signum, _frame):
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            write_done(143, cancelled=True)
            if proc is not None and proc.poll() is None:
                try:
                    os.killpg(os.getpgrp(), signal.SIGTERM)
                except OSError:
                    try: proc.terminate()
                    except OSError: pass
            os._exit(143)

        signal.signal(signal.SIGTERM, on_term)
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        try:
            if use_stdin:
                proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=out_f, stderr=err_f)
            else:
                proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=out_f, stderr=err_f)
            meta_tmp = os.path.join(run_dir, "meta.json.tmp")
            with open(meta_tmp, "w", encoding="utf-8") as f:
                json.dump({"pid": os.getpid(), "child_pid": proc.pid, "pgid": os.getpgrp(), "started_at": time.time()}, f)
            os.replace(meta_tmp, os.path.join(run_dir, "meta.json"))
            if use_stdin and proc.stdin is not None:
                proc.stdin.write(prompt.encode("utf-8"))
                proc.stdin.close()
            rc = proc.wait()
            write_done(rc)
        except Exception as exc:
            err_f.write((str(exc) + "\n").encode("utf-8"))
            write_done(1)
        finally:
            out_f.close()
            err_f.close()
        """;

    private const string DetachedRemoteLauncherPy = """
        import base64, json, os, re, shutil, subprocess, sys, time
        agent, directory, cid, images_json, model, effort, run_id, offset_raw, mode, worker_b64 = sys.argv[1:11]
        if not re.fullmatch(r"[a-z0-9-]+", run_id):
            sys.stderr.write("Invalid remote run identifier.\n")
            raise SystemExit(2)
        offset = max(0, int(offset_raw))
        attach_only = (mode == "attach")
        runs_root = os.path.expanduser("~/.local/state/termish/chatable-runs")
        os.makedirs(runs_root, mode=0o700, exist_ok=True)
        run_dir = os.path.join(runs_root, run_id)

        if not attach_only:
            cutoff = time.time() - 86400
            try:
                for entry in os.scandir(runs_root):
                    if entry.name == run_id or not entry.is_dir():
                        continue
                    done_marker = os.path.join(entry.path, "done.json")
                    if os.path.isfile(done_marker) and os.path.getmtime(done_marker) < cutoff:
                        shutil.rmtree(entry.path, ignore_errors=True)
            except OSError:
                pass

        meta_path = os.path.join(run_dir, "meta.json")
        done_path = os.path.join(run_dir, "done.json")
        stdout_path = os.path.join(run_dir, "stdout.jsonl")
        stderr_path = os.path.join(run_dir, "stderr.log")
        prompt_path = os.path.join(run_dir, "prompt.txt")
        lock_path = os.path.join(run_dir, "started.lock")
        worker_path = os.path.join(run_dir, "worker.py")

        def read_stderr_tail():
            try:
                with open(stderr_path, "rb") as f:
                    f.seek(0, os.SEEK_END)
                    size = f.tell()
                    f.seek(max(0, size - 16384))
                    return f.read().decode("utf-8", errors="replace").strip()
            except OSError:
                return ""

        def emit_done(exit_code, stderr_text="", missing=False):
            payload = {
                "__termia_remote_run_done__": True,
                "exit_code": int(exit_code),
                "stderr": stderr_text,
                "missing": bool(missing),
            }
            sys.stdout.buffer.write((json.dumps(payload) + "\n").encode("utf-8"))
            sys.stdout.buffer.flush()

        if attach_only:
            if not os.path.isdir(run_dir):
                emit_done(1, "The remote agent run is no longer present on this host.", missing=True)
                raise SystemExit(0)
        else:
            os.makedirs(run_dir, mode=0o700, exist_ok=True)
            created = False
            try:
                fd = os.open(lock_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
                os.close(fd)
                created = True
            except FileExistsError:
                created = False

            if created:
                prompt = sys.stdin.read()
                target = os.path.expanduser(directory)
                if not os.path.isdir(target):
                    shutil.rmtree(run_dir, ignore_errors=True)
                    sys.stderr.write(f"Folder not found: {target}\n")
                    raise SystemExit(1)
                exe = shutil.which(agent)
                if not exe:
                    shutil.rmtree(run_dir, ignore_errors=True)
                    sys.stderr.write(f"Command `{agent}` is unavailable on this remote host.\n")
                    raise SystemExit(127)
                images = [p for p in json.loads(images_json) if p]
                add_dirs = sorted({os.path.dirname(p) for p in images if os.path.dirname(p)})
                with open(prompt_path, "wb") as f:
                    f.write(prompt.encode("utf-8"))
                os.chmod(prompt_path, 0o600)
                open(stdout_path, "ab").close()
                open(stderr_path, "ab").close()
                config = {
                    "agent": agent,
                    "exe": exe,
                    "target": target,
                    "cid": cid,
                    "images": images,
                    "add_dirs": add_dirs,
                    "model": model,
                    "effort": effort,
                }
                config_path = os.path.join(run_dir, "config.json")
                with open(config_path, "w", encoding="utf-8") as f:
                    json.dump(config, f)
                os.chmod(config_path, 0o600)
                with open(worker_path, "wb") as f:
                    f.write(base64.b64decode(worker_b64))
                os.chmod(worker_path, 0o700)
                subprocess.Popen(
                    [sys.executable, worker_path, run_dir],
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    preexec_fn=os.setsid,
                    close_fds=True,
                )
                deadline = time.time() + 5.0
                while time.time() < deadline and not os.path.isfile(meta_path) and not os.path.isfile(done_path):
                    time.sleep(0.02)

        wait_deadline = time.time() + 5.0
        while not os.path.isfile(stdout_path) and not os.path.isfile(done_path) and time.time() < wait_deadline:
            time.sleep(0.02)

        fd = os.open(stdout_path, os.O_RDONLY) if os.path.isfile(stdout_path) else -1
        buf = b""
        pos = offset
        last_alive_check = time.time()

        def drain(final=False):
            global fd, buf, pos
            if fd < 0 and os.path.isfile(stdout_path):
                fd = os.open(stdout_path, os.O_RDONLY)
            if fd >= 0:
                while True:
                    chunk = os.pread(fd, 65536, pos)
                    if not chunk:
                        break
                    pos += len(chunk)
                    buf += chunk
                    while b"\n" in buf:
                        line, buf = buf.split(b"\n", 1)
                        sys.stdout.buffer.write(line + b"\n")
                        sys.stdout.buffer.flush()
            if final and buf:
                sys.stdout.buffer.write(buf + b"\n")
                sys.stdout.buffer.flush()
                buf = b""

        try:
            while True:
                drain(final=False)
                if os.path.isfile(done_path):
                    drain(final=True)
                    try:
                        done_info = json.load(open(done_path, "r", encoding="utf-8"))
                        rc = done_info.get("exit_code", 0)
                    except Exception:
                        rc = 0
                    emit_done(rc, read_stderr_tail())
                    raise SystemExit(0)
                now = time.time()
                if now - last_alive_check >= 1.0:
                    last_alive_check = now
                    if os.path.isfile(meta_path):
                        try:
                            pid = int(json.load(open(meta_path, "r", encoding="utf-8")).get("pid", 0))
                            if pid > 1:
                                os.kill(pid, 0)
                        except ProcessLookupError:
                            time.sleep(0.1)
                            if not os.path.isfile(done_path):
                                drain(final=True)
                                emit_done(1, read_stderr_tail() or "Remote agent worker exited unexpectedly.")
                                raise SystemExit(0)
                        except (PermissionError, ValueError, OSError):
                            pass
                time.sleep(0.05)
        except BrokenPipeError:
            raise SystemExit(0)
        finally:
            if fd >= 0:
                os.close(fd)
        """;

    private async Task<ChatableTurnOutcome> RunRemoteSshTurnAsync(
        ChatableTurnRequest request,
        TurnHandle handle,
        StreamAccumulator accumulator,
        Action<ChatableStreamUpdate> onUpdate)
    {
        SshConnection connection;
        try
        {
            connection = request.Location.Connection(request.Connections);
            _ = connection.Arguments(false);
        }
        catch (Exception ex)
        {
            return new ChatableTurnOutcome.Failed($"Invalid SSH connection: {ex.Message}");
        }

        using var reconnectMonitor = new RemoteReconnectMonitor();
        using var wakeupEvent = new SemaphoreSlim(0, int.MaxValue);
        reconnectMonitor.WakeOrNetworkChanged += _ =>
        {
            try { wakeupEvent.Release(); } catch { /* disposed */ }
        };
        handle.SetWakeup(() =>
        {
            try { wakeupEvent.Release(); } catch { /* disposed */ }
        });

        var requestedRunId = request.RunId?.Trim().ToLowerInvariant();
        var isResumingExisting = !string.IsNullOrEmpty(requestedRunId);
        var runId = isResumingExisting ? requestedRunId! : Guid.NewGuid().ToString("D").ToLowerInvariant();

        string[] remoteImages = [];
        byte[]? remotePromptBytes = null;

        if (!isResumingExisting)
        {
            if (request.ImagePaths is { Count: > 0 })
            {
                onUpdate(new ChatableStreamUpdate.Activity("Uploading image attachment…"));
                try
                {
                    remoteImages = await UploadRemoteImagesAsync(
                        request.ImagePaths,
                        connection,
                        request.TabId,
                        handle).ConfigureAwait(false);
                }
                catch (Exception ex)
                {
                    if (handle.IsStopped) return new ChatableTurnOutcome.Cancelled();
                    return new ChatableTurnOutcome.Failed($"Failed to upload image attachment: {ex.Message}");
                }
                onUpdate(new ChatableStreamUpdate.Activity(null));
                if (handle.IsStopped) return new ChatableTurnOutcome.Cancelled();
            }

            var finalPrompt = BuildPromptWithImageContext(request.Prompt, remoteImages, request.Agent);
            remotePromptBytes = Encoding.UTF8.GetBytes(finalPrompt);
        }

        onUpdate(new ChatableStreamUpdate.RemoteRunStarted(runId));
        handle.SetRemoteCancelAction(() =>
        {
            _ = Task.Run(async () =>
            {
                try
                {
                    var cancelCmd = new ConsoleCommand(
                        ExecutionLocation.SshExe,
                        [.. connection.Arguments(false), BuildRemoteCancelCommand(runId)]);
                    await CommandRunner.Execute(cancelCmd, seconds: 8).ConfigureAwait(false);
                }
                catch
                {
                    // Best-effort remote process group cleanup.
                }
            });
        });

        var confirmedOffset = Math.Max(0, request.ResumeOffset);
        var remoteStarted = isResumingExisting;
        var reconnectAttempt = 0;

        while (!handle.IsStopped)
        {
            var attachOnly = isResumingExisting || remoteStarted;
            var remoteCommand = BuildRemoteDetachedCommand(request, remoteImages, runId, confirmedOffset, attachOnly);
            var sshCmd = new ConsoleCommand(ExecutionLocation.SshExe, [.. connection.Arguments(false), remoteCommand]);
            var stdinToWrite = attachOnly ? null : remotePromptBytes;

            var attemptStartedAt = DateTimeOffset.UtcNow;
            var offsetBeforeAttempt = confirmedOffset;
            RemoteRunDoneSentinel? doneSentinel = null;

            var (exitCode, stderrText, stopped) = await StreamProcessLinesAsync(
                sshCmd,
                stdinToWrite,
                handle,
                lineBytes =>
                {
                    if (TryParseRemoteDoneSentinel(lineBytes) is { } sentinel)
                    {
                        doneSentinel = sentinel;
                        return;
                    }
                    confirmedOffset += lineBytes.Length + 1;
                    remoteStarted = true;
                    accumulator.HandleLine(lineBytes);
                    onUpdate(new ChatableStreamUpdate.RemoteRunProgress(runId, confirmedOffset));
                }).ConfigureAwait(false);

            if (stopped || handle.IsStopped)
                return new ChatableTurnOutcome.Cancelled();

            if (doneSentinel is not null)
                return accumulator.Finish(doneSentinel.ExitCode, doneSentinel.Stderr);

            var cleanSshErr = stderrText.Trim();
            if (RemoteReconnectPolicy.IsPermanentAuthOrConfigFailure(cleanSshErr))
                return new ChatableTurnOutcome.Failed(cleanSshErr);

            if (!attachOnly && exitCode is 1 or 2 or 127 && cleanSshErr.Length > 0)
                return new ChatableTurnOutcome.Failed(cleanSshErr);

            // SSH dropped while the detached setsid worker keeps running on the remote server.
            if (confirmedOffset > offsetBeforeAttempt || (DateTimeOffset.UtcNow - attemptStartedAt) >= TimeSpan.FromSeconds(5))
                reconnectAttempt = 0;

            var delaySeconds = reconnectDelaySeconds[Math.Min(reconnectAttempt, reconnectDelaySeconds.Count - 1)];
            reconnectAttempt++;
            onUpdate(new ChatableStreamUpdate.Activity($"Connection interrupted — agent still running on {connection.Name}, reconnecting…"));

            // Drain any stale wakeup permits, then sleep up to delaySeconds or wake immediately on network/sleep recovery.
            while (wakeupEvent.CurrentCount > 0)
                await wakeupEvent.WaitAsync(0).ConfigureAwait(false);

            await wakeupEvent.WaitAsync(TimeSpan.FromSeconds(delaySeconds)).ConfigureAwait(false);
        }

        return new ChatableTurnOutcome.Cancelled();
    }

    private static async Task<string[]> UploadRemoteImagesAsync(
        IReadOnlyList<string> localPaths,
        SshConnection connection,
        Guid? tabId,
        TurnHandle handle)
    {
        const string uploadScript = """
            import os, re, sys
            tab_sub, filename = sys.argv[1], sys.argv[2]
            root = os.path.expanduser("~/.local/state/termish/chatable-attachments")
            if tab_sub and re.fullmatch(r"[a-z0-9-]+", tab_sub):
                root = os.path.join(root, tab_sub)
            os.makedirs(root, mode=0o700, exist_ok=True)
            dest = os.path.join(root, filename)
            with open(dest, "wb") as f:
                f.write(sys.stdin.buffer.read())
            os.chmod(dest, 0o600)
            print(dest)
            """;

        var tabFolder = tabId?.ToString("D").ToLowerInvariant() ?? "";
        var uploaded = new List<string>(localPaths.Count);

        foreach (var rawPath in localPaths)
        {
            if (handle.IsStopped) break;
            if (string.IsNullOrWhiteSpace(rawPath)) continue;
            var full = Path.GetFullPath(AppChannel.ExpandHome(rawPath));
            if (!File.Exists(full)) continue;

            var bytes = await File.ReadAllBytesAsync(full).ConfigureAwait(false);
            if (bytes.Length == 0) continue;

            var ext = Path.GetExtension(full).TrimStart('.').ToLowerInvariant();
            if (ext.Length == 0) ext = "png";
            var remoteFilename = $"{Guid.NewGuid().ToString("D").ToLowerInvariant()}.{ext}";

            var sshCmd = new ConsoleCommand(
                ExecutionLocation.SshExe,
                [
                    .. connection.Arguments(false),
                    ExecutionLocation.RemotePathExport + Posix.Command(["python3", "-c", uploadScript, tabFolder, remoteFilename])
                ]);

            var outBytes = await CommandRunner.Run(sshCmd, bytes, seconds: 30, cancellation: handle.ProcessToken).ConfigureAwait(false);
            var remotePath = CommandRunner.Decode(outBytes).Trim();
            if (remotePath.Length > 0)
                uploaded.Add(remotePath);
        }

        return [.. uploaded];
    }

    private static async Task<(int ExitCode, string Stderr, bool Stopped)> StreamProcessLinesAsync(
        ConsoleCommand command,
        byte[]? stdinBytes,
        TurnHandle handle,
        Action<ReadOnlySpan<byte>> onStdoutLine)
    {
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
            foreach (var (key, value) in command.Environment)
            {
                if (value is null) start.Environment.Remove(key);
                else start.Environment[key] = value;
            }
        }
        foreach (var arg in command.Arguments)
            start.ArgumentList.Add(arg);

        using var process = new Process { StartInfo = start };
        if (!handle.TryStartProcess(process))
            return (-1, "", true);

        try
        {
            var token = handle.ProcessToken;

            var writeStdin = Task.Run(async () =>
            {
                try
                {
                    await using var stdin = process.StandardInput.BaseStream;
                    if (stdinBytes is { Length: > 0 })
                        await stdin.WriteAsync(stdinBytes, token).ConfigureAwait(false);
                }
                catch
                {
                    // Child closed stdin early.
                }
            }, CancellationToken.None);

            using var stderrBuffer = new MemoryStream();
            var readStderr = Task.Run(async () =>
            {
                var buf = new byte[8192];
                const int maxErrBytes = 64 * 1024;
                try
                {
                    while (true)
                    {
                        var n = await process.StandardError.BaseStream.ReadAsync(buf, token).ConfigureAwait(false);
                        if (n == 0) break;
                        var rem = (int)Math.Max(0, maxErrBytes - stderrBuffer.Length);
                        if (rem > 0)
                            stderrBuffer.Write(buf, 0, Math.Min(n, rem));
                    }
                }
                catch
                {
                    // Cancelled / closed.
                }
            }, CancellationToken.None);

            var readStdout = Task.Run(async () =>
            {
                var chunk = new byte[32768];
                using var pending = new MemoryStream();
                try
                {
                    while (true)
                    {
                        var n = await process.StandardOutput.BaseStream.ReadAsync(chunk, token).ConfigureAwait(false);
                        if (n == 0) break;

                        var sliceOffset = 0;
                        while (sliceOffset < n)
                        {
                            var nlIdx = Array.IndexOf(chunk, (byte)'\n', sliceOffset, n - sliceOffset);
                            if (nlIdx < 0)
                            {
                                pending.Write(chunk, sliceOffset, n - sliceOffset);
                                break;
                            }

                            var segLen = nlIdx - sliceOffset;
                            if (pending.Length == 0)
                            {
                                var lineSpan = chunk.AsSpan(sliceOffset, segLen);
                                if (!lineSpan.IsEmpty && lineSpan[^1] == (byte)'\r')
                                    lineSpan = lineSpan[..^1];
                                onStdoutLine(lineSpan);
                            }
                            else
                            {
                                pending.Write(chunk, sliceOffset, segLen);
                                var fullLine = pending.ToArray().AsSpan();
                                pending.SetLength(0);
                                if (!fullLine.IsEmpty && fullLine[^1] == (byte)'\r')
                                    fullLine = fullLine[..^1];
                                onStdoutLine(fullLine);
                            }
                            sliceOffset = nlIdx + 1;
                        }
                    }

                    if (pending.Length > 0 && !handle.IsStopped)
                    {
                        var tailLine = pending.ToArray().AsSpan();
                        if (!tailLine.IsEmpty && tailLine[^1] == (byte)'\r')
                            tailLine = tailLine[..^1];
                        onStdoutLine(tailLine);
                    }
                }
                catch
                {
                    // Cancelled / closed.
                }
            }, CancellationToken.None);

            try
            {
                await process.WaitForExitAsync(token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                // Killed by handle.Cancel() or handle.Detach().
            }

            await Task.WhenAll(writeStdin, readStdout, readStderr).WaitAsync(TimeSpan.FromSeconds(2)).ConfigureAwait(false);
            return (process.HasExited ? process.ExitCode : -1, Encoding.UTF8.GetString(stderrBuffer.ToArray()), handle.IsStopped);
        }
        catch (TimeoutException)
        {
            return (process.HasExited ? process.ExitCode : -1, "", handle.IsStopped);
        }
        finally
        {
            handle.ClearProcess(process);
            if (!process.HasExited)
            {
                try { process.Kill(entireProcessTree: true); } catch { /* exited */ }
            }
        }
    }

    // -------------------------------------------------------------------------
    // Turn Handle (Cancel vs Detach)
    // -------------------------------------------------------------------------

    private sealed class TurnHandle(bool isRemoteSsh) : IChatableTurnHandle
    {
        private readonly Lock sync = new();
        private readonly CancellationTokenSource processCts = new();
        private Process? activeProcess;
        private Action? wakeupAction;
        private Action? remoteCancelAction;
        private bool cancelled;
        private bool detached;
        private bool finished;
        private bool remoteCancelDispatched;
        private Task<ChatableTurnOutcome> completion = Task.FromResult<ChatableTurnOutcome>(new ChatableTurnOutcome.Cancelled());

        public Task<ChatableTurnOutcome> Completion => completion;
        public CancellationToken ProcessToken => processCts.Token;

        public bool IsCancelled
        {
            get { lock (sync) return cancelled; }
        }

        public bool IsDetached
        {
            get { lock (sync) return detached; }
        }

        public bool IsStopped
        {
            get { lock (sync) return cancelled || detached; }
        }

        public void AttachCompletion(Task<ChatableTurnOutcome> task) => completion = task;

        public void SetWakeup(Action action)
        {
            var invokeImmediately = false;
            lock (sync)
            {
                wakeupAction = action;
                invokeImmediately = cancelled || detached;
            }
            if (invokeImmediately) action();
        }

        public void SetRemoteCancelAction(Action action)
        {
            Action? invokeNow = null;
            lock (sync)
            {
                remoteCancelAction = action;
                if (cancelled && !finished && !remoteCancelDispatched)
                {
                    remoteCancelDispatched = true;
                    invokeNow = action;
                }
            }
            invokeNow?.Invoke();
        }

        public bool TryStartProcess(Process process)
        {
            lock (sync)
            {
                if (cancelled || detached || finished)
                    return false;
                if (!process.Start())
                    throw new InvalidOperationException($"Could not start process '{process.StartInfo.FileName}'.");
                activeProcess = process;
                return true;
            }
        }

        public void ClearProcess(Process process)
        {
            lock (sync)
            {
                if (ReferenceEquals(activeProcess, process))
                    activeProcess = null;
            }
        }

        public void MarkFinished()
        {
            lock (sync)
            {
                finished = true;
                activeProcess = null;
                wakeupAction = null;
                remoteCancelAction = null;
            }
        }

        public void Cancel() => Stop(killRemoteGroup: true);

        public void Detach()
        {
            if (!isRemoteSsh)
            {
                Stop(killRemoteGroup: true);
                return;
            }
            Stop(killRemoteGroup: false);
        }

        private void Stop(bool killRemoteGroup)
        {
            Process? procToKill;
            Action? wake;
            Action? remoteKill = null;

            lock (sync)
            {
                if (killRemoteGroup) cancelled = true;
                else detached = true;

                procToKill = finished ? null : activeProcess;
                wake = wakeupAction;

                if (killRemoteGroup && !finished && !remoteCancelDispatched)
                {
                    remoteCancelDispatched = true;
                    remoteKill = remoteCancelAction;
                }
            }

            try { processCts.Cancel(); } catch { /* already cancelled */ }
            wake?.Invoke();

            if (procToKill is not null)
            {
                try
                {
                    if (!procToKill.HasExited)
                        procToKill.Kill(entireProcessTree: true);
                }
                catch
                {
                    // Process already exited.
                }
            }

            remoteKill?.Invoke();
        }
    }

    // -------------------------------------------------------------------------
    // Stream Accumulator & Live NDJSON Parsers (agy, claude, codex)
    // -------------------------------------------------------------------------

    internal sealed class StreamAccumulator(
        ChatableAgentKind agent,
        string? initialConversationId,
        string initialText,
        Action<ChatableStreamUpdate> onUpdate)
    {
        private string? capturedConversationId = string.IsNullOrWhiteSpace(initialConversationId) ? null : initialConversationId.Trim();
        private readonly StringBuilder accumulatedText = new(initialText);
        private bool? finalResultSuccess;
        private string? finalResultResponse;
        private string? finalResultError;
        private ChatableUsageSummary? capturedUsage;
        private bool sawStepUsageInTurn;
        private IReadOnlyList<ChatableQuestionPrompt> capturedPrompts = [];
        private bool streamedAnyDelta;
        private bool sawToolSinceLastText;
        /// <summary>Where the text written after the last tool starts.</summary>
        private int lastMessageStart;
        private string? lastLoggedActivity;
        private string? reportedModel;

        private void UpdateConversationId(string? cid)
        {
            if (string.IsNullOrWhiteSpace(cid)) return;
            var trimmed = cid.Trim();
            if (string.Equals(capturedConversationId, trimmed, StringComparison.Ordinal)) return;
            capturedConversationId = trimmed;
            onUpdate(new ChatableStreamUpdate.ConversationId(trimmed));
        }

        private void RecordUsage(ChatableUsageSummary? next)
        {
            if (next is null || !next.HasData) return;
            capturedUsage = capturedUsage is not null ? capturedUsage.Merged(next) : next;
            onUpdate(new ChatableStreamUpdate.Usage(capturedUsage));
        }

        private void RecordStepUsage(ChatableUsageSummary? next)
        {
            if (next is null || !next.HasData) return;
            sawStepUsageInTurn = true;
            RecordUsage(next);
        }

        private void RecordResultUsage(ChatableUsageSummary? next)
        {
            if (next is null || !next.HasData) return;
            if (sawStepUsageInTurn && capturedUsage is not null)
            {
                capturedUsage = capturedUsage.MergingMetadata(next);
                onUpdate(new ChatableStreamUpdate.Usage(capturedUsage));
            }
            else
            {
                RecordUsage(next);
            }
        }

        private void RecordActivityLog(string? label)
        {
            if (string.IsNullOrWhiteSpace(label)) return;
            if (string.Equals(lastLoggedActivity, label, StringComparison.Ordinal)) return;
            lastLoggedActivity = label;
            onUpdate(new ChatableStreamUpdate.ActivityLog(label));
        }

        private void AppendStreamedDelta(string delta)
        {
            if (string.IsNullOrEmpty(delta)) return;
            if (sawToolSinceLastText &&
                accumulatedText.Length > 0 &&
                accumulatedText[^1] != '\n' &&
                !delta.StartsWith('\n'))
            {
                accumulatedText.Append("\n\n");
                onUpdate(new ChatableStreamUpdate.TextDelta("\n\n"));
            }
            if (sawToolSinceLastText)
                lastMessageStart = accumulatedText.Length;
            sawToolSinceLastText = false;
            accumulatedText.Append(delta);
            onUpdate(new ChatableStreamUpdate.Activity(null));
            onUpdate(new ChatableStreamUpdate.LiveOutput(null));
            onUpdate(new ChatableStreamUpdate.TextDelta(delta));
        }

        public void HandleLine(ReadOnlySpan<byte> lineBytes)
        {
            if (lineBytes.IsEmpty) return;

            switch (agent)
            {
                case ChatableAgentKind.Agy:
                    HandleAgyLine(lineBytes);
                    break;
                case ChatableAgentKind.Claude:
                    HandleClaudeLine(lineBytes);
                    break;
                case ChatableAgentKind.Codex:
                    HandleCodexLine(lineBytes);
                    break;
                case ChatableAgentKind.OpenCode:
                    HandleEvents(OpenCodeStreamParser.Parse(lineBytes));
                    break;
                case ChatableAgentKind.Pi:
                    HandleEvents(PiStreamParser.Parse(lineBytes));
                    break;
            }
        }

        /// <summary>A message the agent sends in one piece, unless it already streamed it.</summary>
        private void AppendWholeMessage(string? text)
        {
            if (streamedAnyDelta || string.IsNullOrEmpty(text)) return;
            if (accumulatedText.Length > 0 && accumulatedText[^1] != '\n')
            {
                accumulatedText.Append("\n\n");
                onUpdate(new ChatableStreamUpdate.TextDelta("\n\n"));
            }
            if (sawToolSinceLastText)
                lastMessageStart = accumulatedText.Length;
            sawToolSinceLastText = false;
            accumulatedText.Append(text);
            onUpdate(new ChatableStreamUpdate.TextDelta(text));
        }

        private void HandleEvents(IReadOnlyList<ChatableAgentEvent> events)
        {
            foreach (var ev in events)
            {
                switch (ev)
                {
                    case ChatableAgentEvent.Session session:
                        UpdateConversationId(session.Id);
                        break;
                    case ChatableAgentEvent.Model model when model.Id != reportedModel:
                        reportedModel = model.Id;
                        onUpdate(new ChatableStreamUpdate.Model(model.Id));
                        break;
                    case ChatableAgentEvent.Text text:
                        streamedAnyDelta = true;
                        AppendStreamedDelta(text.Delta);
                        break;
                    case ChatableAgentEvent.WholeMessage message:
                        AppendWholeMessage(message.Content);
                        break;
                    case ChatableAgentEvent.Activity activity:
                        if (activity.IsTool && accumulatedText.Length > 0) sawToolSinceLastText = true;
                        onUpdate(new ChatableStreamUpdate.Activity(activity.Label));
                        RecordActivityLog(activity.Log);
                        break;
                    case ChatableAgentEvent.ToolOutput output:
                        if (accumulatedText.Length > 0) sawToolSinceLastText = true;
                        onUpdate(new ChatableStreamUpdate.LiveOutput(output.Preview));
                        break;
                    case ChatableAgentEvent.Questions questions:
                        capturedPrompts = questions.Prompts;
                        onUpdate(new ChatableStreamUpdate.QuestionPrompts(questions.Prompts));
                        break;
                    case ChatableAgentEvent.Usage usage:
                        RecordUsage(usage.Summary);
                        break;
                    case ChatableAgentEvent.Retry retry:
                        // The failure being retried is not the outcome of the turn.
                        finalResultSuccess = null;
                        finalResultError = null;
                        onUpdate(new ChatableStreamUpdate.Activity(retry.Label));
                        break;
                    case ChatableAgentEvent.Completed completed:
                        if (completed.IsFinal) finalResultSuccess = true;
                        else finalResultSuccess ??= true;
                        break;
                    case ChatableAgentEvent.Error error:
                        finalResultSuccess = false;
                        finalResultError = error.Message;
                        break;
                }
            }
        }

        private void HandleAgyLine(ReadOnlySpan<byte> lineBytes)
        {
            foreach (var ev in ChatableNdjsonParser.ParseAgyLineAll(lineBytes))
            {
                UpdateConversationId(ev.ConversationId);

                switch (ev.Kind)
                {
                    case AgyEventKind.Initialized:
                        break;
                    case AgyEventKind.TextDelta:
                        AppendStreamedDelta(ev.Text ?? "");
                        break;
                    case AgyEventKind.ToolActive:
                        if (accumulatedText.Length > 0) sawToolSinceLastText = true;
                        onUpdate(new ChatableStreamUpdate.Activity(ev.ToolLabel));
                        RecordActivityLog(ev.ToolLabel);
                        break;
                    case AgyEventKind.ToolDone:
                        if (accumulatedText.Length > 0) sawToolSinceLastText = true;
                        RecordActivityLog(ev.ToolLabel);
                        if (!string.IsNullOrEmpty(ev.LiveOutput))
                        {
                            onUpdate(new ChatableStreamUpdate.Activity(ev.ToolLabel));
                            onUpdate(new ChatableStreamUpdate.LiveOutput(ev.LiveOutput));
                        }
                        else
                        {
                            onUpdate(new ChatableStreamUpdate.Activity(null));
                        }
                        break;
                    case AgyEventKind.QuestionPrompts:
                        if (ev.Prompts is { Count: > 0 })
                        {
                            capturedPrompts = ev.Prompts;
                            onUpdate(new ChatableStreamUpdate.QuestionPrompts(ev.Prompts));
                        }
                        break;
                    case AgyEventKind.Usage:
                        RecordStepUsage(ev.Usage);
                        break;
                    case AgyEventKind.Result:
                        RecordResultUsage(ev.Usage);
                        finalResultSuccess = string.Equals(ev.Status, "SUCCESS", StringComparison.OrdinalIgnoreCase);
                        finalResultResponse = ev.Text;
                        finalResultError = ev.Error;
                        break;
                }
            }
        }

        private void HandleClaudeLine(ReadOnlySpan<byte> lineBytes)
        {
            foreach (var ev in ChatableNdjsonParser.ParseClaudeLine(lineBytes))
            {
                UpdateConversationId(ev.SessionId);
                switch (ev.Kind)
                {
                    case ClaudeEventKind.Session:
                        break;
                    case ClaudeEventKind.TextDelta:
                        streamedAnyDelta = true;
                        AppendStreamedDelta(ev.Text ?? "");
                        break;
                    case ClaudeEventKind.ToolActivity:
                        if (ev.ToolLabel is not null && accumulatedText.Length > 0)
                            sawToolSinceLastText = true;
                        onUpdate(new ChatableStreamUpdate.Activity(ev.ToolLabel));
                        RecordActivityLog(ev.ActivityLog);
                        break;
                    case ClaudeEventKind.ToolOutput:
                        if (accumulatedText.Length > 0) sawToolSinceLastText = true;
                        onUpdate(new ChatableStreamUpdate.LiveOutput(ev.LiveOutput));
                        break;
                    case ClaudeEventKind.QuestionPrompts:
                        if (ev.Prompts is { Count: > 0 })
                        {
                            capturedPrompts = ev.Prompts;
                            onUpdate(new ChatableStreamUpdate.QuestionPrompts(ev.Prompts));
                        }
                        break;
                    case ClaudeEventKind.AssistantText:
                        RecordStepUsage(ev.Usage);
                        AppendWholeMessage(ev.Text);
                        break;
                    case ClaudeEventKind.Result:
                        RecordResultUsage(ev.Usage);
                        finalResultSuccess = !ev.IsError;
                        if (!ev.IsError) finalResultResponse = ev.Text;
                        else finalResultError = ev.Error;
                        break;
                }
            }
        }

        private void HandleCodexLine(ReadOnlySpan<byte> lineBytes)
        {
            if (ChatableNdjsonParser.ParseCodexLine(lineBytes) is not { } ev)
                return;

            switch (ev.Kind)
            {
                case CodexEventKind.ThreadStarted:
                    UpdateConversationId(ev.ThreadId);
                    break;
                case CodexEventKind.Text:
                    if (!string.IsNullOrEmpty(ev.Text))
                    {
                        if (accumulatedText.Length > 0 && accumulatedText[^1] != '\n')
                        {
                            accumulatedText.Append("\n\n");
                            onUpdate(new ChatableStreamUpdate.TextDelta("\n\n"));
                        }
                        // Codex sends whole messages, and concludes with the last one.
                        lastMessageStart = accumulatedText.Length;
                        accumulatedText.Append(ev.Text);
                        onUpdate(new ChatableStreamUpdate.Activity(null));
                        onUpdate(new ChatableStreamUpdate.LiveOutput(null));
                        onUpdate(new ChatableStreamUpdate.TextDelta(ev.Text));
                    }
                    break;
                case CodexEventKind.ToolActivity:
                    onUpdate(new ChatableStreamUpdate.Activity(ev.ToolLabel));
                    RecordActivityLog(ev.ActivityLog);
                    break;
                case CodexEventKind.ToolOutput:
                    onUpdate(new ChatableStreamUpdate.LiveOutput(ev.LiveOutput));
                    break;
                case CodexEventKind.TurnCompleted:
                    // Codex sums this over the whole thread: it only travels with the result, which the exact
                    // rollout reading replaces, so the context gauge never flashes the cumulative figure.
                    if (ev.Usage is { HasData: true } codexUsage) capturedUsage = codexUsage;
                    finalResultSuccess = true;
                    break;
                case CodexEventKind.TurnFailed:
                    finalResultSuccess = false;
                    finalResultError = ev.Error;
                    break;
                case CodexEventKind.Error:
                    finalResultError ??= ev.Error;
                    break;
            }
        }

        private string Conclusion(string accumulated)
        {
            var lastMessage = accumulated[lastMessageStart..].Trim();
            var result = finalResultResponse?.Trim() ?? "";
            // Claude reports its last message; AGY reports everything it wrote, steps included.
            return result.Length == 0 || (lastMessage.Length > 0 && result.EndsWith(lastMessage, StringComparison.Ordinal))
                ? lastMessage
                : result;
        }

        public ChatableTurnOutcome Finish(int exitCode, string stderrText)
        {
            var succeeded = finalResultSuccess == true || (finalResultSuccess is null && exitCode == 0);
            var accumulated = accumulatedText.ToString();

            if (succeeded)
            {
                var finalText = !string.IsNullOrWhiteSpace(accumulated)
                    ? accumulated
                    : !string.IsNullOrWhiteSpace(finalResultResponse)
                        ? finalResultResponse!
                        : accumulated;

                var choices = capturedPrompts.Count > 0
                    ? capturedPrompts
                    : ChatableQuestionDetector.DetectFallbackChoices(finalText);

                return new ChatableTurnOutcome.Succeeded(new ChatableTurnResult(
                    ConversationId: capturedConversationId,
                    ResponseText: finalText,
                    Usage: capturedUsage,
                    PromptChoices: choices)
                {
                    Conclusion = Conclusion(accumulated)
                });
            }

            if (!string.IsNullOrWhiteSpace(finalResultError))
                return new ChatableTurnOutcome.Failed(finalResultError);

            var cleanErr = AgentJson.WithoutEscapeCodes(stderrText).Trim();
            if (cleanErr.Length > 0)
            {
                if (agent == ChatableAgentKind.Agy &&
                    (cleanErr.Contains("agy login", StringComparison.OrdinalIgnoreCase) ||
                     cleanErr.Contains("not signed in", StringComparison.OrdinalIgnoreCase) ||
                     cleanErr.Contains("sign in", StringComparison.OrdinalIgnoreCase)))
                {
                    return new ChatableTurnOutcome.Failed("AGY session is not signed in. Authenticate in a terminal with `agy login`.");
                }
                return new ChatableTurnOutcome.Failed(cleanErr);
            }

            return new ChatableTurnOutcome.Failed($"`{agent.ToWireName()}` exited with code {exitCode}.");
        }
    }
}

public enum AgyEventKind
{
    Initialized,
    TextDelta,
    ToolActive,
    ToolDone,
    QuestionPrompts,
    Usage,
    Result
}

public sealed record ParsedAgyEvent(
    AgyEventKind Kind,
    string? ConversationId = null,
    string? Text = null,
    string? ToolLabel = null,
    string? LiveOutput = null,
    string? Status = null,
    string? Error = null,
    ChatableUsageSummary? Usage = null,
    IReadOnlyList<ChatableQuestionPrompt>? Prompts = null);

public enum ClaudeEventKind
{
    Session,
    TextDelta,
    ToolActivity,
    ToolOutput,
    QuestionPrompts,
    AssistantText,
    Result
}

public sealed record ParsedClaudeEvent(
    ClaudeEventKind Kind,
    string? SessionId = null,
    string? Text = null,
    string? ToolLabel = null,
    string? ActivityLog = null,
    string? LiveOutput = null,
    bool IsError = false,
    string? Error = null,
    ChatableUsageSummary? Usage = null,
    IReadOnlyList<ChatableQuestionPrompt>? Prompts = null);

public enum CodexEventKind
{
    ThreadStarted,
    Text,
    ToolActivity,
    ToolOutput,
    TurnCompleted,
    TurnFailed,
    Error
}

public sealed record ParsedCodexEvent(
    CodexEventKind Kind,
    string? ThreadId = null,
    string? Text = null,
    string? ToolLabel = null,
    string? ActivityLog = null,
    string? LiveOutput = null,
    string? Error = null,
    ChatableUsageSummary? Usage = null);

/// <summary>
/// Pure NDJSON event parsers for <c>agy</c>, <c>claude</c>, and <c>codex</c> streaming CLI protocols.
/// </summary>
public static class ChatableNdjsonParser
{
    public const int LiveOutputTailLines = 6;
    public const int LiveOutputMaxColumns = 120;

    public static ParsedAgyEvent? ParseAgyLine(ReadOnlySpan<byte> line) =>
        ParseAgyLineAll(line) is { Count: > 0 } events ? events[0] : null;

    public static IReadOnlyList<ParsedAgyEvent> ParseAgyLineAll(ReadOnlySpan<byte> line)
    {
        if (!TryParseJsonObject(line, out var doc))
            return [];

        using (doc)
        {
            var root = doc.RootElement;
            var eventName = TryString(root, "event");
            if (eventName is null) return [];

            switch (eventName)
            {
                case "init":
                {
                    var cid = TryString(root, "conversation_id")
                              ?? (root.TryGetProperty("init", out var initObj) && initObj.ValueKind == JsonValueKind.Object
                                  ? TryString(initObj, "conversation_id")
                                  : null);
                    return [new ParsedAgyEvent(AgyEventKind.Initialized, ConversationId: cid)];
                }

                case "step_update":
                {
                    if (!root.TryGetProperty("step_update", out var update) || update.ValueKind != JsonValueKind.Object)
                        return [];

                    var cid = TryString(update, "conversation_id");
                    var stepType = (TryString(update, "step_type") ?? "").ToLowerInvariant();
                    var state = (TryString(update, "state") ?? "").ToUpperInvariant();

                    if (stepType == "agent_response")
                    {
                        var events = new List<ParsedAgyEvent>(2);
                        if (update.TryGetProperty("text_delta", out var deltaEl) &&
                            deltaEl.ValueKind == JsonValueKind.String &&
                            deltaEl.GetString() is { Length: > 0 } delta)
                        {
                            events.Add(new ParsedAgyEvent(AgyEventKind.TextDelta, ConversationId: cid, Text: delta));
                        }
                        if (update.TryGetProperty("usage", out var uEl) && ParseUsageObject(uEl) is { } u)
                            events.Add(new ParsedAgyEvent(AgyEventKind.Usage, ConversationId: cid, Usage: u));
                        return events;
                    }

                    if (stepType == "tool")
                    {
                        var hasInfo = update.TryGetProperty("tool_info", out var info) && info.ValueKind == JsonValueKind.Object;
                        var toolName = TryString(update, "tool_name")
                                       ?? (hasInfo ? TryString(info, "name") : null)
                                       ?? "tool";
                        var hasParams = hasInfo && info.TryGetProperty("parameters", out var paramsEl) && paramsEl.ValueKind == JsonValueKind.Object;
                        var parameters = hasParams ? info.GetProperty("parameters") : default;

                        if (string.Equals(toolName, "ask_question", StringComparison.OrdinalIgnoreCase) && hasParams)
                        {
                            var prompts = ChatableQuestionDetector.ParseStructuredQuestions(parameters);
                            if (prompts.Count > 0)
                                return [new ParsedAgyEvent(AgyEventKind.QuestionPrompts, ConversationId: cid, Prompts: prompts)];
                        }

                        var label = DescribeAgyTool(toolName, hasParams ? parameters : null);
                        if (state == "ACTIVE")
                            return [new ParsedAgyEvent(AgyEventKind.ToolActive, ConversationId: cid, ToolLabel: label)];
                        if (state == "DONE")
                        {
                            var preview = FormatLiveOutputPreview(hasInfo ? TryRawString(info, "output") : null);
                            return [new ParsedAgyEvent(AgyEventKind.ToolDone, ConversationId: cid, ToolLabel: label, LiveOutput: preview)];
                        }
                    }

                    if (update.TryGetProperty("usage", out var fallbackUsageEl) && ParseUsageObject(fallbackUsageEl) is { } fallbackUsage)
                        return [new ParsedAgyEvent(AgyEventKind.Usage, ConversationId: cid, Usage: fallbackUsage)];
                    return [];
                }

                case "result":
                {
                    if (!root.TryGetProperty("result", out var res) || res.ValueKind != JsonValueKind.Object)
                        return [];

                    var cid = TryString(res, "conversation_id") ?? TryString(root, "conversation_id");
                    var status = (TryString(res, "status") ?? "SUCCESS").ToUpperInvariant();
                    var response = TryRawString(res, "response");
                    var error = TryString(res, "error") ?? TryString(res, "message");
                    var extraCost = TryDouble(res, "cost_usd") ?? TryDouble(res, "total_cost_usd");

                    JsonElement usageEl = default;
                    var hasUsage = (res.TryGetProperty("usage", out usageEl) && usageEl.ValueKind == JsonValueKind.Object) ||
                                   (res.TryGetProperty("stats", out usageEl) && usageEl.ValueKind == JsonValueKind.Object) ||
                                   (root.TryGetProperty("usage", out usageEl) && usageEl.ValueKind == JsonValueKind.Object);

                    var usage = ParseUsageObject(hasUsage ? usageEl : null, extraCost: extraCost);
                    return [new ParsedAgyEvent(AgyEventKind.Result, ConversationId: cid, Text: response, Status: status, Error: error, Usage: usage)];
                }

                default:
                    return [];
            }
        }
    }

    public static IReadOnlyList<ParsedClaudeEvent> ParseClaudeLine(ReadOnlySpan<byte> line)
    {
        if (!TryParseJsonObject(line, out var doc))
            return [];

        using (doc)
        {
            var root = doc.RootElement;
            var type = TryString(root, "type");
            if (type is null) return [];

            var sid = TryString(root, "session_id");

            switch (type)
            {
                case "system":
                    return sid is not null ? [new ParsedClaudeEvent(ClaudeEventKind.Session, SessionId: sid)] : [];

                case "stream_event":
                {
                    if (!root.TryGetProperty("event", out var ev) || ev.ValueKind != JsonValueKind.Object)
                        return [];
                    var evType = TryString(ev, "type");
                    switch (evType)
                    {
                        case "content_block_delta":
                        {
                            if (!ev.TryGetProperty("delta", out var delta) || delta.ValueKind != JsonValueKind.Object)
                                return [];
                            var deltaType = TryString(delta, "type");
                            if (deltaType == "text_delta" && TryRawString(delta, "text") is { Length: > 0 } textDelta)
                                return [new ParsedClaudeEvent(ClaudeEventKind.TextDelta, SessionId: sid, Text: textDelta)];
                            if (deltaType == "thinking_delta")
                                return [new ParsedClaudeEvent(ClaudeEventKind.ToolActivity, SessionId: sid, ToolLabel: "Thinking…")];
                            return [];
                        }
                        case "content_block_start":
                        {
                            if (!ev.TryGetProperty("content_block", out var block) || block.ValueKind != JsonValueKind.Object)
                                return [];
                            var blockType = TryString(block, "type");
                            if (blockType == "tool_use")
                            {
                                var name = TryString(block, "name") ?? "tool";
                                return [new ParsedClaudeEvent(ClaudeEventKind.ToolActivity, SessionId: sid, ToolLabel: DescribeClaudeTool(name, null))];
                            }
                            if (blockType == "thinking")
                                return [new ParsedClaudeEvent(ClaudeEventKind.ToolActivity, SessionId: sid, ToolLabel: "Thinking…")];
                            return [];
                        }
                        case "content_block_stop":
                            return [new ParsedClaudeEvent(ClaudeEventKind.ToolActivity, SessionId: sid, ToolLabel: null)];
                        default:
                            return [];
                    }
                }

                case "assistant":
                {
                    if (!root.TryGetProperty("message", out var msg) || msg.ValueKind != JsonValueKind.Object ||
                        !msg.TryGetProperty("content", out var content) || content.ValueKind != JsonValueKind.Array)
                    {
                        return [];
                    }

                    var isSubagent = TryString(root, "parent_tool_use_id") is not null;
                    var msgUsage = !isSubagent && msg.TryGetProperty("usage", out var uEl) ? ParseUsageObject(uEl) : null;
                    var events = new List<ParsedClaudeEvent>();
                    var textBuilder = new StringBuilder();

                    foreach (var block in content.EnumerateArray())
                    {
                        if (block.ValueKind != JsonValueKind.Object) continue;
                        var bType = TryString(block, "type");
                        if (bType == "tool_use")
                        {
                            var name = TryString(block, "name") ?? "tool";
                            var hasInput = block.TryGetProperty("input", out var inputEl) && inputEl.ValueKind == JsonValueKind.Object;
                            if (hasInput &&
                                (string.Equals(name, "AskUserQuestion", StringComparison.OrdinalIgnoreCase) ||
                                 string.Equals(name, "ask_question", StringComparison.OrdinalIgnoreCase)))
                            {
                                var prompts = ChatableQuestionDetector.ParseStructuredQuestions(inputEl);
                                if (prompts.Count > 0)
                                {
                                    events.Add(new ParsedClaudeEvent(ClaudeEventKind.QuestionPrompts, SessionId: sid, Prompts: prompts));
                                    continue;
                                }
                            }
                            var desc = DescribeClaudeTool(name, hasInput ? inputEl : null);
                            events.Add(new ParsedClaudeEvent(ClaudeEventKind.ToolActivity, SessionId: sid, ToolLabel: desc, ActivityLog: desc));
                        }
                        else if (bType == "text" && TryRawString(block, "text") is { } txt)
                        {
                            textBuilder.Append(txt);
                        }
                    }

                    if (textBuilder.Length > 0 || msgUsage is not null)
                        events.Add(new ParsedClaudeEvent(ClaudeEventKind.AssistantText, SessionId: sid, Text: textBuilder.ToString(), Usage: msgUsage));

                    return events;
                }

                case "user":
                {
                    if (!root.TryGetProperty("message", out var msg) || msg.ValueKind != JsonValueKind.Object ||
                        !msg.TryGetProperty("content", out var content) || content.ValueKind != JsonValueKind.Array)
                    {
                        return [];
                    }

                    foreach (var block in content.EnumerateArray())
                    {
                        if (block.ValueKind != JsonValueKind.Object || TryString(block, "type") != "tool_result")
                            continue;

                        string? rawOutput = null;
                        if (block.TryGetProperty("content", out var cEl))
                        {
                            if (cEl.ValueKind == JsonValueKind.String)
                            {
                                rawOutput = cEl.GetString();
                            }
                            else if (cEl.ValueKind == JsonValueKind.Array)
                            {
                                var parts = new List<string>();
                                foreach (var sub in cEl.EnumerateArray())
                                {
                                    if (sub.ValueKind == JsonValueKind.Object && TryRawString(sub, "text") is { } subTxt)
                                        parts.Add(subTxt);
                                }
                                rawOutput = string.Join('\n', parts);
                            }
                        }

                        if (FormatLiveOutputPreview(rawOutput) is { } preview)
                            return [new ParsedClaudeEvent(ClaudeEventKind.ToolOutput, SessionId: sid, LiveOutput: preview)];
                    }
                    return [];
                }

                case "result":
                {
                    var isError = root.TryGetProperty("is_error", out var errFlag) && errFlag.ValueKind == JsonValueKind.True;
                    var resultText = TryRawString(root, "result");
                    string? errorsJoined = null;
                    if (root.TryGetProperty("errors", out var errsEl) && errsEl.ValueKind == JsonValueKind.Array)
                    {
                        var list = errsEl.EnumerateArray()
                            .Where(e => e.ValueKind == JsonValueKind.String)
                            .Select(e => e.GetString()!.Trim())
                            .Where(s => s.Length > 0)
                            .ToArray();
                        if (list.Length > 0) errorsJoined = string.Join('\n', list);
                    }

                    var errorMsg = isError
                        ? (string.IsNullOrWhiteSpace(resultText) ? null : resultText.Trim()) ?? errorsJoined ?? "Claude returned an error."
                        : null;

                    var cost = TryDouble(root, "total_cost_usd") ?? TryDouble(root, "cost_usd");
                    int? contextWindow = null;
                    if (root.TryGetProperty("modelUsage", out var modelUsage) && modelUsage.ValueKind == JsonValueKind.Object)
                    {
                        foreach (var prop in modelUsage.EnumerateObject())
                        {
                            if (prop.Value.ValueKind == JsonValueKind.Object &&
                                TryInt(prop.Value, "contextWindow") is > 0 and var cw)
                            {
                                contextWindow = cw;
                                break;
                            }
                        }
                    }

                    var hasUsage = root.TryGetProperty("usage", out var uEl) && uEl.ValueKind == JsonValueKind.Object;
                    var usage = ParseUsageObject(hasUsage ? uEl : null, extraCost: cost, contextWindow: contextWindow);
                    return [new ParsedClaudeEvent(ClaudeEventKind.Result, SessionId: sid, Text: resultText, IsError: isError, Error: errorMsg, Usage: usage)];
                }

                default:
                    return [];
            }
        }
    }

    public static ParsedCodexEvent? ParseCodexLine(ReadOnlySpan<byte> line)
    {
        if (!TryParseJsonObject(line, out var doc))
            return null;

        using (doc)
        {
            var root = doc.RootElement;
            var type = TryString(root, "type");
            if (type is null) return null;

            switch (type)
            {
                case "thread.started":
                {
                    var tid = TryString(root, "thread_id");
                    return tid is not null ? new ParsedCodexEvent(CodexEventKind.ThreadStarted, ThreadId: tid) : null;
                }

                case "item.started":
                case "item.updated":
                case "item.completed":
                {
                    if (!root.TryGetProperty("item", out var item) || item.ValueKind != JsonValueKind.Object)
                        return null;
                    var itemType = TryString(item, "type");
                    var isCompleted = type == "item.completed";

                    switch (itemType)
                    {
                        case "agent_message":
                        {
                            if (!isCompleted) return null;
                            if (TryRawString(item, "text") is { Length: > 0 } directText)
                                return new ParsedCodexEvent(CodexEventKind.Text, Text: directText);

                            if (item.TryGetProperty("content", out var cArr) && cArr.ValueKind == JsonValueKind.Array)
                            {
                                var sb = new StringBuilder();
                                foreach (var part in cArr.EnumerateArray())
                                {
                                    if (part.ValueKind == JsonValueKind.Object && TryRawString(part, "text") is { } t)
                                        sb.Append(t);
                                }
                                if (sb.Length > 0)
                                    return new ParsedCodexEvent(CodexEventKind.Text, Text: sb.ToString());
                            }
                            return null;
                        }

                        case "command_execution":
                        {
                            var cmd = TryRawString(item, "command") ?? "";
                            var firstLine = FirstLine(cmd);
                            var shortCmd = Truncate(firstLine, 48);
                            var label = shortCmd.Length == 0 ? "Run command" : $"Run {shortCmd}";
                            if (isCompleted && FormatLiveOutputPreview(TryRawString(item, "aggregated_output")) is { } preview)
                                return new ParsedCodexEvent(CodexEventKind.ToolOutput, LiveOutput: preview);
                            return new ParsedCodexEvent(
                                CodexEventKind.ToolActivity,
                                ToolLabel: isCompleted ? null : label,
                                ActivityLog: isCompleted ? label : null);
                        }

                        case "file_change":
                        {
                            string? firstPath = null;
                            if (item.TryGetProperty("changes", out var chArr) && chArr.ValueKind == JsonValueKind.Array)
                            {
                                foreach (var ch in chArr.EnumerateArray())
                                {
                                    if (ch.ValueKind == JsonValueKind.Object && TryString(ch, "path") is { } p)
                                    {
                                        firstPath = p;
                                        break;
                                    }
                                }
                            }
                            var name = ExtractBasename(firstPath);
                            var label = name is not null ? $"Edit {name}" : "Edit files";
                            return new ParsedCodexEvent(
                                CodexEventKind.ToolActivity,
                                ToolLabel: isCompleted ? null : label,
                                ActivityLog: isCompleted ? label : null);
                        }

                        case "mcp_tool_call":
                        {
                            var tool = TryString(item, "tool") ?? TryString(item, "name") ?? "MCP tool";
                            var label = $"Tool {tool}";
                            return new ParsedCodexEvent(
                                CodexEventKind.ToolActivity,
                                ToolLabel: isCompleted ? null : label,
                                ActivityLog: isCompleted ? label : null);
                        }

                        case "web_search":
                        {
                            var query = TryString(item, "query");
                            var label = query is not null ? $"Search \"{Truncate(query, 30)}\"" : "Web search";
                            return new ParsedCodexEvent(
                                CodexEventKind.ToolActivity,
                                ToolLabel: isCompleted ? null : label,
                                ActivityLog: isCompleted ? label : null);
                        }

                        case "reasoning":
                            return new ParsedCodexEvent(
                                CodexEventKind.ToolActivity,
                                ToolLabel: isCompleted ? null : "Thinking…");

                        default:
                            return null;
                    }
                }

                case "turn.completed":
                {
                    var hasUsage = root.TryGetProperty("usage", out var uEl) && uEl.ValueKind == JsonValueKind.Object;
                    var usage = ParseUsageObject(hasUsage ? uEl : null, cachedIncludedInInput: true);
                    return new ParsedCodexEvent(CodexEventKind.TurnCompleted, Usage: usage);
                }

                case "turn.failed":
                {
                    string? msg = null;
                    if (root.TryGetProperty("error", out var errObj) && errObj.ValueKind == JsonValueKind.Object)
                        msg = TryString(errObj, "message");
                    msg ??= TryString(root, "message") ?? "Codex turn failed.";
                    return new ParsedCodexEvent(CodexEventKind.TurnFailed, Error: msg);
                }

                case "error":
                {
                    var msg = TryString(root, "message");
                    return msg is not null ? new ParsedCodexEvent(CodexEventKind.Error, Error: msg) : null;
                }

                default:
                    return null;
            }
        }
    }

    public static string DescribeAgyTool(string toolName, JsonElement? parameters)
    {
        var lower = toolName.ToLowerInvariant();
        var pathParam = parameters is { ValueKind: JsonValueKind.Object } p
            ? TryString(p, "Path") ?? TryString(p, "path") ?? TryString(p, "AbsolutePath") ??
              TryString(p, "TargetFile") ?? TryString(p, "DirectoryPath") ?? TryString(p, "SearchPath")
            : null;
        var basename = ExtractBasename(pathParam);

        return lower switch
        {
            "read_file" or "view_file" => basename is not null ? $"Read {basename}" : "Read file",
            "write_file" or "write_to_file" => basename is not null ? $"Write {basename}" : "Write file",
            "edit_file" or "replace_file_content" or "multi_replace_file_content" or "sed_file" =>
                basename is not null ? $"Edit {basename}" : "Edit file",
            "grep_search" => parameters is { ValueKind: JsonValueKind.Object } gp &&
                             (TryString(gp, "Query") ?? TryString(gp, "query")) is { } q
                ? $"Search \"{Truncate(q, 30)}\""
                : "Search code",
            "find_by_name" or "list_dir" => basename is not null ? $"Explore {basename}" : "Explore files",
            "run_command" => parameters is { ValueKind: JsonValueKind.Object } cp &&
                             (TryString(cp, "CommandLine") ?? TryString(cp, "command")) is { } cmd
                ? $"Run {Truncate(FirstLine(cmd), 48)}"
                : "Run command",
            "search_web" or "read_url_content" => "Web search",
            "invoke_subagent" => "Subagent…",
            _ => toolName
        };
    }

    public static string DescribeClaudeTool(string toolName, JsonElement? input)
    {
        var lower = toolName.ToLowerInvariant();
        var pathParam = input is { ValueKind: JsonValueKind.Object } inp
            ? TryString(inp, "file_path") ?? TryString(inp, "path") ?? TryString(inp, "notebook_path")
            : null;
        var basename = ExtractBasename(pathParam);

        return lower switch
        {
            "read" => basename is not null ? $"Read {basename}" : "Read file",
            "write" => basename is not null ? $"Write {basename}" : "Write file",
            "edit" or "multiedit" or "notebookedit" => basename is not null ? $"Edit {basename}" : "Edit file",
            "grep" => input is { ValueKind: JsonValueKind.Object } gi && TryString(gi, "pattern") is { } pat
                ? $"Search \"{Truncate(pat, 28)}\""
                : "Search code",
            "glob" => input is { ValueKind: JsonValueKind.Object } gli && TryString(gli, "pattern") is { } gpat
                ? $"Explore {Truncate(gpat, 28)}"
                : "Explore files",
            "bash" => input is { ValueKind: JsonValueKind.Object } bi && TryString(bi, "command") is { } cmd
                ? $"Run {Truncate(FirstLine(cmd), 48)}"
                : "Run command",
            "websearch" or "webfetch" => "Web search",
            "agent" or "task" => "Subagent…",
            _ => toolName
        };
    }

    /// <summary>
    /// Formats a transient 6-line live tool stdout tail (up to 120 chars per line).
    /// </summary>
    public static string? FormatLiveOutputPreview(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
            return null;

        var lines = raw
            .Replace("\r\n", "\n", StringComparison.Ordinal)
            .Replace('\r', '\n')
            .Split('\n')
            .Where(l => !string.IsNullOrWhiteSpace(l))
            .ToArray();

        if (lines.Length == 0)
            return null;

        var start = Math.Max(0, lines.Length - LiveOutputTailLines);
        var tail = new string[lines.Length - start];
        for (var i = start; i < lines.Length; i++)
            tail[i - start] = Truncate(lines[i].TrimEnd(), LiveOutputMaxColumns);

        return string.Join('\n', tail);
    }

    public static ChatableUsageSummary? ParseUsageObject(
        JsonElement? dict,
        double? extraCost = null,
        int? contextWindow = null,
        bool cachedIncludedInInput = false)
    {
        if (dict is null && extraCost is null)
            return null;

        int rawInput = 0, output = 0, cached = 0;
        double? cost = extraCost;
        int? window = contextWindow;

        if (dict is { ValueKind: JsonValueKind.Object } obj)
        {
            rawInput = TryInt(obj, "input_tokens") ?? TryInt(obj, "prompt_tokens") ?? 0;
            output = TryInt(obj, "output_tokens") ?? TryInt(obj, "completion_tokens") ?? 0;
            cached = (TryInt(obj, "cached_input_tokens")
                      ?? TryInt(obj, "cache_read_input_tokens")
                      ?? TryInt(obj, "cache_read_tokens")
                      ?? TryInt(obj, "cached_tokens")
                      ?? 0)
                     + (TryInt(obj, "cache_creation_input_tokens") ?? 0);
            cost ??= TryDouble(obj, "cost_usd") ?? TryDouble(obj, "total_cost_usd");
            window ??= TryInt(obj, "context_window") ?? TryInt(obj, "contextWindow");
        }

        var summary = new ChatableUsageSummary(
            inputTokens: rawInput,
            outputTokens: output,
            cachedInputTokens: cached,
            costUsd: cost,
            contextWindow: window,
            cachedIncludedInInput: cachedIncludedInInput ? true : null);

        return summary.HasData ? summary : null;
    }

    private static bool TryParseJsonObject(ReadOnlySpan<byte> line, out JsonDocument doc)
    {
        doc = null!;
        var trimmed = line;
        while (!trimmed.IsEmpty && trimmed[0] is (byte)' ' or (byte)'\t')
            trimmed = trimmed[1..];
        if (trimmed.IsEmpty || trimmed[0] != (byte)'{')
            return false;

        try
        {
            doc = JsonDocument.Parse(trimmed.ToArray());
            if (doc.RootElement.ValueKind != JsonValueKind.Object)
            {
                doc.Dispose();
                return false;
            }
            return true;
        }
        catch
        {
            return false;
        }
    }

    private static string? TryString(JsonElement obj, string prop)
    {
        if (!obj.TryGetProperty(prop, out var el) || el.ValueKind != JsonValueKind.String)
            return null;
        var val = el.GetString()?.Trim();
        return string.IsNullOrEmpty(val) ? null : val;
    }

    private static string? TryRawString(JsonElement obj, string prop) =>
        obj.TryGetProperty(prop, out var el) && el.ValueKind == JsonValueKind.String
            ? el.GetString()
            : null;

    private static int? TryInt(JsonElement obj, string prop)
    {
        if (!obj.TryGetProperty(prop, out var el) || el.ValueKind != JsonValueKind.Number)
            return null;
        if (el.TryGetInt32(out var i)) return i;
        if (el.TryGetInt64(out var l)) return (int)Math.Clamp(l, int.MinValue, int.MaxValue);
        return null;
    }

    private static double? TryDouble(JsonElement obj, string prop) =>
        obj.TryGetProperty(prop, out var el) && el.ValueKind == JsonValueKind.Number && el.TryGetDouble(out var d)
            ? d
            : null;

    private static string? ExtractBasename(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return null;
        var trimmed = path.Trim().TrimEnd('/', '\\');
        if (trimmed.Length == 0) return null;
        var idx = trimmed.LastIndexOfAny(['/', '\\']);
        var name = idx >= 0 ? trimmed[(idx + 1)..] : trimmed;
        return name.Length == 0 ? null : name;
    }

    private static string FirstLine(string text)
    {
        var idx = text.IndexOfAny(['\r', '\n']);
        return idx >= 0 ? text[..idx] : text;
    }

    private static string Truncate(string text, int limit)
    {
        var trimmed = text.Trim();
        return trimmed.Length <= limit ? trimmed : trimmed[..limit] + "…";
    }
}
