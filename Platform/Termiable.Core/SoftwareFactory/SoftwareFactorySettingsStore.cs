using System.Globalization;
using System.IO;
using System.Text.Json;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Kanban;
using Termiable.Core.Terminal;

namespace Termiable.Core.SoftwareFactory;

public enum SFRoleId
{
    Coordinator = 0,
    Worker = 1,
    Reviewer = 2,
    BugHunter = 3,
    Ideator = 4,
    Merger = 5,
    Unblocker = 6
}

public static class SFRoleIdExtensions
{
    public static readonly IReadOnlyList<SFRoleId> AllRoles =
    [
        SFRoleId.Coordinator,
        SFRoleId.Worker,
        SFRoleId.Reviewer,
        SFRoleId.BugHunter,
        SFRoleId.Ideator,
        SFRoleId.Merger,
        SFRoleId.Unblocker
    ];

    public static string ToWireValue(this SFRoleId role) => role switch
    {
        SFRoleId.Coordinator => "coordinator",
        SFRoleId.Worker => "worker",
        SFRoleId.Reviewer => "reviewer",
        SFRoleId.BugHunter => "bug-hunter",
        SFRoleId.Ideator => "ideator",
        SFRoleId.Merger => "merger",
        SFRoleId.Unblocker => "unblocker",
        _ => "coordinator"
    };

    public static string Label(this SFRoleId role) => role switch
    {
        SFRoleId.Coordinator => "Coordinateur",
        SFRoleId.Worker => "Builder",
        SFRoleId.Reviewer => "Reviewer",
        SFRoleId.BugHunter => "Chasseur de bugs",
        SFRoleId.Ideator => "Idées",
        SFRoleId.Merger => "Mergeur",
        SFRoleId.Unblocker => "Débloqueur",
        _ => "Coordinateur"
    };

    public static SFRoleId? FallbackRole(this SFRoleId role) => role switch
    {
        SFRoleId.BugHunter => SFRoleId.Reviewer,
        SFRoleId.Ideator => SFRoleId.Coordinator,
        SFRoleId.Merger => SFRoleId.Reviewer,
        SFRoleId.Unblocker => SFRoleId.Coordinator,
        _ => null
    };

    public static bool TryParse(string? raw, out SFRoleId role)
    {
        switch (raw?.Trim().ToLowerInvariant())
        {
            case "coordinator": role = SFRoleId.Coordinator; return true;
            case "worker": role = SFRoleId.Worker; return true;
            case "reviewer": role = SFRoleId.Reviewer; return true;
            case "bug-hunter" or "bug_hunter" or "bughunter": role = SFRoleId.BugHunter; return true;
            case "ideator": role = SFRoleId.Ideator; return true;
            case "merger": role = SFRoleId.Merger; return true;
            case "unblocker": role = SFRoleId.Unblocker; return true;
            default:
                role = default;
                return false;
        }
    }
}

public enum SFProviderId
{
    Codex = 0,
    Claude = 1,
    Agy = 2,
    Agy2 = 3
}

public static class SFProviderIdExtensions
{
    public static readonly IReadOnlyList<SFProviderId> AllProviders =
    [
        SFProviderId.Codex,
        SFProviderId.Claude,
        SFProviderId.Agy,
        SFProviderId.Agy2
    ];

    private static readonly IReadOnlyList<string> CodexEfforts = ["low", "medium", "high", "xhigh", "max", "ultra"];
    private static readonly IReadOnlyList<string> StandardEfforts = ["low", "medium", "high", "xhigh", "max"];

    public static string ToWireValue(this SFProviderId provider) => provider switch
    {
        SFProviderId.Codex => "codex",
        SFProviderId.Claude => "claude",
        SFProviderId.Agy => "agy",
        SFProviderId.Agy2 => "agy2",
        _ => "codex"
    };

