using System.IO;
using System.Text;
using System.Text.Json;
using Termiable.Core.Chatable;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;

namespace Termiable.Core.Cto;

public sealed record CtoWorkerSpawnOptions(
    string Prompt,
    string? Name = null,
    string? Path = null,
    ChatableAgentKind? Agent = null,
    string? Model = null,
    string? Effort = null,
    bool Isolated = false,
    Guid? TargetId = null,
    Guid? ConnectionId = null,
    bool ComputerUse = false);

/// <summary>
/// Manages headless CTO worker agents across Local Windows, WSL 2 distributions, and SSH machines.
/// Mirrors <c>Sources/ChatableModule/ChatableCTOEngine.swift</c>.
/// </summary>
public sealed class CtoWorkerManager : IDisposable
{
    private readonly WorkspaceState workspace;
    private readonly ChatableAgentClient agentClient = new();
    private readonly Dictionary<Guid, IChatableTurnHandle> activeHandles = [];
    private readonly object gate = new();

    public Func<IReadOnlyList<CtoScopeTarget>> TargetsProvider { get; set; } = static () => [];
    public Func<IReadOnlyDictionary<string, string?>>? ExtraEnvironmentProvider { get; set; }
    public Func<CtoPeekabooStatus>? PeekabooStatusProvider { get; set; }

    /// <summary>Models and efforts the workers can be given.</summary>
    public CtoAgentCatalog Catalog { get; }

    public event Action<bool>? WorkersChanged;
    public event Action<CtoWorkerRecord>? WorkerFinished;

    public CtoWorkerManager(WorkspaceState workspace, CtoAgentCatalog? catalog = null)
    {
        this.workspace = workspace;
        Catalog = catalog ?? new CtoAgentCatalog();
        foreach (var w in workspace.Cto.Workers)
            w.RestoreFromDisk();
    }

    public CtoState State => workspace.Cto;
    public IReadOnlyList<CtoWorkerRecord> Workers => workspace.Cto.Workers;
    public int RunningCount => workspace.Cto.Workers.Count(static w => w.Status == CtoWorkerStatus.Running);

    public CtoWorkerRecord? FindWorker(Guid id) =>
        workspace.Cto.Workers.FirstOrDefault(w => w.Id == id);

