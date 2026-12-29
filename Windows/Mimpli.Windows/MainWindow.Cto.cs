using System.IO;
using System.Text.Json;
using System.Windows.Threading;
using Mimpli.Windows.Cto;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Control;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private CtoWorkerManager? ctoWorkerManager;
    private readonly CtoAgentCatalog? agentCatalog;
    private CtoPanel? ctoPanel;
    private CtoSidebarPanel? ctoSidebarPanel;
    private CtoScope? ctoScope;

    private CtoScope EnsureCtoScope()
    {
        if (ctoScope is not null)
            return ctoScope;
        ctoScope = new CtoScope(this, state);
        ctoScope.Changed += () =>
        {
            RenderSidebar();
            ctoSidebarPanel?.Refresh();
            ctoPanel?.RefreshScope();
            QueueSave();
        };
        return ctoScope;
    }

    private CtoWorkerManager EnsureCtoWorkerManager()
    {
        if (ctoWorkerManager is not null)
            return ctoWorkerManager;

        ctoWorkerManager = new CtoWorkerManager(state, agentCatalog)
        {
            TargetsProvider = BuildEnabledCtoTargets,
            ExtraEnvironmentProvider = BuildCtoExtraEnvironment,
            PeekabooStatusProvider = CtoPeekabooBridge.Inspect
        };

        ctoWorkerManager.WorkersChanged += shouldPersist =>
        {
            _ = Dispatcher.InvokeAsync(() =>
            {
                if (closing) return;
                ctoPanel?.RefreshWorkersUi();
                RenderAgentsPanel();
                RenderRail();
                if (shouldPersist)
                    QueueSave();
            }, DispatcherPriority.Background);
        };

        ctoWorkerManager.WorkerFinished += worker =>
        {
            _ = Dispatcher.InvokeAsync(() =>
            {
                if (closing) return;
                // Whatever page is shown, even before the CTO page was ever opened.
                EnsureCtoPanel().NotifyWorkerFinished(worker);
                RenderAgentsPanel();
                RenderRail();
                QueueSave();
            }, DispatcherPriority.Background);
        };

        return ctoWorkerManager;
    }

    private CtoPanel EnsureCtoPanel()
    {
        return ctoPanel ??= new CtoPanel(
            owner: this,
            workspace: state,
            workerManager: EnsureCtoWorkerManager(),
            chatableStore: chatableStore,
            scope: EnsureCtoScope(),
            getTargets: BuildEnabledCtoTargets,
            getWslDistributions: GetKnownWslDistributions,
            getExtraEnv: BuildCtoExtraEnvironment,
            machineColor: MachineColor,
            queueSave: QueueSave,
            openLink: OpenCtoProofLink,
            dictationClient: dictation.NewClient(),
            resumeInTerminal: ResumeCtoInTerminal);
    }

    private void ResumeCtoInTerminal(ChatableAgentKind agent, string conversationId, ExecutionLocation location)
    {
        SwitchView(WorkspaceViewKind.Projects);
        var session = AddSession(location, requestedName: "CTO");
        var pane = Pane(session, session.ActiveTab, session.ActiveTab.ActivePane);
        _ = SendCommandWhenRunningAsync(
            pane, ChatableAgentClient.BuildResumeTerminalCommand(agent.ToWireName(), conversationId, location));
    }

    private CtoSidebarPanel EnsureCtoSidebarPanel()
    {
        return ctoSidebarPanel ??= new CtoSidebarPanel(
            workspace: state,
            scope: EnsureCtoScope(),
            getWslDistributions: GetKnownWslDistributions,
            machineColor: MachineColor,
            queueSave: QueueSave);
    }

    private IReadOnlyList<CtoScopeTarget> BuildEnabledCtoTargets()
    {
        var enabledIds = state.Cto.EnabledProjectIds.ToHashSet();
        var targets = new List<CtoScopeTarget>();

        foreach (var project in state.Projects.Where(p => !p.IsArchived && enabledIds.Contains(p.Id)))
        {
            var machineName = project.Location.Kind == HostKind.Ssh
                ? state.Connections.FirstOrDefault(c => c.Id == project.Location.ConnectionId)?.Name
                : null;
            targets.Add(new CtoScopeTarget
            {
                Id = project.Id,
                Label = machineName is not null
                    ? $"{machineName}:{project.Name}"
                    : (project.Location.Kind == HostKind.Wsl ? $"{project.Location.Distribution}:{project.Name}" : project.Name),
                HostKind = project.Location.Kind,
                Directory = project.Location.Directory,
                Distribution = project.Location.Distribution,
                ConnectionId = project.Location.ConnectionId,
                MachineName = machineName,
                ProjectId = project.Id
            });
        }

        targets.AddRange(state.Cto.ExtraTargets);
        return targets;
    }

    private IReadOnlyDictionary<string, string?> BuildCtoExtraEnvironment()
    {
        var env = new Dictionary<string, string?>(StringComparer.Ordinal)
        {
            ["MIMPLI_CTO_TAB_ID"] = state.Cto.TabId.ToString("D")
        };

        if (control is not null)
        {
            var controlExe = control.Address.Executable ?? ControlServer.ResolveControlExecutable();
            env["MIMPLI_CONTROL_CONFIG"] = control.Registration;
            env["MIMPLI_CONTROL_EXE"] = controlExe;

            var controlDir = Path.GetDirectoryName(controlExe);
            if (!string.IsNullOrWhiteSpace(controlDir))
            {
                var currentPath = Environment.GetEnvironmentVariable("PATH") ?? "";
                if (!currentPath.Contains(controlDir, StringComparison.OrdinalIgnoreCase))
                    env["PATH"] = controlDir + Path.PathSeparator + currentPath;
            }
        }

        return env;
    }

    private IReadOnlyList<LiveAgentEntry> BuildCtoWorkerAgentEntries()
    {
        var workers = EnsureCtoWorkerManager().Workers;
        var list = new List<LiveAgentEntry>();
        foreach (var worker in workers)
        {
            if (worker.Lifecycle == CtoWorkerLifecycle.Closed)
                continue;
            var agentKind = SessionAgentKindExtensions.Parse(worker.Agent.ToWireName());
            list.Add(new LiveAgentEntry(
                Key: $"cto-worker:{worker.Id:D}",
                Agent: agentKind,
                State: worker.ToAgentProgramState(),
                SessionId: Guid.Empty,
                PaneId: null,
                ChatableTabId: null,
                ProjectId: worker.TargetId,
                ProjectName: worker.MachineName ?? worker.Distribution ?? "",
                ConversationTitle: worker.Name,
                ConnectionId: worker.ConnectionId,
                Distribution: worker.Distribution,
                ActivitySince: worker.UpdatedAt,
                IsChatable: false,
                IsCtoWorker: true,
                CtoWorkerId: worker.Id,
                CtoTabId: state.Cto.TabId));
        }
        return list;
    }

    private void OpenCtoProofLink(string target)
    {
        if (string.IsNullOrWhiteSpace(target))
            return;
        if (target.StartsWith("http://", StringComparison.OrdinalIgnoreCase) ||
            target.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
        {
            OpenUrl(target);
            return;
        }
        if (File.Exists(target) || Directory.Exists(target))
        {
            OpenUrl(target);
            return;
        }
        OpenUrl(target);
    }

    private async Task<object> ControlCtoActionAsync(string tool, JsonElement args, CancellationToken cancellation)
    {
        var manager = EnsureCtoWorkerManager();
        var tabId = Id(args, "tab_id") ?? state.Cto.TabId;
        if (tabId != state.Cto.TabId)
            throw new InvalidOperationException($"Unknown CTO tab_id: {tabId:D}. Active CTO tab_id is {state.Cto.TabId:D}.");

        switch (tool)
        {
            case "mimpli_cto_worker_spawn":
            {
                var record = await manager.SpawnWorkerAsync(new CtoWorkerSpawnOptions(
                    Prompt: String(args, "prompt") ?? "",
                    Name: String(args, "name"),
                    Path: String(args, "path"),
                    Agent: ChatableAgentExtensions.TryParseAgent(String(args, "agent")),
                    Model: String(args, "model"),
                    Effort: String(args, "effort"),
                    Isolated: Flag(args, "isolated"),
                    TargetId: Id(args, "target_id"),
                    ConnectionId: Id(args, "connection_id"),
                    ComputerUse: Flag(args, "computer_use")), cancellation);
                return record.ToControlDictionary(includeTranscript: false);
            }

            case "mimpli_cto_worker_send":
            {
                var workerId = Id(args, "worker_id")!.Value;
                var updated = manager.SendToWorker(workerId, String(args, "prompt") ?? "");
                return updated.ToControlDictionary(includeTranscript: false);
            }

            case "mimpli_cto_worker_list":
                return new
                {
                    tab_id = state.Cto.TabId.ToString("D"),
                    screen_access_mode = state.Cto.ScreenAccessMode.ToWireValue(),
                    targets = BuildEnabledCtoTargets().Select(t => new
                    {
                        target_id = t.Id.ToString("D"),
                        label = t.EffectiveLabel,
                        directory = t.Directory,
                        host_kind = t.HostKind.ToString().ToLowerInvariant(),
                        distribution = t.Distribution,
                        connection_id = t.ConnectionId
                    }).ToArray(),
                    workers = manager.Workers.Select(static w => w.ToControlDictionary(includeTranscript: false)).ToArray()
                };

            case "mimpli_cto_worker_read":
            {
                var workerId = Id(args, "worker_id")!.Value;
                var worker = manager.FindWorker(workerId) ?? throw Missing("CTO worker");
                var maxChars = Number(args, "max_chars", 8000);
                return worker.ToControlDictionary(includeTranscript: true, maxChars: maxChars);
            }

            case "mimpli_cto_worker_stop":
            {
                var workerId = Id(args, "worker_id")!.Value;
                return manager.StopWorker(workerId).ToControlDictionary(includeTranscript: false);
            }

            case "mimpli_cto_worker_remove":
            {
                var workerId = Id(args, "worker_id")!.Value;
                manager.RemoveWorker(workerId);
                return new { worker_id = workerId.ToString("D"), removed = true };
            }

            case "mimpli_cto_peekaboo":
            {
                var pkArgs = ParseStringList(args, "args") ?? [];
                var exec = await CtoPeekabooBridge.RunAsync(
                    args: pkArgs,
                    mode: state.Cto.ScreenAccessMode,
                    cancellation: cancellation);
                return exec.ToControlDictionary(state.Cto.TabId);
            }

            default:
                throw new InvalidOperationException($"Unknown CTO tool: {tool}.");
        }
    }
}