    public static string Label(this SFProviderId provider) => provider switch
    {
        SFProviderId.Codex => "Codex",
        SFProviderId.Claude => "Claude Code",
        SFProviderId.Agy => "Antigravity (agy)",
        SFProviderId.Agy2 => "Antigravity 2 (agy2)",
        _ => "Codex"
    };

    public static string ShortLabel(this SFProviderId provider) => provider switch
    {
        SFProviderId.Codex => "Codex",
        SFProviderId.Claude => "Claude",
        SFProviderId.Agy => "Agy",
        SFProviderId.Agy2 => "Agy2",
        _ => "Codex"
    };

    public static IReadOnlyList<string> SupportedEfforts(this SFProviderId provider) =>
        provider == SFProviderId.Codex ? CodexEfforts : StandardEfforts;

    public static bool TryParse(string? raw, out SFProviderId provider)
    {
        switch (raw?.Trim().ToLowerInvariant())
        {
            case "codex": provider = SFProviderId.Codex; return true;
            case "claude": provider = SFProviderId.Claude; return true;
            case "agy": provider = SFProviderId.Agy; return true;
            case "agy2": provider = SFProviderId.Agy2; return true;
            default:
                provider = default;
                return false;
        }
    }
}

public sealed record SFModelOption(string Id, string Label);

public sealed record SFRoleConfig(SFProviderId Provider, string Effort, string? Model);

public sealed record SFProjectIdeasPolicy(
    string Project,
    string RepoPath,
    bool Enabled,
    int MaxIdeas,
    string Guidance);

public sealed record SFSettingsSnapshot(
    bool SfAvailable,
    string? SfBinaryPath,
    string SfHomePath,
    bool DatabasePresent,
    IReadOnlyDictionary<SFRoleId, SFRoleConfig> Roles,
    SFAllocation Allocation,
    IReadOnlyList<SFProjectIdeasPolicy> Projects);

public delegate Task<CommandResult> SoftwareFactoryCliRunner(
    KanbanMachineTarget target,
    IReadOnlyList<string> sfSubArguments,
    int timeoutSeconds,
    CancellationToken cancellation);

/// <summary>
/// Reads and updates SoftwareFactory's 7 AI roles × 4 providers, model discovery, effort levels,
/// 4 parallel allocation counters, and per-project Ideator policy locally, in WSL, and over SSH (<c>rpc/sf_settings.py</c>).
/// </summary>
public sealed class SoftwareFactorySettingsStore
{
    private readonly string? explicitBinaryPath;
    private readonly SoftwareFactoryCliRunner cliRunner;

    public string SfHomePath { get; }
    public KanbanMachineTarget Target { get; set; }
    public RemoteKanbanBridge RemoteBridge { get; set; }

    public SoftwareFactorySettingsStore(
        string? sfHomePath = null,
        string? binaryPath = null,
        KanbanMachineTarget? target = null,
        RemoteKanbanBridge? remoteBridge = null,
        SoftwareFactoryCliRunner? cliRunner = null)
    {
        SfHomePath = !string.IsNullOrWhiteSpace(sfHomePath)
            ? Path.GetFullPath(AppChannel.ExpandHome(sfHomePath))
            : AppChannel.SoftwareFactoryHome();
        explicitBinaryPath = binaryPath;
        Target = target ?? KanbanMachineTarget.Local;
        RemoteBridge = remoteBridge ?? RemoteKanbanBridge.Shared;
        this.cliRunner = cliRunner ?? DefaultCliRunnerAsync;
    }

    public string? ResolveLocalBinaryPath() =>
        SoftwareFactoryClient.ResolveLocalBinary(explicitBinaryPath);

    // MARK: - Snapshot Loading (Local SQLite + SSH/WSL rpc/sf_settings.py)