    public async Task<CtoWorkerRecord> SpawnWorkerAsync(CtoWorkerSpawnOptions options, CancellationToken cancellation = default)
    {
        var prompt = (options.Prompt ?? "").Trim();
        if (prompt.Length == 0)
            throw new InvalidOperationException("Le prompt du worker CTO ne peut pas être vide.");

        var cto = workspace.Cto;
        var targets = TargetsProvider();
        CtoScopeTarget? chosenTarget = null;
        ExecutionLocation baseLocation;
        string relativePath = ".";
        string? machineName = null;

        if (options.ComputerUse && !options.TargetId.HasValue && string.IsNullOrWhiteSpace(options.Path))
        {
            if (cto.ScreenAccessMode == CtoScreenAccessMode.Off)
                throw new InvalidOperationException("L’accès à l’écran est désactivé pour CTO. Activez « Voir l’écran » ou « Voir + Contrôler ».");
            baseLocation = ExecutionLocation.Home;
            relativePath = "Écran";
        }
        else
        {
            var (target, subpath) = ResolveTarget(options, targets);
            chosenTarget = target;
            baseLocation = ResolveLocationSubpath(target.Location, subpath);
            relativePath = string.IsNullOrWhiteSpace(subpath) || subpath == "."
                ? target.EffectiveLabel
                : $"{target.EffectiveLabel}/{subpath}";
            machineName = target.MachineName ?? target.Distribution;
        }

        await Catalog.EnsureLoadedAsync(cto.OrchestratorLocation, workspace.Connections, cancellation).ConfigureAwait(false);
        var runtimeDistribution = baseLocation.Kind == HostKind.Local ? CtoAgentChoices.Clean(cto.WorkerSettings.Distribution) : null;
        var snapshots = Catalog.For(runtimeDistribution is null
            ? baseLocation
            : new ExecutionLocation(HostKind.Wsl, baseLocation.Directory, runtimeDistribution));
        var launch = options.ComputerUse
            ? cto.ComputerUseSettings.Resolve(
                cto.AgentKind,
                cto.GetModelOverride(cto.AgentKind),
                cto.GetEffortOverride(cto.AgentKind),
                snapshots)
            : cto.WorkerSettings.ResolveLaunch(
                cto.AgentKind,
                options.Agent,
                options.Model,
                options.Effort,
                snapshots);

        var workerId = Guid.NewGuid();
        var displayName = !string.IsNullOrWhiteSpace(options.Name)
            ? options.Name.Trim()
            : (options.ComputerUse && relativePath == "Écran" ? "Écran" : relativePath);

        string? worktreePath = null;
        string? worktreeBranch = null;
        if (options.Isolated)
        {
            var (wtPath, wtBranch) = await CreateWorktreeAsync(baseLocation, cto.TabId, workerId, displayName, cancellation)
                .ConfigureAwait(false);
            worktreePath = wtPath;
            if (baseLocation.UsesWindowsPaths)
            {
                var runtime = await ChatableAgentRuntime.ResolveAsync(launch.Agent, baseLocation, runtimeDistribution, cancellation: cancellation)
                    .ConfigureAwait(false);
                if (runtime.Location.Kind == HostKind.Wsl) GitWorktreeLink.MakeRelative(wtPath);
            }
            worktreeBranch = wtBranch;
        }

        var turn = new CtoWorkerTurn { Prompt = prompt };
        var record = new CtoWorkerRecord
        {
            Id = workerId,
            Name = displayName,
            Agent = launch.Agent,
            Model = launch.Model,
            Effort = launch.Effort,
            LaunchNotice = launch.Notice,
            RelativePath = relativePath,
            HostKind = baseLocation.Kind,
            Directory = baseLocation.Directory,
            Distribution = baseLocation.Distribution,
            TargetId = chosenTarget?.Id,
            ConnectionId = baseLocation.ConnectionId,
            MachineName = machineName,
            RuntimeDistribution = runtimeDistribution,
            WorktreePath = worktreePath,
            WorktreeBranch = worktreeBranch,
            Status = CtoWorkerStatus.Running,
            LiveActivity = "Démarrage…",
            Turns = [turn],
            IsComputerUse = options.ComputerUse,
            CreatedAt = DateTimeOffset.UtcNow,
            UpdatedAt = DateTimeOffset.UtcNow
        };

        var effectivePrompt = options.ComputerUse
            ? CtoPromptBuilder.ComputerUseWorkerPrompt(
                prompt,
                cto.TabId,
                cto.ScreenAccessMode,
                (PeekabooStatusProvider ?? CtoPeekabooBridge.Inspect)())
            : prompt;

        lock (gate)
        {
            cto.Workers.Add(record);
        }

        WorkersChanged?.Invoke(true);
        LaunchTurn(record, turn, effectivePrompt);
        return record;
    }

    public CtoWorkerRecord SendToWorker(
        Guid workerId,
        string rawPrompt,
        ChatableAgentKind? requestedAgent = null,
        string? requestedModel = null,
        string? requestedEffort = null)
    {
        var prompt = (rawPrompt ?? "").Trim();
        if (prompt.Length == 0)
            throw new InvalidOperationException("Le prompt du worker CTO ne peut pas être vide.");

        var worker = FindWorker(workerId)
                     ?? throw new InvalidOperationException($"Worker CTO introuvable : {workerId:D}");
        if (worker.Status == CtoWorkerStatus.Running)
            throw new InvalidOperationException($"L’agent « {worker.Name} » est déjà en cours d’exécution.");

        if (worker.IsComputerUse && workspace.Cto.ScreenAccessMode == CtoScreenAccessMode.Off)
            throw new InvalidOperationException("L’accès à l’écran est désactivé pour CTO.");

        var cto = workspace.Cto;
        if (!(worker.IsComputerUse && requestedAgent is null && requestedModel is null && requestedEffort is null))
        {
            var snapshots = Catalog.For(worker.Location);
            var launch = cto.WorkerSettings.ResolveResume(
                cto.AgentKind,
                worker.AgentKind,
                worker.UsedModel ?? worker.Model,
                worker.UsedEffort ?? worker.Effort,
                worker.IsResumable,
                requestedAgent,
                requestedModel,
                requestedEffort,
                snapshots);
            var agentChanged = !worker.IsResumable && launch.Agent != worker.AgentKind;
            var modelChanged = !string.Equals(launch.Model, worker.Model, StringComparison.Ordinal)
                || (worker.UsedModel is not null && !string.Equals(worker.UsedModel, launch.Model, StringComparison.Ordinal));
            var effortChanged = !string.Equals(launch.Effort, worker.Effort, StringComparison.Ordinal)
                || (worker.UsedEffort is not null && !string.Equals(worker.UsedEffort, launch.Effort, StringComparison.Ordinal));
            if (agentChanged)
                worker.AgentKind = launch.Agent;
            if (agentChanged || modelChanged || effortChanged)
            {
                worker.Model = launch.Model;
                worker.Effort = launch.Effort;
                worker.UsedModel = null;
                worker.UsedEffort = null;
            }
            worker.LaunchNotice = launch.Notice;
        }

        var turn = new CtoWorkerTurn { Prompt = prompt };
        worker.Status = CtoWorkerStatus.Running;
        worker.ClosedAt = null;
        worker.LiveActivity = worker.IsResumable ? "Reprise…" : "Démarrage…";
        worker.LiveOutputPreview = null;
        worker.LastError = null;
        worker.Turns.Add(turn);
        worker.UpdatedAt = DateTimeOffset.UtcNow;

        var effectivePrompt = worker.IsComputerUse
            ? CtoPromptBuilder.ComputerUseWorkerPrompt(
                prompt,
                workspace.Cto.TabId,
                workspace.Cto.ScreenAccessMode,
                (PeekabooStatusProvider ?? CtoPeekabooBridge.Inspect)())
            : prompt;

        WorkersChanged?.Invoke(true);
        LaunchTurn(worker, turn, effectivePrompt);
        return worker;
    }

