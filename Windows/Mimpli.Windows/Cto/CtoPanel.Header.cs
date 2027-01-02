using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Shell;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Cto;

// The 36 px band: scope on the left, what shapes the answers on the right.
internal sealed partial class CtoPanel
{
    private readonly TextBlock scopeLabel = new();
    private readonly TextBlock agentLabel = new();
    private readonly ContentControl agentIcon = new() { Focusable = false };
    private Button scopePill = null!;
    private Button agentPill = null!;
    private Button settingsButton = null!;
    private Button closedWorkersButton = null!;
    private Button detailButton = null!;
    private Button kanbanButton = null!;
    private Button moreButton = null!;
    private Popup? settingsFlyout;
    private CtoSettingsView? settingsView;

    private Border BuildHeader()
    {
        scopePill = Ui.Pill(Ui.MutedIcon(Icons.Folder, 13), scopeLabel, ShowScopeMenu, "Projets sur lesquels le CTO travaille");
        agentPill = Ui.Pill(agentIcon, agentLabel, ShowAgentMenu, "Agent avec lequel tu discutes");
        agentPill.Margin = new Thickness(6, 0, 4, 0);
        AutomationProperties.SetName(agentPill, "Agent de CTO");
        settingsButton = Ui.IconButton(Icons.Sliders, ShowSettingsFlyout, "Orchestrateur, écran et workers");
        closedWorkersButton = Ui.IconButton(Icons.History, ShowClosedWorkersDialog, "Workers terminés", iconSize: 16);
        detailButton = Ui.IconButton(Icons.Lines, ToggleReplyStyle, "Réponses détaillées");
        kanbanButton = Ui.IconButton(Icons.Kanban, ShowSettingsFlyout, "Mode Kanban : tickets dans Factory Studio");
        Ui.SetIconButtonOn(kanbanButton, true);
        moreButton = Ui.IconButton(MainWindow.DotsIcon(), ShowMoreMenu, "Autres actions");

        var right = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        foreach (var button in new[] { closedWorkersButton, detailButton, BuildContextGauge(), agentPill, kanbanButton, settingsButton, moreButton })
            right.Children.Add(button);
        foreach (var button in new[] { scopePill, closedWorkersButton, detailButton, agentPill, kanbanButton, settingsButton, moreButton })
            WindowChrome.SetIsHitTestVisibleInChrome(button, true);

        var row = new DockPanel { LastChildFill = false };
        DockPanel.SetDock(right, Dock.Right);
        row.Children.Add(right);
        DockPanel.SetDock(scopePill, Dock.Left);
        row.Children.Add(scopePill);

        var header = new Border
        {
            Height = MainWindow.BandHeight,
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(12, 0, MainWindow.CaptionReserve + 4, 0),
            Child = row
        };
        header.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        return header;
    }

    private void RefreshHeaderControls()
    {
        var cto = workspace.Cto;
        agentLabel.Text = cto.AgentKind.DisplayTitle();
        agentIcon.Content = Ui.AgentIcon(cto.AgentKind.ToWireName(), 13);
        composerHint.Text = $"Confier une tâche à CTO ({cto.AgentKind.DisplayTitle()})…";
        Ui.SetIconButtonOn(detailButton, cto.DetailedReplies);
        detailButton.ToolTip = cto.DetailedReplies ? "Réponses détaillées · activées" : "Réponses détaillées";

        kanbanButton.Visibility = cto.KanbanMode ? Visibility.Visible : Visibility.Collapsed;

        var count = getTargets().Count;
        scopeLabel.Text = count switch
        {
            0 => "Choisir des projets",
            1 => "1 projet",
            _ => $"{count} projets"
        };
        RefreshContextGauge();
    }

    private void ToggleReplyStyle()
    {
        workspace.Cto.DetailedReplies = !workspace.Cto.DetailedReplies;
        RefreshHeaderControls();
        queueSave();
    }