    public SFSettingsSnapshot LoadLocalSnapshot()
    {
        var binary = ResolveLocalBinaryPath();
        var dbPath = Path.Combine(SfHomePath, "factory.sqlite3");
        var dbPresent = File.Exists(dbPath);

        var settingsMap = new Dictionary<string, string>(StringComparer.Ordinal);
        var projectRows = new List<(string Name, string ProfileJson)>();

        if (dbPresent)
        {
            using var db = SqliteReader.TryOpen(dbPath);
            if (db is not null)
            {
                var kvs = db.Query(
                    "SELECT key, value FROM settings",
                    static row => (Key: row.GetString(0), Value: row.GetString(1)));
                foreach (var (k, v) in kvs)
                {
                    if (!string.IsNullOrEmpty(k) && v is not null)
                        settingsMap[k] = v;
                }

                var projs = db.Query(
                    "SELECT name, profile FROM projects ORDER BY name COLLATE NOCASE",
                    static row => (Name: row.GetString(0), Profile: row.GetString(1)));
                foreach (var (n, p) in projs)
                {
                    if (!string.IsNullOrEmpty(n) && p is not null)
                        projectRows.Add((n, p));
                }
            }
        }

        var roles = ParseRoles(settingsMap);
        var allocation = ParseLocalAllocation(settingsMap, SfHomePath);
        var projects = projectRows.Select(static r => ParseProjectIdeas(r.Name, r.ProfileJson)).ToList();

        return new SFSettingsSnapshot(
            SfAvailable: binary is not null,
            SfBinaryPath: binary,
            SfHomePath: SfHomePath,
            DatabasePresent: dbPresent,
            Roles: roles,
            Allocation: allocation,
            Projects: projects);
    }

    public async Task<SFSettingsSnapshot> LoadSnapshotAsync(
        KanbanMachineTarget? explicitTarget = null,
        int timeoutSeconds = 20,
        CancellationToken cancellation = default)
    {
        var activeTarget = explicitTarget ?? Target;
        if (!activeTarget.IsRemote)
            return LoadLocalSnapshot();

        var stdout = await RemoteBridge.RunRpcScriptAsync(
            activeTarget,
            "sf_settings.py",
            new Dictionary<string, object?>(),
            timeoutSeconds,
            cancellation).ConfigureAwait(false);

        return ParseRemoteSettingsSnapshot(stdout);
    }