    public CtoWorkerRecord StopWorker(Guid workerId)
    {
        var worker = FindWorker(workerId)
                     ?? throw new InvalidOperationException($"Worker CTO introuvable : {workerId:D}");

        IChatableTurnHandle? handle;
        lock (gate)
        {
            activeHandles.Remove(workerId, out handle);
        }
        handle?.Cancel();

        if (worker.Status == CtoWorkerStatus.Running)
        {
            worker.Status = CtoWorkerStatus.Cancelled;
            worker.LiveActivity = null;
            worker.LiveOutputPreview = null;
            worker.UpdatedAt = DateTimeOffset.UtcNow;
            if (worker.Turns.LastOrDefault() is { FinishedAt: null } lastTurn)
                lastTurn.FinishedAt = DateTimeOffset.UtcNow;
        }
        WorkersChanged?.Invoke(true);
        return worker;
    }

    public CtoWorkerRecord CloseWorker(Guid workerId)
    {
        var worker = FindWorker(workerId)
                     ?? throw new InvalidOperationException($"Worker CTO introuvable : {workerId:D}");
        if (worker.Status == CtoWorkerStatus.Running)
            throw new InvalidOperationException($"Arrêtez d’abord l’agent « {worker.Name} » avant de le clôturer.");
        worker.ClosedAt ??= DateTimeOffset.UtcNow;
        worker.UpdatedAt = DateTimeOffset.UtcNow;
        WorkersChanged?.Invoke(true);
        return worker;
    }

    public void RemoveWorker(Guid workerId)
    {
        var worker = FindWorker(workerId)
                     ?? throw new InvalidOperationException($"Worker CTO introuvable : {workerId:D}");
        if (worker.Status == CtoWorkerStatus.Running)
            throw new InvalidOperationException($"Arrêtez d’abord l’agent « {worker.Name} » avant de le supprimer.");

        lock (gate)
        {
            workspace.Cto.Workers.Remove(worker);
        }
        WorkersChanged?.Invoke(true);
    }

    public void RemoveClosedWorkers()
    {
        int removed;
        lock (gate)
        {
            removed = workspace.Cto.Workers.RemoveAll(static w => w.Lifecycle == CtoWorkerLifecycle.Closed);
        }
        if (removed > 0)
            WorkersChanged?.Invoke(true);
    }

    public void StopAll()
    {
        IChatableTurnHandle[] handles;
        lock (gate)
        {
            handles = [.. activeHandles.Values];
            activeHandles.Clear();
        }
        foreach (var h in handles)
            h.Cancel();
    }

