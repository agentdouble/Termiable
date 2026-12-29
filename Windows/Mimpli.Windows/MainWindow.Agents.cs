using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using Termiable.Core.Agents;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

// Running agents, pinned at the bottom of the sidebar on every page.
internal sealed partial class MainWindow
{
    private const double AgentsHeaderHeight = 38;
    private const double AgentRowHeight = 28;
    private const double AgentRowSpacing = 3;

    private readonly ContentControl agentsHeaderSign = new() { VerticalAlignment = VerticalAlignment.Center };
    private readonly Button agentsHeader = new();
    private bool agentsCollapsed;

    private void BuildAgentsPanel()
    {
        agentsPanelBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        agentsPanelBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var title = Ui.Label("Agents", size: 12.5, bold: true);
        var row = new DockPanel { Background = Brushes.Transparent, LastChildFill = true };
        DockPanel.SetDock(agentsHeaderSign, Dock.Right);
        agentsHeaderSign.Margin = new Thickness(0, 0, 14, 0);
        row.Children.Add(agentsHeaderSign);
        title.Margin = new Thickness(13, 0, 0, 0);
        row.Children.Add(title);

        agentsHeader.Content = row;
        agentsHeader.Template = BareTemplate;
        agentsHeader.Height = AgentsHeaderHeight;
        agentsHeader.Cursor = Cursors.Hand;
        agentsHeader.FocusVisualStyle = Ui.ShellStyle("FocusVisual");
        AutomationProperties.SetName(agentsHeader, "Agents");
        agentsHeader.Click += (_, _) =>
        {
            agentsCollapsed = !agentsCollapsed;
            RenderAgentsPanel();
        };
        agentsHeader.ContextMenu = new ContextMenu();
        agentsHeader.ContextMenuOpening += (_, e) =>
        {
            e.Handled = true;
            MenuItem Order(string text, bool recent) => Ui.Item(text, () =>
            {
                state.Preferences.SidebarAgentsSortRecent = recent;
                RenderAgentsPanel();
                QueueSave();
            }, isChecked: state.Preferences.SidebarAgentsSortRecent == recent);
            Ui.Menu(agentsHeader, Order("Trier par état", false), Order("Trier par activité récente", true));
        };

        var dock = new DockPanel();
        DockPanel.SetDock(agentsHeader, Dock.Top);
        dock.Children.Add(agentsHeader);
        agentsListScroll.Content = agentsListStack;
        dock.Children.Add(agentsListScroll);
        agentsPanelBorder.Child = dock;
    }

    private IReadOnlyList<LiveAgentEntry> BuildLiveAgentEntries()
    {
        var livePaneMap = new Dictionary<Guid, LivePaneAgentInfo>();
        foreach (var (paneId, pane) in panes)
        {
            if (pane.GetLiveAgentInfo() is { } info)
                livePaneMap[paneId] = info;
        }

        var liveChatMap = new Dictionary<Guid, LiveChatableAgentInfo>();
        foreach (var (tabId, chatPanel) in chatables)
            liveChatMap[tabId] = chatPanel.GetLiveAgentInfo();

        return SidebarAgentsAggregator.BuildEntries(
            state,
            livePaneMap,
            liveChatMap,
            ctoWorkers: BuildCtoWorkerAgentEntries());
    }

    internal void RenderAgentsPanel()
    {
        var entries = BuildLiveAgentEntries();
        agentsListStack.Children.Clear();

        var waiting = entries.Count(static entry => SignFor(entry) == ActivitySign.Waiting);
        // Folding the list must not hide that someone waits.
        agentsHeaderSign.Content = agentsCollapsed && waiting > 0 ? Ui.SignView(ActivitySign.Waiting) : null;
        agentsHeader.IsEnabled = entries.Count > 0;
        agentsHeader.ToolTip = entries.Count == 0 ? "Aucun agent en cours"
            : agentsCollapsed ? "Déplier les agents" : "Replier les agents";

        var showList = entries.Count > 0 && !agentsCollapsed;
        agentsSplitter.Visibility = showList ? Visibility.Visible : Visibility.Collapsed;
        agentsListScroll.Visibility = showList ? Visibility.Visible : Visibility.Collapsed;
        if (!showList)
        {
            sidebarLayoutGrid.RowDefinitions[1].Height = new GridLength(AgentsHeaderHeight + 1);
            return;
        }

        // Never taller than its rows; past the height the user chose, the list scrolls.
        var fitting = AgentsHeaderHeight + 1 + entries.Count * (AgentRowHeight + AgentRowSpacing) + 10;
        var chosen = Math.Clamp(state.Preferences.SidebarAgentsHeight, 90, 520);
        sidebarLayoutGrid.RowDefinitions[1].Height = new GridLength(Math.Min(fitting, chosen));

        var ordered = SidebarAgentsAggregator.OrderedForPanel(entries, state.Preferences.SidebarAgentsSortRecent);
        for (var i = 0; i < ordered.Count; i++)
            agentsListStack.Children.Add(BuildAgentEntryRow(ordered[i], i + 1));
    }

    private static ActivitySign SignFor(LiveAgentEntry entry) =>
        entry is { IsCtoWorker: true, State: AgentProgramState.Blocked } ? ActivitySign.Paused : Ui.SignFor(entry.State);