    public static SFSettingsSnapshot ParseRemoteSettingsSnapshot(ReadOnlySpan<byte> utf8Json)
    {
        using var doc = JsonDocument.Parse(utf8Json.ToArray());
        var root = doc.RootElement;

        var sfBinary = root.TryGetProperty("sf_binary", out var binEl) && binEl.ValueKind == JsonValueKind.String
            ? KanbanTicket.CleanedOptional(binEl.GetString())
            : null;
        var sfHome = SFJson.Str(root, "sf_home", "~/.local/state/softwarefactory");
        var dbPresent = SFJson.Bool(root, "db_present");
        var tasksRunning = SFJson.Int(root, "tasks_running");
        var unblockersRunning = SFJson.Int(root, "unblockers_running");

        var settingsMap = new Dictionary<string, string>(StringComparer.Ordinal);
        if (root.TryGetProperty("settings", out var setEl) && setEl.ValueKind == JsonValueKind.Object)
        {
            foreach (var prop in setEl.EnumerateObject())
            {
                if (prop.Value.ValueKind == JsonValueKind.String && prop.Value.GetString() is { } val)
                    settingsMap[prop.Name] = val;
            }
        }

        var projects = new List<SFProjectIdeasPolicy>();
        if (root.TryGetProperty("projects", out var projEl) && projEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in projEl.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object)
                    continue;
                var name = SFJson.Str(item, "name");
                var profile = SFJson.Str(item, "profile");
                if (name.Length > 0)
                    projects.Add(ParseProjectIdeas(name, profile));
            }
        }

        return new SFSettingsSnapshot(
            SfAvailable: sfBinary is not null,
            SfBinaryPath: sfBinary,
            SfHomePath: sfHome,
            DatabasePresent: dbPresent,
            Roles: ParseRoles(settingsMap),
            Allocation: ParseAllocation(settingsMap, tasksRunning, unblockersRunning),
            Projects: projects);
    }

    // MARK: - CLI Mutations & Model Discovery

    public async Task<IReadOnlyDictionary<SFProviderId, IReadOnlyList<SFModelOption>>> FetchAvailableModelsAsync(
        KanbanMachineTarget? explicitTarget = null,
        int timeoutSeconds = 60,
        CancellationToken cancellation = default)
    {
        var stdout = await RunSfAsync(
            ["settings", "--list-models", "all"],
            explicitTarget,
            timeoutSeconds,
            cancellation).ConfigureAwait(false);
        return ParseModelsJson(stdout);
    }

    public async Task SaveRoleAsync(
        SFRoleId role,
        SFRoleConfig config,
        KanbanMachineTarget? explicitTarget = null,
        int timeoutSeconds = 60,
        CancellationToken cancellation = default)
    {
        ArgumentNullException.ThrowIfNull(config);
        var effort = NormalizeEffort(config.Effort, config.Provider);
        var args = new List<string>
        {
            "settings",
            "--role", role.ToWireValue(),
            "--provider", config.Provider.ToWireValue(),
            "--effort", effort
        };

        var trimmedModel = KanbanTicket.CleanedOptional(config.Model);
        if (trimmedModel is null)
        {
            args.Add("--default-model");
        }
        else
        {
            args.Add("--model");
            args.Add(trimmedModel);
        }

        _ = await RunSfAsync(args, explicitTarget, timeoutSeconds, cancellation).ConfigureAwait(false);
    }

    public async Task SaveAllocationAsync(
        SFAllocation allocation,
        KanbanMachineTarget? explicitTarget = null,
        int timeoutSeconds = 60,
        CancellationToken cancellation = default)
    {
        ArgumentNullException.ThrowIfNull(allocation);
        var args = new[]
        {
            "allocation",
            "--tasks", Math.Clamp(allocation.Tasks, 1, 20).ToString(CultureInfo.InvariantCulture),
            "--per-project", Math.Clamp(allocation.TasksPerProject, 0, 20).ToString(CultureInfo.InvariantCulture),
            "--workers", Math.Clamp(allocation.Workers, 1, 12).ToString(CultureInfo.InvariantCulture),
            "--unblockers", Math.Clamp(allocation.Unblockers, 1, 6).ToString(CultureInfo.InvariantCulture)
        };
        _ = await RunSfAsync(args, explicitTarget, timeoutSeconds, cancellation).ConfigureAwait(false);
    }

    public async Task SaveIdeasPolicyAsync(
        SFProjectIdeasPolicy policy,
        KanbanMachineTarget? explicitTarget = null,
        int timeoutSeconds = 60,
        CancellationToken cancellation = default)
    {
        ArgumentNullException.ThrowIfNull(policy);
        ArgumentException.ThrowIfNullOrWhiteSpace(policy.Project);

        var args = new List<string>
        {
            "ideas",
            "policy",
            policy.Project.Trim(),
            policy.Enabled ? "--on" : "--off",
            "--max", Math.Clamp(policy.MaxIdeas, 1, 20).ToString(CultureInfo.InvariantCulture)
        };

        var trimmedGuidance = KanbanTicket.CleanedOptional(policy.Guidance);
        if (trimmedGuidance is null)
        {
            args.Add("--clear-guidance");
        }
        else
        {
            args.Add("--guidance");
            args.Add(trimmedGuidance);
        }

        _ = await RunSfAsync(args, explicitTarget, timeoutSeconds, cancellation).ConfigureAwait(false);
    }

    public async Task<string> RunIdeasNowAsync(
        string project,
        KanbanMachineTarget? explicitTarget = null,
        int timeoutSeconds = 120,
        CancellationToken cancellation = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(project);
        var stdout = await RunSfAsync(
            ["ideas", "run", project.Trim()],
            explicitTarget,
            timeoutSeconds,
            cancellation).ConfigureAwait(false);
        return ParseIdeasRunSummary(stdout);
    }

    private async Task<string> RunSfAsync(
        IReadOnlyList<string> subArgs,
        KanbanMachineTarget? explicitTarget,
        int timeoutSeconds,
        CancellationToken cancellation)
    {
        var activeTarget = explicitTarget ?? Target;
        var result = await cliRunner(activeTarget, subArgs, timeoutSeconds, cancellation).ConfigureAwait(false);
        if (result.ExitCode == 0)
            return result.StdoutText;

        var errText = result.StderrText.Trim();
        var outText = result.StdoutText.Trim();
        var message = errText.Length > 0
            ? errText
            : outText.Length > 0
                ? outText
                : $"Échec de `sf` (code {result.ExitCode}).";
        throw new SoftwareFactoryException(SoftwareFactoryErrorKind.RpcFailed, message);
    }

    private Task<CommandResult> DefaultCliRunnerAsync(
        KanbanMachineTarget target,
        IReadOnlyList<string> subArgs,
        int timeoutSeconds,
        CancellationToken cancellation)
    {
        ConsoleCommand command;
        switch (target.Kind)
        {
            case HostKind.Local:
            {
                var binary = ResolveLocalBinaryPath()
                    ?? throw new SoftwareFactoryException(
                        SoftwareFactoryErrorKind.BinaryNotFound,
                        "Commande `sf` introuvable. Installe SoftwareFactory dans ~/.local/bin/sf.");

                string[] fullArgs = ["--home", SfHomePath, .. subArgs];
                command = new ConsoleCommand(
                    binary,
                    fullArgs,
                    Environment: SoftwareFactoryClient.BuildLocalProcessEnvironment());
                break;
            }

            case HostKind.Wsl:
            {
                var homeLocation = target.ToExecutionLocation("~");
                command = homeLocation.Command(
                    target.MergeConnections(),
                    "/bin/sh",
                    ["-c", SoftwareFactoryClient.RemoteSfPathExport + "exec sf \"$@\"", "mimpli", .. subArgs]);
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
                        SoftwareFactoryClient.RemoteSfPathExport + Posix.Command(["sf", .. subArgs])
                    ]);
                break;
            }

            default:
                throw new InvalidOperationException($"Unsupported target kind: {target.Kind}.");
        }

        return CommandRunner.Execute(command, seconds: timeoutSeconds, cancellation: cancellation);
    }

    // MARK: - Deterministic Settings & Output Parsers

    public static IReadOnlyDictionary<SFRoleId, SFRoleConfig> ParseRoles(IReadOnlyDictionary<string, string> settings)
    {
        ArgumentNullException.ThrowIfNull(settings);

        var legacyProvider = settings.TryGetValue("provider", out var lp) && SFProviderIdExtensions.TryParse(lp, out var parsedLp)
            ? parsedLp
            : SFProviderId.Codex;

        var legacyEffortRaw = settings.GetValueOrDefault($"effort:{legacyProvider.ToWireValue()}")
                              ?? settings.GetValueOrDefault("effort");
        var legacyEffort = NormalizeEffort(legacyEffortRaw, legacyProvider);

        var legacyModel = KanbanTicket.CleanedOptional(
            settings.GetValueOrDefault($"model:{legacyProvider.ToWireValue()}")
            ?? settings.GetValueOrDefault("model"));

        var legacyConfig = new SFRoleConfig(legacyProvider, legacyEffort, legacyModel);

        var explicitByRole = new Dictionary<SFRoleId, SFRoleConfig>();
        foreach (var role in SFRoleIdExtensions.AllRoles)
        {
            if (!settings.TryGetValue($"role:{role.ToWireValue()}", out var rawJson) ||
                string.IsNullOrWhiteSpace(rawJson))
            {
                continue;
            }

            try
            {
                using var doc = JsonDocument.Parse(rawJson);
                var obj = doc.RootElement;
                if (obj.ValueKind != JsonValueKind.Object)
                    continue;

                var provider = SFProviderIdExtensions.TryParse(SFJson.Str(obj, "provider"), out var p)
                    ? p
                    : legacyProvider;

                var effortRaw = KanbanTicket.CleanedOptional(SFJson.Str(obj, "effort"))
                                ?? settings.GetValueOrDefault($"effort:{provider.ToWireValue()}")
                                ?? settings.GetValueOrDefault("effort");
                var effort = NormalizeEffort(effortRaw, provider);

                var model = KanbanTicket.CleanedOptional(SFJson.Str(obj, "model"))
                            ?? KanbanTicket.CleanedOptional(
                                settings.GetValueOrDefault($"model:{provider.ToWireValue()}")
                                ?? settings.GetValueOrDefault("model"));

                explicitByRole[role] = new SFRoleConfig(provider, effort, model);
            }
            catch
            {
                // Ignore malformed role setting row and fall back cleanly.
            }
        }

        var result = new Dictionary<SFRoleId, SFRoleConfig>();
        foreach (var role in SFRoleIdExtensions.AllRoles)
        {
            if (explicitByRole.TryGetValue(role, out var direct))
            {
                result[role] = direct;
            }
            else if (role.FallbackRole() is { } fb && explicitByRole.TryGetValue(fb, out var fbCfg))
            {
                result[role] = fbCfg;
            }
            else
            {
                result[role] = legacyConfig;
            }
        }
        return result;
    }

    public static SFAllocation ParseLocalAllocation(IReadOnlyDictionary<string, string> settings, string sfHomePath)
    {
        var tasksRunning = 0;
        var runsDir = Path.Combine(sfHomePath, "runs");
        if (Directory.Exists(runsDir))
        {
            try
            {
                foreach (var dir in Directory.EnumerateDirectories(runsDir))
                {
                    var lockFile = Path.Combine(dir, "lock");
                    if (File.Exists(lockFile) && KanbanAgentActivityStore.IsLockHeld(lockFile))
                        tasksRunning++;
                }
            }
            catch { /* ignore unreadable runs directory */ }
        }

        var unblockersRunning = 0;
        var unblockJobsDir = Path.Combine(sfHomePath, "unblock", "jobs");
        if (Directory.Exists(unblockJobsDir))
        {
            try
            {
                foreach (var lockFile in Directory.EnumerateFiles(unblockJobsDir, "*.lock"))
                {
                    if (KanbanAgentActivityStore.IsLockHeld(lockFile))
                        unblockersRunning++;
                }
            }
            catch { /* ignore unreadable unblock jobs directory */ }
        }
        if (unblockersRunning == 0)
        {
            var legacyLock = Path.Combine(sfHomePath, "unblock", "unblocker.lock");
            if (File.Exists(legacyLock) && KanbanAgentActivityStore.IsLockHeld(legacyLock))
                unblockersRunning = 1;
        }

        return ParseAllocation(settings, tasksRunning, unblockersRunning);
    }

    public static SFAllocation ParseAllocation(
        IReadOnlyDictionary<string, string> settings,
        int tasksRunning,
        int unblockersRunning)
    {
        ArgumentNullException.ThrowIfNull(settings);
        var tasks = Math.Clamp(ParseIntSetting(settings, "kanban_max_parallel", 2), 1, 20);
        var perProject = Math.Clamp(ParseIntSetting(settings, "kanban_max_parallel_per_project", 0), 0, 20);
        var workers = Math.Clamp(ParseIntSetting(settings, "worker_parallel", 2), 1, 12);
        var unblockers = Math.Clamp(ParseIntSetting(settings, "unblock_max_parallel", 1), 1, 6);

        return new SFAllocation(
            Tasks: tasks,
            TasksPerProject: perProject,
            Workers: workers,
            Unblockers: unblockers,
            TasksRunning: tasksRunning,
            UnblockersRunning: unblockersRunning);
    }

    public static SFProjectIdeasPolicy ParseProjectIdeas(string name, string profileJson)
    {
        var repoPath = "";
        var enabled = false;
        var maxIdeas = 4;
        var guidance = "";

        if (!string.IsNullOrWhiteSpace(profileJson))
        {
            try
            {
                using var doc = JsonDocument.Parse(profileJson);
                var obj = doc.RootElement;
                if (obj.ValueKind == JsonValueKind.Object)
                {
                    repoPath = SFJson.Str(obj, "repo");
                    if (obj.TryGetProperty("ideas", out var ideas) && ideas.ValueKind == JsonValueKind.Object)
                    {
                        enabled = SFJson.Bool(ideas, "enabled");
                        maxIdeas = Math.Clamp(SFJson.Int(ideas, "max_ideas", 4), 1, 20);
                        guidance = SFJson.Str(ideas, "guidance").Trim();
                    }
                }
            }
            catch
            {
                // Keep defaults when profile JSON is malformed.
            }
        }

        return new SFProjectIdeasPolicy(
            Project: name,
            RepoPath: repoPath,
            Enabled: enabled,
            MaxIdeas: maxIdeas,
            Guidance: guidance);
    }

    public static IReadOnlyDictionary<SFProviderId, IReadOnlyList<SFModelOption>> ParseModelsJson(string stdout)
    {
        var result = new Dictionary<SFProviderId, IReadOnlyList<SFModelOption>>();
        if (string.IsNullOrWhiteSpace(stdout))
            return result;

        try
        {
            using var doc = JsonDocument.Parse(stdout);
            if (!doc.RootElement.TryGetProperty("models", out var modelsDict) ||
                modelsDict.ValueKind != JsonValueKind.Object)
            {
                return result;
            }

            foreach (var provider in SFProviderIdExtensions.AllProviders)
            {
                if (!modelsDict.TryGetProperty(provider.ToWireValue(), out var listEl) ||
                    listEl.ValueKind != JsonValueKind.Array)
                {
                    continue;
                }

                var options = new List<SFModelOption>();
                foreach (var entry in listEl.EnumerateArray())
                {
                    if (entry.ValueKind != JsonValueKind.Object)
                        continue;
                    var id = KanbanTicket.CleanedOptional(SFJson.Str(entry, "id"));
                    if (id is null)
                        continue;
                    var label = KanbanTicket.CleanedOptional(SFJson.Str(entry, "label")) ?? id;
                    options.Add(new SFModelOption(id, label));
                }
                result[provider] = options;
            }
        }
        catch
        {
            // Return empty map if command stdout is not JSON.
        }
        return result;
    }

    public static string ParseIdeasRunSummary(string stdout)
    {
        if (!string.IsNullOrWhiteSpace(stdout))
        {
            try
            {
                using var doc = JsonDocument.Parse(stdout);
                var root = doc.RootElement;
                if (root.ValueKind == JsonValueKind.Object)
                {
                    if (root.TryGetProperty("created", out var created) &&
                        created.ValueKind == JsonValueKind.Array &&
                        created.GetArrayLength() > 0)
                    {
                        return $"{created.GetArrayLength()} idée(s) ajoutée(s) dans le Kanban.";
                    }
                    if (KanbanTicket.CleanedOptional(SFJson.Str(root, "summary")) is { } summary)
                        return summary;
                }
            }
            catch
            {
                // Ignore non-JSON stdout and return standard summary.
            }
        }
        return "Génération d’idées terminée.";
    }

    public static string NormalizeEffort(string? raw, SFProviderId provider)
    {
        var cleaned = (raw ?? "").Trim().ToLowerInvariant();
        return provider.SupportedEfforts().Contains(cleaned, StringComparer.Ordinal)
            ? cleaned
            : "high";
    }

    private static int ParseIntSetting(IReadOnlyDictionary<string, string> settings, string key, int fallback) =>
        settings.TryGetValue(key, out var raw) &&
        int.TryParse(raw.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var parsed)
            ? parsed
            : fallback;
}