    private void LaunchTurn(CtoWorkerRecord worker, CtoWorkerTurn turn, string prompt)
    {
        var extraEnv = ExtraEnvironmentProvider?.Invoke();
        var request = new ChatableTurnRequest(
            Agent: worker.Agent,
            Prompt: prompt,
            Location: worker.EffectiveLocation,
            Connections: workspace.Connections,
            ConversationId: worker.ConversationId,
            TabId: workspace.Cto.TabId,
            Model: worker.Model,
            Effort: worker.Effort,
            ExtraEnvironment: extraEnv)
        {
            RuntimeDistribution = worker.RuntimeDistribution
        };

        var buffer = new StringBuilder();
        var handle = agentClient.StartTurn(
            request,
            update =>
            {
                var shouldPersist = false;
                switch (update)
                {
                    case ChatableStreamUpdate.ConversationId cid:
                        worker.ConversationId = cid.Id;
                        shouldPersist = true;
                        break;
                    case ChatableStreamUpdate.RuntimeResolved runtime when worker.HostKind == HostKind.Local:
                        worker.RuntimeDistribution = runtime.Distribution;
                        shouldPersist = true;
                        break;
                    case ChatableStreamUpdate.Model model:
                        worker.UsedModel = model.Id;
                        break;
                    case ChatableStreamUpdate.TextDelta delta:
                        buffer.Append(delta.Delta);
                        turn.Response = buffer.ToString();
                        break;
                    case ChatableStreamUpdate.Activity act:
                        worker.LiveActivity = act.Label;
                        break;
                    case ChatableStreamUpdate.ActivityLog log:
                        if (!string.IsNullOrWhiteSpace(log.Entry))
                            turn.Activities.Add(log.Entry);
                        break;
                    case ChatableStreamUpdate.LiveOutput live:
                        worker.LiveOutputPreview = live.Preview;
                        break;
                    case ChatableStreamUpdate.Usage usage:
                        worker.Usage = worker.Usage is null ? usage.Summary : worker.Usage.Merged(usage.Summary);
                        break;
                    case ChatableStreamUpdate.RemoteRunStarted started:
                        worker.RemoteRunId = started.RunId;
                        shouldPersist = true;
                        break;
                }
                worker.UpdatedAt = DateTimeOffset.UtcNow;
                WorkersChanged?.Invoke(shouldPersist);
            },
            outcome =>
            {
                lock (gate)
                {
                    activeHandles.Remove(worker.Id);
                }

                worker.LiveActivity = null;
                worker.LiveOutputPreview = null;
                worker.RemoteRunId = null;
                turn.FinishedAt = DateTimeOffset.UtcNow;
                worker.UpdatedAt = DateTimeOffset.UtcNow;

                var notifyFinished = false;
                switch (outcome)
                {
                    case ChatableTurnOutcome.Succeeded ok:
                        if (!string.IsNullOrWhiteSpace(ok.Result.ConversationId))
                            worker.ConversationId = ok.Result.ConversationId;
                        turn.Response = string.IsNullOrWhiteSpace(ok.Result.ResponseText)
                            ? buffer.ToString()
                            : ok.Result.ResponseText;
                        if (ok.Result.Usage is { } u)
                            worker.Usage = worker.Usage is null ? u : worker.Usage.Merged(u);
                        turn.Conclusion = string.IsNullOrWhiteSpace(ok.Result.Conclusion)
                            ? CtoText.ConclusionIn(turn.Response)
                            : ok.Result.Conclusion.Trim();
                        worker.LastSummary = turn.Conclusion;
                        worker.LastError = null;
                        worker.Status = CtoWorkerStatus.Done;
                        worker.ClosedAt = DateTimeOffset.UtcNow;

                        var extracted = CtoWorkerArtifactsExtractor.Extract($"{turn.Response}\n\n{turn.Conclusion}", worker.EffectiveDirectory);
                        if (!extracted.IsEmpty)
                        {
                            worker.TestLinks = CtoWorkerArtifactsExtractor.DeduplicateLinks(extracted.Links.Concat(worker.TestLinks));
                            worker.Screenshots = CtoWorkerArtifactsExtractor.DeduplicateScreenshots(extracted.Screenshots.Concat(worker.Screenshots));
                        }
                        notifyFinished = true;
                        break;

                    case ChatableTurnOutcome.Failed fail:
                        turn.Error = fail.ErrorMessage;
                        // How far it got, rather than the result of an earlier turn.
                        worker.LastSummary = CtoText.ConclusionIn(turn.Response);
                        worker.LastError = fail.ErrorMessage;
                        worker.Status = CtoWorkerStatus.Error;
                        notifyFinished = true;
                        break;

                    case ChatableTurnOutcome.Cancelled:
                        worker.LastSummary = CtoText.ConclusionIn(turn.Response);
                        worker.Status = CtoWorkerStatus.Cancelled;
                        break;
                }

                WorkersChanged?.Invoke(true);
                if (notifyFinished)
                    WorkerFinished?.Invoke(worker);
            });

        lock (gate)
        {
            activeHandles[worker.Id] = handle;
        }
    }

