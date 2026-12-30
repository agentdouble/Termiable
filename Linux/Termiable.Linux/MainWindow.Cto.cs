using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Control;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;
using Termiable.Linux.Cto;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;
using Termiable.Linux.Voice;

namespace Termiable.Linux;

internal sealed partial class MainWindow
{
    private CtoAgentCatalog? ctoAgentCatalog;
    private CtoWorkerManager? ctoWorkerManager;
    private LinuxCtoScope? ctoScope;
    private LinuxCtoNotificationService? ctoNotifications;
    private LinuxDictationService? linuxDictation;
    private LinuxCtoSidebar? ctoSidebar;
    private LinuxCtoView? ctoView;

    public int? MachineAccentIndex(Guid? connectionId)
    {
        if (connectionId is not Guid cid)
            return null;
        var idx = state.Connections.FindIndex(c => c.Id == cid);
        return idx >= 0 ? idx % WorkspaceTheme.MachineAccents.Length : null;
    }

    public CtoAgentCatalog EnsureCtoAgentCatalog() =>
        ctoAgentCatalog ??= new CtoAgentCatalog();

    public LinuxCtoNotificationService EnsureCtoNotificationService() =>
        ctoNotifications ??= new LinuxCtoNotificationService(() => state.Cto.Notifications, WindowHandle);

    public LinuxDictationService EnsureLinuxDictationService() =>
        linuxDictation ??= new LinuxDictationService();

    public LinuxCtoScope EnsureCtoScope()
    {
        if (ctoScope is not null)
            return ctoScope;
        ctoScope = new LinuxCtoScope(this);
        ctoScope.Changed += RefreshCtoViewsAfterWorkspaceChange;
        return ctoScope;
    }

    public CtoWorkerManager EnsureCtoWorkerManager()
    {
        if (ctoWorkerManager is not null)
            return ctoWorkerManager;

        ctoWorkerManager = new CtoWorkerManager(state, EnsureCtoAgentCatalog())
        {
            TargetsProvider = () => CtoProjectControl.BuildEnabledTargets(state),
            ExtraEnvironmentProvider = BuildCtoExtraEnvironment,
            PeekabooStatusProvider = CtoPeekabooBridge.Inspect
        };

        ctoWorkerManager.WorkersChanged += shouldPersist =>
        {
            GtkUi.Dispatch(() =>
            {
                if (disposed) return;
                ctoView?.RefreshWorkersUi();
                RefreshRunningAgentsPanel();
                RebuildRailMachineButtons();
                if (shouldPersist)
                    MarkWorkspaceDirty();
            });
        };

        ctoWorkerManager.WorkerFinished += worker =>
        {
            GtkUi.Dispatch(() =>
            {
                if (disposed) return;
                EnsureCtoView().NotifyWorkerFinished(worker);
                RefreshRunningAgentsPanel();
                RebuildRailMachineButtons();
                MarkWorkspaceDirty();
            });
        };

        return ctoWorkerManager;
    }

    public LinuxCtoSidebar EnsureCtoSidebar()
    {
        if (ctoSidebar is not null)
            return ctoSidebar;
        ctoSidebar = new LinuxCtoSidebar(state, EnsureCtoScope(), () =>
        {
            MarkWorkspaceDirty();
            ctoView?.RefreshScope();
        });
        RetainSidebarWidget(ctoSidebar.RootWidget);
        return ctoSidebar;
    }

    public LinuxCtoView EnsureCtoView()
    {
        if (ctoView is not null)
            return ctoView;
        ctoView = new LinuxCtoView(
            mainWindow: this,
            workspace: state,
            workerManager: EnsureCtoWorkerManager(),
            chatableStore: chatableStore,
            scope: EnsureCtoScope(),
            notifications: EnsureCtoNotificationService(),
            dictation: EnsureLinuxDictationService(),
            extraEnvProvider: BuildCtoExtraEnvironment,
            resumeInTerminal: ResumeCtoInTerminal,
            queueSave: MarkWorkspaceDirty);
        ParkCanvasWidget(ctoView.RootWidget);
        return ctoView;
    }

