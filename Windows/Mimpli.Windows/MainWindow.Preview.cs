using System.Windows;
using Mimpli.Windows.Voice;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Identity;
using Termiable.Core.Voice;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

/// <summary>Entry points used by <c>--capture-preview</c> and the self-tests to drive the real window.</summary>
internal sealed partial class MainWindow
{
    internal void PreviewAppearance(InterfaceAppearanceMode mode)
    {
        state.Preferences.AppearanceMode = mode;
        UpdateAppearance();
    }

    internal void PreviewToggleSidebar() => ToggleSidebar();

    internal void PreviewMachine(Guid? connectionId, string? distribution) => SelectMachine(connectionId, distribution);

    internal void PreviewSession(Guid sessionId)
    {
        if (state.Sessions.FirstOrDefault(session => session.Id == sessionId) is { } session)
            SelectSession(session);
    }

    internal void PreviewTerminalInput(string text)
    {
        foreach (var pane in panes.Values)
            pane.Send(text);
    }

    /// <summary>The panel reads its conversation once, when it opens: write it, then open a new panel.</summary>
    internal void PreviewCtoConversation(IEnumerable<ChatableMessage> messages)
    {
        var transcript = chatableStore.LoadTranscript(state.Cto.TabId);
        transcript.Messages = [.. messages];
        chatableStore.SaveTranscript(state.Cto.TabId, transcript);
        ctoPanel?.Dispose();
        ctoPanel = null;
        SwitchView(WorkspaceViewKind.Cto);
    }

    internal void PreviewDictation(DictationPhase phase, string note = "") =>
        EnsureCtoPanel().PreviewDictation(phase, note);

    internal void PreviewDictatedText(string words) => EnsureCtoPanel().InsertDictation(words);

    internal GlobalDictation PreviewGlobalDictation => globalDictation!;

    internal FrameworkElement PreviewCtoSettings() => EnsureCtoPanel().PreviewSettings();

    internal IReadOnlyList<System.Windows.Controls.MenuItem> PreviewCtoAgentItems() => EnsureCtoPanel().AgentItems();

    internal int PreviewCtoSettingsOpened => EnsureCtoPanel().SettingsOpened;

    internal IReadOnlyList<System.Windows.Controls.MenuItem> PreviewCtoHistory() => EnsureCtoPanel().HistoryItems();

    internal void PreviewCtoProject(ProjectState project, bool enabled) =>
        EnsureCtoScope().SetEnabled(state.Projects.Single(candidate => candidate.Id == project.Id), enabled);

    internal void PreviewCtoComposer(string text) => EnsureCtoPanel().PreviewComposer(text);

    /// <summary>What CTO does when it asks for a worker without choosing its agent.</summary>
    internal Task<CtoWorkerRecord> PreviewSpawnWorker(string prompt) =>
        EnsureCtoWorkerManager().SpawnWorkerAsync(new CtoWorkerSpawnOptions(prompt));

    /// <summary>Loading a profile cancels its running workers: put one back at work for the picture.</summary>
    internal void PreviewRunningWorker(string name, string activity)
    {
        foreach (var worker in state.Cto.Workers.Where(worker => worker.Name == name))
        {
            worker.Status = CtoWorkerStatus.Running;
            worker.LastError = null;
            worker.LiveActivity = activity;
        }
        ctoPanel?.RefreshWorkersUi();
        ctoSidebarPanel?.Refresh();
        RenderAgentsPanel();
    }
}