    private static (CtoScopeTarget Target, string? Subpath) ResolveTarget(
        CtoWorkerSpawnOptions options,
        IReadOnlyList<CtoScopeTarget> targets)
    {
        if (targets.Count == 0)
            throw new InvalidOperationException("Aucun projet n’est activé pour CTO. Activez au moins un projet dans la barre latérale CTO.");

        var cleanPath = CleanSubpath(options.Path);
        if (options.TargetId is Guid tid)
        {
            var found = targets.FirstOrDefault(t => t.Id == tid)
                        ?? throw new InvalidOperationException($"Projet CTO introuvable : {tid:D}");
            return (found, cleanPath);
        }

        var candidates = options.ConnectionId is Guid cid
            ? targets.Where(t => t.ConnectionId == cid).ToArray()
            : targets.ToArray();

        if (cleanPath is null)
        {
            if (candidates.Length == 1)
                return (candidates[0], null);
            throw new InvalidOperationException($"Précisez le projet avec target_id. Projets possibles : {string.Join(", ", candidates.Select(t => t.EffectiveLabel))}");
        }

        // Exact absolute path containment
        if (WindowsRemoteShell.LooksLikeWindowsPath(cleanPath) || cleanPath.StartsWith('/') || cleanPath.StartsWith("~/"))
        {
            var containing = candidates.Where(t => t.ContainsPath(cleanPath)).OrderByDescending(t => t.Directory.Length).ToArray();
            if (containing.Length >= 1)
                return (containing[0], cleanPath);
            if (candidates.Length == 1)
                return (candidates[0], cleanPath);
            throw new InvalidOperationException($"Chemin hors des projets CTO autorisés : {cleanPath}");
        }

        // Match by label or folder name prefix
        foreach (var t in candidates)
        {
            if (cleanPath.Equals(t.EffectiveLabel, StringComparison.OrdinalIgnoreCase) ||
                cleanPath.Equals(t.FolderName, StringComparison.OrdinalIgnoreCase))
            {
                return (t, null);
            }
            if (cleanPath.StartsWith(t.EffectiveLabel + "/", StringComparison.OrdinalIgnoreCase))
                return (t, cleanPath[(t.EffectiveLabel.Length + 1)..]);
            if (cleanPath.StartsWith(t.FolderName + "/", StringComparison.OrdinalIgnoreCase))
                return (t, cleanPath[(t.FolderName.Length + 1)..]);
        }

        if (candidates.Length == 1)
            return (candidates[0], cleanPath);

        throw new InvalidOperationException($"Précisez le projet avec target_id. Projets possibles : {string.Join(", ", candidates.Select(t => t.EffectiveLabel))}");
    }