    private void ShowScopeMenu()
    {
        var items = new List<object>();
        foreach (var group in workspace.Projects
                     .Where(static project => !project.IsArchived)
                     .GroupBy(project => project.Location.Kind == HostKind.Local ? "" : project.Location.Label(workspace.Connections)))
        {
            if (items.Count > 0)
                items.Add(new Separator());
            foreach (var project in group)
            {
                MenuItem? item = null;
                item = Ui.Item(
                    group.Key.Length == 0 ? project.Name : $"{project.Name} — {group.Key}",
                    () =>
                    {
                        scope.SetEnabled(project, !scope.IsEnabled(project));
                        item!.IsChecked = scope.IsEnabled(project);
                    },
                    isChecked: scope.IsEnabled(project));
                item.StaysOpenOnClick = true;
                items.Add(item);
            }
        }

        if (workspace.Cto.ExtraTargets.Count > 0)
        {
            if (items.Count > 0)
                items.Add(new Separator());
            foreach (var target in workspace.Cto.ExtraTargets.ToArray())
                items.Add(Ui.Item(target.EffectiveLabel, () => scope.Remove(target), isChecked: true));
        }

        if (items.Count > 0)
            items.Add(new Separator());
        items.Add(Ui.Item("Ajouter un dossier…", () => scope.AddFolder(), icon: Ui.StrokeIcon(Icons.Plus, 13)));
        items.Add(Ui.Item("Ajouter un dossier de projets…", () => scope.ImportProjectsFolder(), icon: Ui.StrokeIcon(Icons.Folder, 13)));
        Ui.Menu(scopePill, [.. items]);
    }

    private void ShowAgentMenu()
    {
        RefreshCatalog();
        Ui.Menu(agentPill, [.. AgentItems()]);
    }

    /// <summary>The agents found on this PC. The one that answers now keeps its turn; the next message goes to the chosen one.</summary>
    internal IReadOnlyList<MenuItem> AgentItems()
    {
        var current = workspace.Cto.AgentKind;
        var snapshots = workerManager.Catalog.Snapshots;
        return CtoAgentChoices.Selectable(snapshots, current)
            .Select(agent => Ui.Item(
                CtoAgentChoices.Title(agent, snapshots),
                () => ChooseAgent(agent),
                icon: Ui.AgentIcon(agent.ToWireName(), 13),
                isChecked: agent == current))
            .ToArray();
    }

    private void ChooseAgent(ChatableAgentKind agent)
    {
        workspace.Cto.AgentKind = agent;
        RefreshHeaderControls();
        settingsView?.Refresh();
        queueSave();
    }

    private void ShowMoreMenu()
    {
        var briefing = Ui.Item("Faire le point", RequestBriefing);
        briefing.IsEnabled = activeTurn is null;
        Ui.Menu(
            moreButton,
            briefing,
            new Separator(),
            Ui.Item("Nouvelle conversation", ResetConversation),
            HistoryMenu());
    }

    private void ShowSettingsFlyout()
    {
        // Models come and go with the account: the choices are made against the current lists.
        RefreshCatalog();
        settingsView = new CtoSettingsView(workspace.Cto, workerManager.Catalog, getWslDistributions(), elsewhere =>
        {
            if (elsewhere) RefreshCatalog();
            RefreshHeaderControls();
            queueSave();
        });
        settingsFlyout = Ui.Flyout(settingsButton, settingsView.View, CtoSettingsView.Width);
        // Under the right end of the button: to its right, the window stops.
        settingsFlyout.HorizontalOffset = settingsButton.ActualWidth - CtoSettingsView.Width;
        settingsFlyout.Closed += (_, _) => settingsView = null;
        settingsFlyout.IsOpen = true;
        SettingsOpened++;
    }

    /// <summary>How many times the settings were opened: they close by themselves when the window is not active.</summary>
    internal int SettingsOpened { get; private set; }

    internal FrameworkElement PreviewSettings()
    {
        ShowSettingsFlyout();
        return (FrameworkElement)settingsFlyout!.Child;
    }

    private void RefreshCatalog() =>
        _ = workerManager.Catalog.RefreshAsync(workspace.Cto.OrchestratorLocation, workspace.Connections);

    private void OnCatalogChanged() => owner.Dispatcher.InvokeAsync(() =>
    {
        if (disposed) return;
        settingsView?.Refresh();
        RefreshContextGauge();
    });
}