    private FrameworkElement BuildAgentEntryRow(LiveAgentEntry entry, int position)
    {
        var isSelected = activeView == WorkspaceViewKind.Projects &&
                         active?.Id == entry.SessionId &&
                         ((entry.PaneId.HasValue && active.ActiveTab.ActivePane.Id == entry.PaneId.Value && active.FocusedDockTab == active.ActiveTab.Id) ||
                          (entry.ChatableTabId.HasValue && active.FocusedDockTab == entry.ChatableTabId.Value));

        var accent = MachineColor(entry.ConnectionId, entry.Distribution);
        var night = Ui.Theme.IsNight;
        Brush Fill(double nightAmount, double dayAmount) => new SolidColorBrush(Ui.MachineTint(accent, nightAmount, dayAmount));

        var card = new Border
        {
            Height = AgentRowHeight - 2,
            CornerRadius = new CornerRadius(6),
            BorderThickness = new Thickness(1),
            Background = isSelected ? Fill(0.16, 0.12) : Fill(0.075, 0.055),
            BorderBrush = isSelected ? Fill(0.48, 0.38) : Fill(0.20, 0.16)
        };

        var row = new DockPanel();
        var mark = new Border
        {
            Width = 2.5,
            Height = 12,
            CornerRadius = new CornerRadius(1.25),
            Margin = new Thickness(1, 0, 5, 0),
            Background = Ui.Brush(accent, night ? 0.8 : 0.85),
            VerticalAlignment = VerticalAlignment.Center
        };
        row.Children.Add(mark);

        var icon = Ui.AgentIcon(entry.Agent, 13);
        icon.Margin = new Thickness(0, 0, 8, 0);
        icon.VerticalAlignment = VerticalAlignment.Center;
        row.Children.Add(icon);

        var sign = Ui.SignView(SignFor(entry), 13);
        sign.Margin = new Thickness(6, 0, 7, 0);
        DockPanel.SetDock(sign, Dock.Right);
        row.Children.Add(sign);

        if (entry.IsCtoWorker)
        {
            var badge = Ui.Label("CTO", size: 9, muted: true, bold: true, mono: true);
            badge.Margin = new Thickness(6, 0, 0, 0);
            DockPanel.SetDock(badge, Dock.Right);
            row.Children.Add(badge);
        }

        var line = Ui.Label(entry.ConversationTitle, size: 12);
        line.TextTrimming = TextTrimming.CharacterEllipsis;
        if (!string.IsNullOrWhiteSpace(entry.ProjectName) &&
            !string.Equals(entry.ProjectName, entry.ConversationTitle, StringComparison.OrdinalIgnoreCase))
        {
            line.Inlines.Clear();
            line.Inlines.Add(entry.ConversationTitle);
            var project = new System.Windows.Documents.Run($"  {entry.ProjectName}");
            project.SetResourceReference(System.Windows.Documents.TextElement.ForegroundProperty, Ui.KeyMuted);
            line.Inlines.Add(project);
        }
        row.Children.Add(line);
        card.Child = row;

        var status = entry.State.ToStatusLabel();
        var hint = position <= SidebarAgentsAggregator.MaxShortcutCount ? $" · Ctrl+{position}" : "";
        var name = $"{entry.Agent.ToDisplayName()} · {entry.ConversationTitle} · {status}";
        var button = new Button
        {
            Content = card,
            Template = BareTemplate,
            Margin = new Thickness(0, 0, 0, AgentRowSpacing + 2),
            Cursor = Cursors.Hand,
            ToolTip = name + hint,
            FocusVisualStyle = Ui.ShellStyle("FocusVisual")
        };
        AutomationProperties.SetName(button, name);
        if (!isSelected)
        {
            button.MouseEnter += (_, _) =>
            {
                card.Background = Fill(0.13, 0.095);
                card.BorderBrush = Fill(0.36, 0.28);
            };
            button.MouseLeave += (_, _) =>
            {
                card.Background = Fill(0.075, 0.055);
                card.BorderBrush = Fill(0.20, 0.16);
            };
        }
        button.Click += (_, _) => JumpToAgent(entry);
        return button;
    }

    private void JumpToAgent(LiveAgentEntry entry)
    {
        if (entry.IsCtoWorker)
        {
            SwitchView(WorkspaceViewKind.Cto);
            if (entry.CtoWorkerId is Guid wid)
                EnsureCtoPanel().InspectWorker(wid);
            RenderAgentsPanel();
            return;
        }

        var session = state.Sessions.FirstOrDefault(s => s.Id == entry.SessionId);
        if (session is null)
            return;

        state.ActiveConnectionId = entry.ConnectionId;
        state.ActiveDistribution = entry.ConnectionId.HasValue ? null : entry.Distribution;
        activeView = WorkspaceViewKind.Projects;
        UpdateSidebarModeForView();
        RenderRail();
        RenderSidebar();

        if (entry.PaneId is Guid paneId)
            SelectSession(session, paneId: paneId);
        else if (entry.ChatableTabId is Guid chatTabId)
            SelectSession(session, dockTabId: chatTabId);
        else
            SelectSession(session);

        RenderAgentsPanel();
    }
}