    private static ExecutionLocation ResolveLocationSubpath(ExecutionLocation root, string? subpath)
    {
        if (string.IsNullOrWhiteSpace(subpath) || subpath == ".")
            return root;

        if (root.UsesWindowsPaths)
        {
            var rootFull = Path.TrimEndingDirectorySeparator(Path.GetFullPath(AppChannel.ExpandHome(root.Directory)));
            var combined = Path.IsPathFullyQualified(subpath)
                ? Path.GetFullPath(subpath)
                : Path.GetFullPath(Path.Combine(rootFull, subpath));
            if (!combined.Equals(rootFull, StringComparison.OrdinalIgnoreCase) &&
                !combined.StartsWith(rootFull + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
            {
                throw new InvalidOperationException($"Chemin hors du dossier autorisé : {subpath}");
            }
            return root with { Directory = combined };
        }

        var normalizedSubpath = root.Kind == HostKind.Wsl
            ? WslPaths.ToWslPath(subpath)
            : subpath;

        if (normalizedSubpath.Split('/').Contains(".."))
            throw new InvalidOperationException($"Chemin hors du dossier autorisé : {subpath}");

        if (normalizedSubpath.StartsWith('/') || normalizedSubpath.StartsWith("~/"))
            return root with { Directory = normalizedSubpath };

        return root with { Directory = root.Combine(normalizedSubpath) };
    }

    private async Task<(string Path, string Branch)> CreateWorktreeAsync(
        ExecutionLocation location,
        Guid tabId,
        Guid workerId,
        string slug,
        CancellationToken cancellation)
    {
        var safeSlug = SanitizeSlug(slug);
        var shortId = workerId.ToString("N")[..8];
        var branch = string.IsNullOrEmpty(safeSlug) ? $"cto/{shortId}" : $"cto/{safeSlug}-{shortId}";

        if (location.Kind == HostKind.Ssh && SshSessions.IsWindowsHost(location.Connection(workspace.Connections)))
        {
            var conn = location.Connection(workspace.Connections);
            var cmd = WindowsRemoteShell.CreateWorktreeCommand(location.Directory, tabId, workerId, branch);
            var res = await CommandRunner.Execute(new(ExecutionLocation.SshExe, [.. conn.Arguments(false), cmd]), seconds: 60, cancellation: cancellation)
                .ConfigureAwait(false);
            if (res.ExitCode != 0)
                throw new InvalidOperationException(WindowsRemoteShell.CleanStderr(res.StderrText));
            using var doc = JsonDocument.Parse(res.StdoutText.Trim());
            return (doc.RootElement.GetProperty("path").GetString()!, doc.RootElement.GetProperty("branch").GetString()!);
        }

        var repoRoot = CommandRunner.Decode(
            await CommandRunner.Run(location.Command(workspace.Connections, "git", "rev-parse", "--show-toplevel"), seconds: 15, cancellation: cancellation)
                .ConfigureAwait(false)).Trim();
        var commit = CommandRunner.Decode(
            await CommandRunner.Run(location.Command(workspace.Connections, "git", "rev-parse", "--verify", "HEAD^{commit}"), seconds: 15, cancellation: cancellation)
                .ConfigureAwait(false)).Trim();
        var prefix = CommandRunner.Decode(
            await CommandRunner.Run(location.Command(workspace.Connections, "git", "rev-parse", "--show-prefix"), seconds: 15, cancellation: cancellation)
                .ConfigureAwait(false)).Trim().TrimEnd('/');

        var repoLoc = location with { Directory = repoRoot };
        string destination;
        if (location.Kind == HostKind.Local)
        {
            var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            var wtBase = Path.Combine(home, ".local", "share", "termish", "cto-worktrees", tabId.ToString("D"), workerId.ToString("D"));
            Directory.CreateDirectory(wtBase);
            destination = Path.Combine(wtBase, Path.GetFileName(Path.TrimEndingDirectorySeparator(repoRoot)));
        }
        else
        {
            var home = location with { Directory = "~" };
            var rel = $".local/share/termish/cto-worktrees/{tabId:D}/{workerId:D}";
            var wtBase = CommandRunner.Decode(
                await CommandRunner.Run(home.Command(workspace.Connections, "/bin/sh", "-c", "mkdir -p -- \"$HOME/$1\" && cd -- \"$HOME/$1\" && pwd -P", "mimpli", rel), seconds: 15, cancellation: cancellation)
                    .ConfigureAwait(false)).Trim();
            var repoName = repoRoot.TrimEnd('/').Split('/').Last();
            destination = wtBase.TrimEnd('/') + "/" + repoName;
        }

        await CommandRunner.Run(repoLoc.Command(workspace.Connections, "git", "worktree", "add", "-b", branch, "--", destination, commit), seconds: 60, cancellation: cancellation)
            .ConfigureAwait(false);

        var effectivePath = string.IsNullOrEmpty(prefix)
            ? destination
            : (location.UsesWindowsPaths ? Path.Combine(destination, prefix.Replace('/', '\\')) : destination.TrimEnd('/') + "/" + prefix);
        return (effectivePath, branch);
    }

    private static string? CleanSubpath(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var v = raw.Trim();
        while (v.StartsWith("./", StringComparison.Ordinal)) v = v[2..];
        if (v.Length > 1) v = v.TrimEnd('/', '\\');
        return v.Length == 0 || v == "." ? null : v;
    }

    private static string SanitizeSlug(string raw)
    {
        var sb = new StringBuilder();
        var lastDash = false;
        foreach (var ch in raw.ToLowerInvariant())
        {
            if (char.IsAsciiLetterOrDigit(ch))
            {
                sb.Append(ch);
                lastDash = false;
            }
            else if (!lastDash && sb.Length > 0)
            {
                sb.Append('-');
                lastDash = true;
            }
            if (sb.Length >= 28) break;
        }
        return sb.ToString().Trim('-');
    }

    public void Dispose() => StopAll();
}