    public IReadOnlyDictionary<string, string?> BuildCtoExtraEnvironment()
    {
        var env = new Dictionary<string, string?>(StringComparer.Ordinal)
        {
            ["MIMPLI_CTO_TAB_ID"] = state.Cto.TabId.ToString("D")
        };

        var controlExe = controlServer.Address.Executable ?? ControlServer.ResolveControlExecutable();
        env["MIMPLI_CONTROL_CONFIG"] = controlServer.Registration;
        env["MIMPLI_CONTROL_EXE"] = controlExe;

        var controlDir = Path.GetDirectoryName(controlExe);
        if (!string.IsNullOrWhiteSpace(controlDir))
        {
            var currentPath = Environment.GetEnvironmentVariable("PATH") ?? "";
            if (!currentPath.Split(Path.PathSeparator).Contains(controlDir, StringComparer.Ordinal))
                env["PATH"] = controlDir + Path.PathSeparator + currentPath;
        }
        return env;
    }

    private IReadOnlyList<LiveAgentEntry> BuildCtoWorkerAgentEntries()
    {
        var workers = ctoWorkerManager?.Workers ?? state.Cto.Workers;
        if (workers.Count == 0)
            return [];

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
                ProjectName: worker.MachineName ?? "CTO",
                ConversationTitle: worker.Name,
                ConnectionId: worker.ConnectionId,
                Distribution: null,
                ActivitySince: worker.UpdatedAt,
                IsChatable: false,
                IsCtoWorker: true,
                CtoWorkerId: worker.Id,
                CtoTabId: state.Cto.TabId));
        }
        return list;
    }

    public void OpenCtoProofLink(string target)
    {
        if (string.IsNullOrWhiteSpace(target))
            return;
        GtkUi.OpenExternally(target);
    }

    private void ResumeCtoInTerminal(ChatableAgentKind agent, string conversationId, ExecutionLocation location)
    {
        SwitchView(WorkspaceViewKind.Projects);
        _ = Task.Run(async () =>
        {
            try
            {
                var (session, pane, _) = await CreateSessionAsync(
                    projectId: null, spaceId: null, connectionId: location.ConnectionId, name: "CTO", isolated: false);
                var cmd = ChatableAgentClient.BuildResumeTerminalCommand(agent.ToWireName(), conversationId, location);
                await Task.Delay(350);
                GtkUi.Dispatch(() =>
                {
                    if (FindOpenPane(pane.Id) is { } found && found.Pane.IsRunning)
                        found.Pane.SendInput(cmd + "\r");
                });
            }
            catch (Exception ex)
            {
                GtkUi.Dispatch(() => GtkDialogs.ShowInfo(WindowHandle, "Terminal CTO", ex.Message));
            }
        });
    }

    public void OnProjectArchiveChangedFromCto(ProjectState project, bool archived)
    {
        if (archived)
        {
            foreach (var sess in state.Sessions.Where(s => s.ProjectId == project.Id).ToArray())
            {
                if (sessionDocks.Remove(sess.Id, out var dock))
                {
                    UnregisterCanvasWidget(dock.RootWidget);
                    dock.Dispose();
                }
            }
            if (GetSelectedScopedSession() is null)
                state.SelectedSession = FirstNonArchivedSessionOnMachine(state.ActiveConnectionId)?.Id;
        }
    }

    public void RefreshCtoViewsAfterWorkspaceChange()
    {
        if (disposed) return;
        MarkWorkspaceDirty();
        RebuildSidebarHeaderAndTree();
        ctoSidebar?.Refresh();
        ctoView?.RefreshScope();
        archivedProjectsView.Refresh();
        RefreshRunningAgentsPanel();
        RebuildRailMachineButtons();
    }

    private void DisposeCtoResources()
    {
        ctoView?.Dispose();
        if (ctoView is not null)
            UnregisterCanvasWidget(ctoView.RootWidget);
        ctoWorkerManager?.Dispose();
        linuxDictation?.Dispose();
    }
}
