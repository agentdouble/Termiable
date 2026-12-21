using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using Mimpli.Windows.Kanban;
using Termiable.Core.Execution;
using Termiable.Core.Kanban;
using Termiable.Core.SoftwareFactory;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.SoftwareFactory;

internal enum SoftwareFactorySubTab
{
    Activity = 0,
    QaBugs = 1,
    Unblocker = 2,
    Metrics = 3,
    Settings = 4
}

internal sealed class SoftwareFactoryPanel : IDisposable
{
    private const string CustomBranchSentinel = "__custom_branch__";

    private readonly Window owner;
    private readonly WorkspaceState workspace;
    private readonly Func<IReadOnlyList<string>> getWslDistributions;
    private readonly Action queueSave;
    private readonly Action<string> openUrl;
    private readonly SoftwareFactoryClient client = new();
    private readonly SoftwareFactorySettingsView settingsView;

    private readonly ComboBox machineCombo = new() { MinWidth = 140, Margin = new Thickness(0, 0, 6, 0) };
    private readonly ComboBox projectCombo = new() { MinWidth = 165, Margin = new Thickness(0, 0, 8, 0) };
    private readonly Ellipse serviceDot = new() { Width = 8, Height = 8, Margin = new Thickness(0, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock serviceBadgeText = new() { FontSize = 12, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center };
    private readonly Button serviceToggleBtn;
    private readonly Button globalPauseBtn;

    private readonly Dictionary<SoftwareFactorySubTab, Button> subTabButtons = [];
    private readonly ContentControl subTabHost = new();
    private readonly TextBlock errorBanner = new() { Margin = new Thickness(14, 6, 14, 2), TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
    private readonly TextBlock infoBanner = new() { Margin = new Thickness(14, 4, 14, 2), TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };

    private readonly ScrollViewer activityScroll = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    private readonly StackPanel activityStack = new() { Margin = new Thickness(16, 12, 16, 22), MaxWidth = 1120 };

    private readonly ScrollViewer qaScroll = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    private readonly StackPanel qaStack = new() { Margin = new Thickness(16, 12, 16, 22), MaxWidth = 1120 };

    private readonly ScrollViewer unblockScroll = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    private readonly StackPanel unblockStack = new() { Margin = new Thickness(16, 12, 16, 22), MaxWidth = 1120 };

    private readonly ScrollViewer metricsScroll = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    private readonly StackPanel metricsStack = new() { Margin = new Thickness(16, 12, 16, 22), MaxWidth = 1120 };

    // Unblocker form controls (preserve unsaved user edits across 5s background polls)
    private readonly CheckBox unblockEnabledCheck = new() { Content = "Activer le débloqueur automatique", Margin = new Thickness(0, 0, 18, 8) };
    private readonly CheckBox unblockAutoFixCheck = new() { Content = "Auto-corriger SoftwareFactory", Margin = new Thickness(0, 0, 18, 8) };
    private readonly TextBox unblockMaxAttemptsBox = new() { Width = 80, Margin = new Thickness(0, 4, 16, 8) };
    private readonly TextBox unblockCooldownBox = new() { Width = 96, Margin = new Thickness(0, 4, 16, 8) };
    private readonly TextBox unblockMaxParallelBox = new() { Width = 80, Margin = new Thickness(0, 4, 16, 8) };
    private bool suppressUnblockFormEvents;
    private bool unblockPolicyDirty;

    private readonly DispatcherTimer pollTimer;
    private KanbanMachineTarget activeTarget;
    private SoftwareFactorySubTab activeSubTab = SoftwareFactorySubTab.Activity;
    private SFOverviewSnapshot overview = SFOverviewSnapshot.Empty;
    private List<SFUsagePoint> usageHistoryPoints = [];
    private SFRoleChartMode chartMode = SFRoleChartMode.Periodic;
    private string bugStatusFilter = "open"; // "all" | "open" | "fixed"
    private string? selectedProject;
    private string? activeQaReportTitle;
    private string? activeQaReportJson;
    private string? activeUnblockReportTitle;
    private string? activeUnblockReportJson;
    private SFMemoryResponse? loadedMemory;
    private SFDesignResponse? loadedDesign;
    private bool suppressTopCombos;
    private bool pollInFlight;
    private int refreshVersion;
    private bool disposed;

    internal DockPanel View { get; } = new();

    private sealed record MachineChoice(KanbanMachineTarget Target, string Label)
    {
        public override string ToString() => Label;
    }

    private sealed record ProjectFilterChoice(string? Name, string Label)
    {
        public override string ToString() => Label;
    }

    internal SoftwareFactoryPanel(
        Window owner,
        WorkspaceState workspace,
        Func<IReadOnlyList<string>> getWslDistributions,
        Action queueSave,
        Action<string> openUrl)
    {
        this.owner = owner;
        this.workspace = workspace;
        this.getWslDistributions = getWslDistributions;
        this.queueSave = queueSave;
        this.openUrl = openUrl;

        activeTarget = KanbanMachineTarget.FromPreferences(workspace.Preferences, workspace.Connections);
        settingsView = new SoftwareFactorySettingsView(
            owner,
            workspace,
            getWslDistributions,
            activeTarget,
            showMachinePicker: false);

        View.SetResourceReference(Panel.BackgroundProperty, Ui.KeyCanvas);
        errorBanner.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
        infoBanner.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAccent);

        serviceToggleBtn = Ui.Button("Lancer", () => _ = ToggleServiceAsync(), "Démarrer ou arrêter le service SoftwareFactory");
        globalPauseBtn = Ui.Button("Pause", () => _ = ToggleGlobalPauseAsync(), "Mettre en pause ou reprendre tous les jobs");

        activityScroll.Content = activityStack;
        qaScroll.Content = qaStack;
        unblockScroll.Content = unblockStack;
        metricsScroll.Content = metricsStack;

        WireUnblockDirtyTracking();
        BuildLayout();

        pollTimer = new DispatcherTimer(DispatcherPriority.Background)
        {
            Interval = TimeSpan.FromSeconds(5.0)
        };
        pollTimer.Tick += (_, _) =>
        {
            if (View.IsVisible && owner.WindowState != WindowState.Minimized && !pollInFlight && activeSubTab != SoftwareFactorySubTab.Settings)
                _ = RefreshOverviewAsync(force: false);
        };

        View.Loaded += (_, _) =>
        {
            PopulateMachineSelector();
            pollTimer.Start();
            _ = RefreshOverviewAsync(force: true);
        };
        View.Unloaded += (_, _) => pollTimer.Stop();
    }

    internal void SelectSubTab(SoftwareFactorySubTab tab)
    {
        activeSubTab = tab;
        foreach (var (kind, btn) in subTabButtons)
            Ui.SetButtonSelected(btn, kind == tab);

        subTabHost.Content = tab switch
        {
            SoftwareFactorySubTab.Activity => activityScroll,
            SoftwareFactorySubTab.QaBugs => qaScroll,
            SoftwareFactorySubTab.Unblocker => unblockScroll,
            SoftwareFactorySubTab.Metrics => metricsScroll,
            SoftwareFactorySubTab.Settings => settingsView.View,
            _ => activityScroll
        };

        if (tab == SoftwareFactorySubTab.Settings)
        {
            settingsView.SetTarget(activeTarget, selectedProject, reload: true);
        }
        else if (tab == SoftwareFactorySubTab.Metrics && usageHistoryPoints.Count == 0)
        {
            _ = ReloadUsageChartsAsync();
        }
        else
        {
            RenderActiveSubTab();
        }
    }

    internal void RefreshMachinesAndReload()
    {
        PopulateMachineSelector();
        _ = RefreshOverviewAsync(force: true);
    }

    internal void ApplyTheme()
    {
        UpdateTopBarServiceState();
        settingsView.ApplyTheme();
        RenderActiveSubTab();
    }

    private void WireUnblockDirtyTracking()
    {
        void MarkDirty()
        {
            if (!suppressUnblockFormEvents)
                unblockPolicyDirty = true;
        }
        unblockEnabledCheck.Click += (_, _) => MarkDirty();
        unblockAutoFixCheck.Click += (_, _) => MarkDirty();
        unblockMaxAttemptsBox.TextChanged += (_, _) => MarkDirty();
        unblockCooldownBox.TextChanged += (_, _) => MarkDirty();
        unblockMaxParallelBox.TextChanged += (_, _) => MarkDirty();
    }

    private void BuildLayout()
    {
        // Top header bar
        var topBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(12, 7, 12, 7)
        };
        topBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        topBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var topDock = new DockPanel();

        var rightControls = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var statusChip = new Border
        {
            CornerRadius = new CornerRadius(5),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(8, 3, 8, 3),
            Margin = new Thickness(0, 0, 6, 0)
        };
        statusChip.SetResourceReference(Border.BackgroundProperty, Ui.KeyCard);
        statusChip.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        var chipRow = new StackPanel { Orientation = Orientation.Horizontal };
        chipRow.Children.Add(serviceDot);
        chipRow.Children.Add(serviceBadgeText);
        statusChip.Child = chipRow;

        rightControls.Children.Add(statusChip);
        rightControls.Children.Add(serviceToggleBtn);
        rightControls.Children.Add(globalPauseBtn);
        rightControls.Children.Add(Ui.FlatButton("⟳", () => _ = RefreshOverviewAsync(force: true), "Actualiser SoftwareFactory"));
        rightControls.Children.Add(Ui.PrimaryButton("+ Demande", OpenSubmitJobModal, "Soumettre une nouvelle demande à SoftwareFactory"));
        DockPanel.SetDock(rightControls, Dock.Right);
        topDock.Children.Add(rightControls);

        var leftControls = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var title = Ui.Label("SoftwareFactory", size: 14, bold: true);
        title.Margin = new Thickness(2, 0, 12, 0);
        leftControls.Children.Add(title);

        machineCombo.SelectionChanged += (_, _) =>
        {
            if (suppressTopCombos || machineCombo.SelectedItem is not MachineChoice choice)
                return;
            activeTarget = choice.Target;
            workspace.Preferences.KanbanConnectionId = activeTarget.ConnectionId;
            workspace.Preferences.KanbanDistribution = activeTarget.IsWsl ? activeTarget.Distribution : null;
            queueSave();
            unblockPolicyDirty = false;
            usageHistoryPoints.Clear();
            loadedMemory = null;
            loadedDesign = null;
            settingsView.SetTarget(activeTarget, selectedProject, reload: activeSubTab == SoftwareFactorySubTab.Settings);
            _ = RefreshOverviewAsync(force: true);
        };

        projectCombo.SelectionChanged += (_, _) =>
        {
            if (suppressTopCombos || projectCombo.SelectedItem is not ProjectFilterChoice projChoice)
                return;
            selectedProject = projChoice.Name;
            loadedMemory = null;
            loadedDesign = null;
            settingsView.SetProjectFilter(selectedProject);
            _ = RefreshOverviewAsync(force: true);
        };

        leftControls.Children.Add(machineCombo);
        leftControls.Children.Add(projectCombo);
        topDock.Children.Add(leftControls);
        topBorder.Child = topDock;

        DockPanel.SetDock(topBorder, Dock.Top);
        View.Children.Add(topBorder);

        // Sub-tabs bar
        var tabsBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(12, 5, 12, 5)
        };
        tabsBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        tabsBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var tabsRow = new StackPanel { Orientation = Orientation.Horizontal };
        foreach (var (tab, label) in new[]
        {
            (SoftwareFactorySubTab.Activity, "Activité"),
            (SoftwareFactorySubTab.QaBugs, "QA & Bugs"),
            (SoftwareFactorySubTab.Unblocker, "Débloqueur"),
            (SoftwareFactorySubTab.Metrics, "Métriques"),
            (SoftwareFactorySubTab.Settings, "Réglages")
        })
        {
            var captured = tab;
            var btn = Ui.FlatButton(label, () => SelectSubTab(captured));
            subTabButtons[captured] = btn;
            tabsRow.Children.Add(btn);
        }
        tabsBorder.Child = tabsRow;
        DockPanel.SetDock(tabsBorder, Dock.Top);
        View.Children.Add(tabsBorder);

        DockPanel.SetDock(errorBanner, Dock.Top);
        View.Children.Add(errorBanner);
        DockPanel.SetDock(infoBanner, Dock.Top);
        View.Children.Add(infoBanner);

        View.Children.Add(subTabHost);
        SelectSubTab(SoftwareFactorySubTab.Activity);
        UpdateTopBarServiceState();
    }

    private void PopulateMachineSelector()
    {
        suppressTopCombos = true;
        machineCombo.Items.Clear();

        var items = new List<MachineChoice>
        {
            new(KanbanMachineTarget.Local, "Windows")
        };

        var distros = new HashSet<string>(getWslDistributions(), StringComparer.OrdinalIgnoreCase);
        foreach (var p in workspace.Projects.Where(static p => p.Location.Kind == HostKind.Wsl && !string.IsNullOrWhiteSpace(p.Location.Distribution)))
            distros.Add(p.Location.Distribution!);
        if (!string.IsNullOrWhiteSpace(workspace.Preferences.KanbanDistribution))
            distros.Add(workspace.Preferences.KanbanDistribution!);

        foreach (var distro in distros.OrderBy(static d => d, StringComparer.OrdinalIgnoreCase))
            items.Add(new MachineChoice(KanbanMachineTarget.ForWsl(distro), $"{distro} (WSL)"));

        foreach (var conn in workspace.Connections)
            items.Add(new MachineChoice(KanbanMachineTarget.ForSsh(conn), conn.Name));

        MachineChoice? match = null;
        foreach (var item in items)
        {
            machineCombo.Items.Add(item);
            if (item.Target.Kind == activeTarget.Kind &&
                item.Target.ConnectionId == activeTarget.ConnectionId &&
                string.Equals(item.Target.Distribution, activeTarget.Distribution, StringComparison.OrdinalIgnoreCase))
            {
                match = item;
            }
        }
        machineCombo.SelectedItem = match ?? items[0];
        activeTarget = ((MachineChoice)machineCombo.SelectedItem).Target;
        suppressTopCombos = false;
    }

    private void PopulateProjectSelector()
    {
        suppressTopCombos = true;
        projectCombo.Items.Clear();

        var allItem = new ProjectFilterChoice(null, "Tous les projets");
        projectCombo.Items.Add(allItem);

        var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var p in overview.Projects)
        {
            if (!string.IsNullOrWhiteSpace(p.Name))
                names.Add(p.Name);
        }
        foreach (var wp in workspace.Projects.Where(p => !p.IsArchived && MatchesActiveMachine(p.Location)))
        {
            if (!string.IsNullOrWhiteSpace(wp.Name))
                names.Add(wp.Name);
        }

        ProjectFilterChoice? selectedItem = null;
        foreach (var name in names.OrderBy(static n => n, StringComparer.OrdinalIgnoreCase))
        {
            var choice = new ProjectFilterChoice(name, name);
            projectCombo.Items.Add(choice);
            if (!string.IsNullOrWhiteSpace(selectedProject) &&
                string.Equals(name, selectedProject, StringComparison.OrdinalIgnoreCase))
            {
                selectedItem = choice;
            }
        }

        if (selectedItem is null)
            selectedProject = null;
        projectCombo.SelectedItem = selectedItem ?? allItem;
        suppressTopCombos = false;
    }

    private bool MatchesActiveMachine(ExecutionLocation location) =>
        activeTarget.Kind switch
        {
            HostKind.Local => location.Kind == HostKind.Local,
            HostKind.Wsl => location.Kind == HostKind.Wsl &&
                           string.Equals(location.Distribution, activeTarget.Distribution, StringComparison.OrdinalIgnoreCase),
            HostKind.Ssh => location.Kind == HostKind.Ssh && location.ConnectionId == activeTarget.ConnectionId,
            _ => false
        };

    internal async Task RefreshOverviewAsync(bool force)
    {
        if (disposed) return;
        var version = ++refreshVersion;
        pollInFlight = true;
        if (force)
            ShowError(null);

        try
        {
            var snap = await client.GetOverviewAsync(activeTarget, selectedProject);
            if (disposed || version != refreshVersion)
                return;

            overview = snap;
            PopulateProjectSelector();
            UpdateTopBarServiceState();

            if (!unblockPolicyDirty)
                SyncUnblockFormFromSnapshot(snap.UnblockPolicy);

            if (activeSubTab == SoftwareFactorySubTab.Metrics || force)
                _ = ReloadUsageChartsAsync();

            RenderActiveSubTab();
        }
        catch (Exception ex)
        {
            if (!disposed && version == refreshVersion)
            {
                ShowError(ex.GetBaseException().Message);
                UpdateTopBarServiceState();
                RenderActiveSubTab();
            }
        }
        finally
        {
            if (version == refreshVersion)
                pollInFlight = false;
        }
    }

    private async Task ReloadUsageChartsAsync()
    {
        try
        {
            var pts = await SoftwareFactoryRoleCharts.LoadUsageHistoryAsync(activeTarget, overview.SfHome);
            if (disposed) return;
            usageHistoryPoints = pts;
            if (activeSubTab == SoftwareFactorySubTab.Metrics)
                RenderMetricsTab();
        }
        catch
        {
            // Keep existing points if SQLite usage table is not yet created.
        }
    }

    private void UpdateTopBarServiceState()
    {
        var svc = overview.Service;
        var running = svc.Loaded || svc.Enabled;
        if (svc.PausedAll)
        {
            serviceDot.Fill = Ui.Brush(0xFFAF01u);
            serviceBadgeText.Text = "En pause";
        }
        else if (running)
        {
            serviceDot.Fill = Ui.Brush(Ui.Theme.IsNight ? 0x4ADE80u : 0x16A34Au);
            serviceBadgeText.Text = "Actif";
        }
        else
        {
            serviceDot.Fill = Ui.Brush(Ui.Theme.Muted);
            serviceBadgeText.Text = "Arrêté";
        }
        serviceBadgeText.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyText);

        serviceToggleBtn.Content = running ? "Stop" : "Lancer";
        globalPauseBtn.Content = svc.PausedAll ? "Reprendre" : "Pause";
    }

    private async Task ToggleServiceAsync()
    {
        ShowError(null);
        try
        {
            var running = overview.Service.Loaded || overview.Service.Enabled;
            if (running)
                _ = await client.StopServiceAsync(activeTarget);
            else
                _ = await client.LaunchServiceAsync(activeTarget);
            await RefreshOverviewAsync(force: true);
        }
        catch (Exception ex)
        {
            ShowError(ex.GetBaseException().Message);
        }
    }

    private async Task ToggleGlobalPauseAsync()
    {
        ShowError(null);
        try
        {
            var nextPaused = !overview.Service.PausedAll;
            _ = await client.SetPauseAsync(activeTarget, nextPaused, all: true);
            ShowInfo(nextPaused ? "Tous les jobs SoftwareFactory sont en pause." : "Exécution SoftwareFactory reprise.");
            await RefreshOverviewAsync(force: true);
        }
        catch (Exception ex)
        {
            ShowError(ex.GetBaseException().Message);
        }
    }

    private void OpenSubmitJobModal()
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var dlg = Ui.Dialog(owner, "Nouvelle demande SoftwareFactory", panel, width: 540);

        var projBox = new ComboBox { Margin = new Thickness(0, 4, 0, 10) };
        var projectNames = overview.Projects.Select(static p => p.Name)
            .Concat(workspace.Projects.Where(p => !p.IsArchived && MatchesActiveMachine(p.Location)).Select(static p => p.Name))
            .Where(static n => !string.IsNullOrWhiteSpace(n))
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .OrderBy(static n => n, StringComparer.OrdinalIgnoreCase)
            .ToArray();

        foreach (var name in projectNames)
        {
            projBox.Items.Add(name);
            if (!string.IsNullOrWhiteSpace(selectedProject) && string.Equals(name, selectedProject, StringComparison.OrdinalIgnoreCase))
                projBox.SelectedItem = name;
        }
        if (projBox.SelectedIndex < 0 && projBox.Items.Count > 0)
            projBox.SelectedIndex = 0;
        projBox.IsEditable = true;

        var requestBox = new TextBox
        {
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            VerticalContentAlignment = VerticalAlignment.Top,
            MinHeight = 140,
            MaxHeight = 280,
            Margin = new Thickness(0, 4, 0, 10)
        };
        var runNowCheck = new CheckBox { Content = "Lancer immédiatement", IsChecked = true, Margin = new Thickness(0, 0, 0, 12) };
        var validation = Ui.Label("", size: 12);
        validation.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);

        panel.Children.Add(Ui.Label("Projet", muted: true));
        panel.Children.Add(projBox);
        panel.Children.Add(Ui.Label("Demande", muted: true));
        panel.Children.Add(requestBox);
        panel.Children.Add(runNowCheck);
        panel.Children.Add(validation);

        Ui.AcceptCancel(panel, dlg, () =>
        {
            if (string.IsNullOrWhiteSpace(projBox.Text) || string.IsNullOrWhiteSpace(requestBox.Text))
            {
                validation.Text = "Sélectionne un projet et décris la demande.";
                return false;
            }
            return true;
        }, "Soumettre");

        dlg.Loaded += (_, _) => requestBox.Focus();
        if (dlg.ShowDialog() != true)
            return;

        var targetProj = projBox.Text.Trim();
        var reqText = requestBox.Text.Trim();
        var runNow = runNowCheck.IsChecked == true;
        _ = RunActionAsync(
            () => client.SubmitJobAsync(activeTarget, targetProj, reqText, runNow),
            $"Demande soumise pour {targetProj}.");
    }

    private void RenderActiveSubTab()
    {
        switch (activeSubTab)
        {
            case SoftwareFactorySubTab.Activity:
                RenderActivityTab();
                break;
            case SoftwareFactorySubTab.QaBugs:
                RenderQaBugsTab();
                break;
            case SoftwareFactorySubTab.Unblocker:
                RenderUnblockerTab();
                break;
            case SoftwareFactorySubTab.Metrics:
                RenderMetricsTab();
                break;
        }
    }

    // -------------------------------------------------------------------------
    // Tab 1: Activité
    // -------------------------------------------------------------------------

    private void RenderActivityTab()
    {
        activityStack.Children.Clear();

        // 1. Service card
        var svc = overview.Service;
        var alloc = overview.Allocation;
        var svcStack = new StackPanel();
        var svcHeader = new DockPanel { Margin = new Thickness(0, 0, 0, 6) };
        var syncBtn = Ui.Button("Sync Kanban", () => _ = RunActionAsync(() => client.SyncServiceAsync(activeTarget), "Synchronisation Kanban effectuée."));
        DockPanel.SetDock(syncBtn, Dock.Right);
        svcHeader.Children.Add(syncBtn);

        var verPart = !string.IsNullOrWhiteSpace(overview.Version.Commit)
            ? $" · {overview.Version.Branch}@{overview.Version.Commit}"
            : "";
        svcHeader.Children.Add(Ui.Label($"Service SoftwareFactory ({activeTarget.DisplayName}{verPart})", size: 14, bold: true));
        svcStack.Children.Add(svcHeader);

        svcStack.Children.Add(Ui.Label(
            $"Tâches actives : {alloc.TasksRunning}/{alloc.Tasks} · Débloqueurs : {alloc.UnblockersRunning}/{alloc.Unblockers} · Jobs liés : {svc.LinkedJobs} · Tickets : {svc.Tickets}",
            size: 12.5,
            muted: true,
            mono: true));

        if (!string.IsNullOrWhiteSpace(svc.KanbanFile))
            svcStack.Children.Add(Ui.Label($"Kanban : {svc.KanbanFile}", size: 11.5, muted: true, mono: true));

        if (!string.IsNullOrWhiteSpace(svc.ErrorLogTail))
        {
            var errBox = new TextBox
            {
                Text = svc.ErrorLogTail.Trim(),
                IsReadOnly = true,
                FontFamily = Ui.MonoFont,
                FontSize = 11.5,
                MaxHeight = 110,
                TextWrapping = TextWrapping.Wrap,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                Margin = new Thickness(0, 8, 0, 0)
            };
            svcStack.Children.Add(errBox);
        }
        activityStack.Children.Add(Ui.Card(svcStack));

        // 2. Projects policy cards
        var filteredProjects = FilterProjects(overview.Projects);
        if (filteredProjects.Count > 0)
        {
            var projSection = new StackPanel();
            projSection.Children.Add(Ui.Label($"Projets ({filteredProjects.Count})", size: 14, bold: true));

            foreach (var proj in filteredProjects)
            {
                var captured = proj;
                var rowBorder = new Border
                {
                    CornerRadius = new CornerRadius(6),
                    BorderThickness = new Thickness(1),
                    Padding = new Thickness(10, 8, 10, 8),
                    Margin = new Thickness(0, 8, 0, 0)
                };
                rowBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
                rowBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

                var dock = new DockPanel();
                var controls = new WrapPanel { VerticalAlignment = VerticalAlignment.Center };

                var branchCombo = new ComboBox { MinWidth = 110, Margin = new Thickness(0, 0, 12, 0), VerticalAlignment = VerticalAlignment.Center };
                var suppressBranch = true;
                foreach (var br in captured.EffectiveAvailableBranches)
                {
                    branchCombo.Items.Add(br);
                    if (string.Equals(br, captured.Branch, StringComparison.Ordinal))
                        branchCombo.SelectedItem = br;
                }
                if (branchCombo.SelectedIndex < 0 && branchCombo.Items.Count > 0)
                    branchCombo.SelectedIndex = 0;
                branchCombo.Items.Add(CustomBranchSentinel);
                suppressBranch = false;

                branchCombo.SelectionChanged += (_, _) =>
                {
                    if (suppressBranch || branchCombo.SelectedItem is not string chosen)
                        return;
                    if (chosen == CustomBranchSentinel)
                    {
                        var custom = Ui.Ask(owner, $"Branche cible — {captured.Name}", "Branche Git", captured.Branch);
                        if (!string.IsNullOrWhiteSpace(custom))
                        {
                            _ = RunActionAsync(
                                () => client.SetProjectBranchAsync(activeTarget, captured.Name, custom.Trim()),
                                $"Branche cible de {captured.Name} → {custom.Trim()}.");
                        }
                        else
                        {
                            suppressBranch = true;
                            branchCombo.SelectedItem = captured.Branch;
                            suppressBranch = false;
                        }
                        return;
                    }
                    _ = RunActionAsync(
                        () => client.SetProjectBranchAsync(activeTarget, captured.Name, chosen),
                        $"Branche cible de {captured.Name} → {chosen}.");
                };

                var fullAutoCheck = new CheckBox
                {
                    Content = "Full-Auto",
                    IsChecked = captured.FullAuto,
                    Margin = new Thickness(0, 0, 12, 0),
                    VerticalAlignment = VerticalAlignment.Center
                };
                fullAutoCheck.Click += (_, _) =>
                {
                    var next = fullAutoCheck.IsChecked == true;
                    _ = RunActionAsync(
                        () => client.SetFullAutoAsync(activeTarget, captured.Name, next, captured.Branch),
                        $"Full-Auto {(next ? "activé" : "désactivé")} pour {captured.Name}.");
                };

                var autoMergeCheck = new CheckBox
                {
                    Content = "Auto-Merge",
                    IsChecked = captured.AutoMerge,
                    Margin = new Thickness(0, 0, 12, 0),
                    VerticalAlignment = VerticalAlignment.Center
                };
                autoMergeCheck.Click += (_, _) =>
                {
                    var next = autoMergeCheck.IsChecked == true;
                    _ = RunActionAsync(
                        () => client.SetAutoMergeAsync(activeTarget, next, project: captured.Name),
                        $"Auto-Merge {(next ? "activé" : "désactivé")} pour {captured.Name}.");
                };

                var pauseCheck = new CheckBox
                {
                    Content = "Pause",
                    IsChecked = captured.Paused,
                    VerticalAlignment = VerticalAlignment.Center
                };
                pauseCheck.Click += (_, _) =>
                {
                    var next = pauseCheck.IsChecked == true;
                    _ = RunActionAsync(
                        () => client.SetPauseAsync(activeTarget, next, project: captured.Name),
                        $"{captured.Name} {(next ? "mis en pause" : "repris")}.");
                };

                controls.Children.Add(Ui.Label("Branche :", size: 11.5, muted: true));
                branchCombo.Margin = new Thickness(5, 0, 12, 0);
                controls.Children.Add(branchCombo);
                controls.Children.Add(fullAutoCheck);
                controls.Children.Add(autoMergeCheck);
                controls.Children.Add(pauseCheck);

                DockPanel.SetDock(controls, Dock.Right);
                dock.Children.Add(controls);

                var info = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
                info.Children.Add(Ui.Label(captured.Name, size: 13.5, bold: true));
                info.Children.Add(Ui.Label(
                    $"{captured.JobsActive} actif(s) / {captured.JobsTotal} jobs · {captured.BugsOpen} bug(s) · {captured.MemoryJourneys} parcours · {captured.Repo}",
                    size: 11.5,
                    muted: true,
                    mono: true));
                dock.Children.Add(info);

                rowBorder.Child = dock;
                projSection.Children.Add(rowBorder);
            }
            activityStack.Children.Add(Ui.Card(projSection));
        }

        // 3. Active & Recent Jobs
        var jobsSection = new StackPanel();
        var filteredJobs = FilterByProject(overview.Jobs, static j => j.Project);
        jobsSection.Children.Add(Ui.Label($"Jobs actifs & récents ({filteredJobs.Count})", size: 14, bold: true));

        if (filteredJobs.Count == 0)
        {
            var empty = Ui.Label("Aucun job SoftwareFactory enregistré pour cette sélection.", muted: true);
            empty.Margin = new Thickness(0, 8, 0, 0);
            jobsSection.Children.Add(empty);
        }
        else
        {
            foreach (var job in filteredJobs)
                jobsSection.Children.Add(BuildJobCard(job));
        }
        activityStack.Children.Add(Ui.Card(jobsSection));

        // 4. Merge Queue
        var filteredMq = FilterByProject(overview.MergeQueue, static m => m.Project);
        var mqSection = new StackPanel();
        mqSection.Children.Add(Ui.Label($"File de fusion ({filteredMq.Count})", size: 14, bold: true));
        if (filteredMq.Count == 0)
        {
            var empty = Ui.Label("Aucune PR/MR en attente dans la file de fusion.", muted: true);
            empty.Margin = new Thickness(0, 8, 0, 0);
            mqSection.Children.Add(empty);
        }
        else
        {
            foreach (var entry in filteredMq)
            {
                var captured = entry;
                var row = new DockPanel { Margin = new Thickness(0, 8, 0, 0) };
                var cancelBtn = Ui.DangerButton("Retirer", () =>
                    _ = RunActionAsync(
                        () => client.CancelMergeQueueAsync(activeTarget, captured.Slug, captured.Number),
                        $"#{captured.Number} retirée de la file de fusion."));
                DockPanel.SetDock(cancelBtn, Dock.Right);
                row.Children.Add(cancelBtn);

                var stack = new StackPanel();
                stack.Children.Add(Ui.Label($"#{captured.Number} · {captured.Title} ({captured.Project})", size: 13, bold: true));
                stack.Children.Add(Ui.Label($"{captured.Slug} · {captured.Head} · {captured.State} · {captured.Detail}", size: 11.5, muted: true, mono: true));
                row.Children.Add(stack);

                var box = new Border
                {
                    CornerRadius = new CornerRadius(6),
                    BorderThickness = new Thickness(1),
                    Padding = new Thickness(10, 7, 10, 7),
                    Margin = new Thickness(0, 6, 0, 0),
                    Child = row
                };
                box.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
                box.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
                mqSection.Children.Add(box);
            }
        }
        activityStack.Children.Add(Ui.Card(mqSection));
    }

    private Border BuildJobCard(SFJobSummary job)
    {
        var box = new Border
        {
            CornerRadius = new CornerRadius(6),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(12, 9, 12, 9),
            Margin = new Thickness(0, 8, 0, 0)
        };
        box.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        box.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var stack = new StackPanel();
        var topRow = new DockPanel();

        var actions = new WrapPanel { VerticalAlignment = VerticalAlignment.Center };
        actions.Children.Add(Ui.FlatButton("Répondre", () =>
        {
            if (Ui.AskMultiline(owner, $"Répondre — Job {job.Id}", "Réponse pour l’agent") is { } ans)
                _ = RunActionAsync(() => client.AnswerJobAsync(activeTarget, job.Id, ans), $"Réponse envoyée au job {job.Id}.");
        }));
        actions.Children.Add(Ui.FlatButton("Réviser", () =>
        {
            if (Ui.AskMultiline(owner, $"Demander une révision — Job {job.Id}", "Modifications attendues") is { } rev)
                _ = RunActionAsync(() => client.ReviseJobAsync(activeTarget, job.Id, rev), $"Révision lancée pour {job.Id}.");
        }));
        actions.Children.Add(Ui.FlatButton("Reprendre", () =>
            _ = RunActionAsync(() => client.ResumeJobAsync(activeTarget, job.Id), $"Reprise demandée pour {job.Id}.")));
        actions.Children.Add(Ui.FlatButton(job.Paused ? "Sortir de pause" : "Pause", () =>
            _ = RunActionAsync(() => client.SetPauseAsync(activeTarget, !job.Paused, jobId: job.Id),
                $"Job {job.Id} {(!job.Paused ? "mis en pause" : "repris")}.")));
        actions.Children.Add(Ui.Button("Logs", () =>
            KanbanTicketDialog.ShowJobActivityModal(owner, job.Id, job.Title, job.EffectivePrUrls, activeTarget, openUrl)));

        DockPanel.SetDock(actions, Dock.Right);
        topRow.Children.Add(actions);

        var titleRow = new WrapPanel { VerticalAlignment = VerticalAlignment.Center };
        if (job.IsLive)
        {
            titleRow.Children.Add(new Ellipse
            {
                Width = 8,
                Height = 8,
                Fill = Ui.Brush(Ui.Theme.Accent),
                Margin = new Thickness(0, 0, 6, 0),
                VerticalAlignment = VerticalAlignment.Center
            });
        }
        titleRow.Children.Add(BuildBadge(job.Paused ? $"{job.State} · pause" : job.State, job.State is "failed" or "clarify"));
        var displayTitle = !string.IsNullOrWhiteSpace(job.Title) ? job.Title : job.RequestPreview;
        var titleLbl = Ui.Label(string.IsNullOrWhiteSpace(displayTitle) ? $"Job {job.Id}" : displayTitle, size: 13, bold: true);
        titleLbl.Margin = new Thickness(6, 0, 0, 0);
        titleRow.Children.Add(titleLbl);
        topRow.Children.Add(titleRow);
        stack.Children.Add(topRow);

        var metaParts = new List<string>
        {
            job.Project,
            $"#{job.Id}",
            $"tentative {Math.Max(1, job.Attempt)}"
        };
        if (job.TotalTokens > 0)
            metaParts.Add($"{SoftwareFactoryFormat.FormatCompactTokens(job.TotalTokens)} tok");
        if (job.CostUsd > 0)
            metaParts.Add(SoftwareFactoryFormat.FormatUsd(job.CostUsd));
        if (!string.IsNullOrWhiteSpace(job.LastEventKind))
            metaParts.Add(job.LastEventKind);

        var metaLbl = Ui.Label(string.Join(" · ", metaParts), size: 11.5, muted: true, mono: true);
        metaLbl.Margin = new Thickness(0, 4, 0, 0);
        stack.Children.Add(metaLbl);

        if (!string.IsNullOrWhiteSpace(job.Feedback))
        {
            var fb = Ui.Label(job.Feedback, size: 12, muted: true);
            fb.TextWrapping = TextWrapping.Wrap;
            fb.Margin = new Thickness(0, 4, 0, 0);
            stack.Children.Add(fb);
        }

        if (job.EffectivePrUrls.Count > 0)
        {
            var prRow = new WrapPanel { Margin = new Thickness(0, 6, 0, 0) };
            for (var i = 0; i < job.EffectivePrUrls.Count; i++)
            {
                var url = job.EffectivePrUrls[i];
                var shortLabel = KanbanTicket.ShortPrLabel(url);
                var chipLabel = shortLabel == "PR" && job.EffectivePrUrls.Count > 1 ? $"PR {i + 1}" : shortLabel;
                var chip = Ui.FlatButton($"↗ {chipLabel}", () => openUrl(url), url);
                chip.FontSize = 11.5;
                chip.Padding = new Thickness(7, 2, 7, 2);
                chip.MinHeight = 22;
                prRow.Children.Add(chip);
            }
            stack.Children.Add(prRow);
        }

        box.Child = stack;
        return box;
    }

    // -------------------------------------------------------------------------
    // Tab 2: QA & Bugs
    // -------------------------------------------------------------------------

    private void RenderQaBugsTab()
    {
        qaStack.Children.Clear();

        // 1. Per-project QA policy & Run QA Audit
        var qaPolicySection = new StackPanel();
        qaPolicySection.Children.Add(Ui.Label("Politique QA & audits", size: 14, bold: true));

        var projects = FilterProjects(overview.Projects);
        if (projects.Count == 0)
        {
            var empty = Ui.Label("Aucun projet configuré sur cette machine.", muted: true);
            empty.Margin = new Thickness(0, 8, 0, 0);
            qaPolicySection.Children.Add(empty);
        }
        else
        {
            foreach (var proj in projects)
            {
                var captured = proj;
                var row = new DockPanel { Margin = new Thickness(0, 8, 0, 0) };
                var controls = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

                var bugHuntCheck = new CheckBox
                {
                    Content = "Bug Hunt",
                    IsChecked = captured.BugHunt,
                    Margin = new Thickness(0, 0, 14, 0),
                    VerticalAlignment = VerticalAlignment.Center
                };
                var webHealthCheck = new CheckBox
                {
                    Content = "Web Health",
                    IsChecked = captured.WebHealth,
                    Margin = new Thickness(0, 0, 14, 0),
                    VerticalAlignment = VerticalAlignment.Center
                };

                void PushQaPolicy()
                {
                    _ = RunActionAsync(
                        () => client.SetQaPolicyAsync(activeTarget, captured.Name, bugHuntCheck.IsChecked == true, webHealthCheck.IsChecked == true),
                        $"Politique QA mise à jour pour {captured.Name}.");
                }
                bugHuntCheck.Click += (_, _) => PushQaPolicy();
                webHealthCheck.Click += (_, _) => PushQaPolicy();

                var runAuditBtn = Ui.Button("Run QA Audit", () => OpenRunQaModal(captured.Name));
                controls.Children.Add(bugHuntCheck);
                controls.Children.Add(webHealthCheck);
                controls.Children.Add(runAuditBtn);

                DockPanel.SetDock(controls, Dock.Right);
                row.Children.Add(controls);
                row.Children.Add(Ui.Label(captured.Name, size: 13, bold: true));

                var box = new Border
                {
                    CornerRadius = new CornerRadius(6),
                    BorderThickness = new Thickness(1),
                    Padding = new Thickness(10, 7, 10, 7),
                    Margin = new Thickness(0, 6, 0, 0),
                    Child = row
                };
                box.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
                box.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
                qaPolicySection.Children.Add(box);
            }
        }
        qaStack.Children.Add(Ui.Card(qaPolicySection));

        // 2. QA Runs + Inline Report Viewer
        var filteredRuns = FilterByProject(overview.QaRuns, static r => r.Project);
        var runsSection = new StackPanel();
        runsSection.Children.Add(Ui.Label($"Audits QA récents ({filteredRuns.Count})", size: 14, bold: true));

        if (filteredRuns.Count == 0)
        {
            var empty = Ui.Label("Aucun audit QA exécuté récemment.", muted: true);
            empty.Margin = new Thickness(0, 8, 0, 0);
            runsSection.Children.Add(empty);
        }
        else
        {
            foreach (var run in filteredRuns)
            {
                var captured = run;
                var row = new DockPanel();
                var reportBtn = Ui.Button("Rapport", async () =>
                {
                    ShowError(null);
                    try
                    {
                        activeQaReportTitle = $"Rapport QA — {captured.Project} ({captured.Id})";
                        activeQaReportJson = await client.GetQaReportJsonAsync(activeTarget, captured.Id);
                        RenderQaBugsTab();
                    }
                    catch (Exception ex)
                    {
                        ShowError(ex.GetBaseException().Message);
                    }
                });
                DockPanel.SetDock(reportBtn, Dock.Right);
                row.Children.Add(reportBtn);

                var info = new StackPanel();
                info.Children.Add(Ui.Label($"{captured.Project} · {captured.State} · {captured.Rev}", size: 13, bold: true));
                var detail = string.IsNullOrWhiteSpace(captured.Summary) ? captured.Id : $"{captured.Id} · {captured.Summary}";
                info.Children.Add(Ui.Label($"{detail} · {captured.CreatedAt}", size: 11.5, muted: true, mono: true));
                row.Children.Add(info);

                var box = new Border
                {
                    CornerRadius = new CornerRadius(6),
                    BorderThickness = new Thickness(1),
                    Padding = new Thickness(10, 7, 10, 7),
                    Margin = new Thickness(0, 6, 0, 0),
                    Child = row
                };
                box.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
                box.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
                runsSection.Children.Add(box);
            }
        }

        if (!string.IsNullOrWhiteSpace(activeQaReportJson))
        {
            runsSection.Children.Add(BuildJsonReportViewer(
                activeQaReportTitle ?? "Rapport QA",
                activeQaReportJson,
                () =>
                {
                    activeQaReportJson = null;
                    RenderQaBugsTab();
                }));
        }
        qaStack.Children.Add(Ui.Card(runsSection));

        // 3. Bugs Registry
        var bugsSection = new StackPanel();
        var bugsHeader = new DockPanel { Margin = new Thickness(0, 0, 0, 8) };

        var headerRight = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        foreach (var (key, label) in new[] { ("open", "Ouverts"), ("fixed", "Corrigés"), ("all", "Tous") })
        {
            var capturedKey = key;
            var filterBtn = string.Equals(bugStatusFilter, capturedKey, StringComparison.Ordinal)
                ? Ui.SelectedButton(label, () => { bugStatusFilter = capturedKey; RenderQaBugsTab(); })
                : Ui.FlatButton(label, () => { bugStatusFilter = capturedKey; RenderQaBugsTab(); });
            headerRight.Children.Add(filterBtn);
        }
        headerRight.Children.Add(Ui.PrimaryButton("+ Signaler un bug", OpenReportBugModal));
        DockPanel.SetDock(headerRight, Dock.Right);
        bugsHeader.Children.Add(headerRight);

        var filteredBugs = FilterByProject(overview.Bugs, static b => b.Project)
            .Where(b => bugStatusFilter == "all" ||
                        (bugStatusFilter == "open" ? string.Equals(b.Status, "open", StringComparison.OrdinalIgnoreCase) : !string.Equals(b.Status, "open", StringComparison.OrdinalIgnoreCase)))
            .ToList();

        bugsHeader.Children.Add(Ui.Label($"Bugs ({filteredBugs.Count})", size: 14, bold: true));
        bugsSection.Children.Add(bugsHeader);

        if (filteredBugs.Count == 0)
        {
            bugsSection.Children.Add(Ui.Label("Aucun bug correspondant à ce filtre.", muted: true));
        }
        else
        {
            foreach (var bug in filteredBugs)
            {
                var captured = bug;
                var stack = new StackPanel();
                var top = new DockPanel();

                var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                if (!string.IsNullOrWhiteSpace(captured.JobId))
                {
                    actions.Children.Add(Ui.FlatButton("Logs Job", () =>
                        KanbanTicketDialog.ShowJobActivityModal(owner, captured.JobId, captured.Title, null, activeTarget, openUrl)));
                }
                if (string.Equals(captured.Status, "open", StringComparison.OrdinalIgnoreCase))
                {
                    actions.Children.Add(Ui.Button("Résoudre…", () => OpenResolveBugModal(captured)));
                }
                DockPanel.SetDock(actions, Dock.Right);
                top.Children.Add(actions);

                var badges = new WrapPanel { VerticalAlignment = VerticalAlignment.Center };
                badges.Children.Add(BuildBadge(captured.Severity, captured.Severity is "critical" or "high"));
                badges.Children.Add(BuildBadge(captured.Status, false));
                badges.Children.Add(BuildBadge(captured.Category, false));
                var titleLbl = Ui.Label(string.IsNullOrWhiteSpace(captured.Title) ? captured.Id : captured.Title, size: 13, bold: true);
                titleLbl.Margin = new Thickness(6, 0, 0, 0);
                badges.Children.Add(titleLbl);
                top.Children.Add(badges);
                stack.Children.Add(top);

                var filePart = !string.IsNullOrWhiteSpace(captured.File) ? $" · {captured.File}" : "";
                stack.Children.Add(Ui.Label($"{captured.Project} · #{captured.Id} · source:{captured.Source}{filePart}", size: 11.5, muted: true, mono: true));

                if (!string.IsNullOrWhiteSpace(captured.Observed))
                    stack.Children.Add(Ui.Label($"Observé : {captured.Observed}", size: 12, muted: true));
                if (!string.IsNullOrWhiteSpace(captured.Expected))
                    stack.Children.Add(Ui.Label($"Attendu : {captured.Expected}", size: 12, muted: true));
                if (!string.IsNullOrWhiteSpace(captured.Guardrail))
                    stack.Children.Add(Ui.Label($"Garde-fou : {captured.Guardrail}", size: 12, mono: true));

                var box = new Border
                {
                    CornerRadius = new CornerRadius(6),
                    BorderThickness = new Thickness(1),
                    Padding = new Thickness(11, 8, 11, 8),
                    Margin = new Thickness(0, 6, 0, 0),
                    Child = stack
                };
                box.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
                box.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
                bugsSection.Children.Add(box);
            }
        }
        qaStack.Children.Add(Ui.Card(bugsSection));
    }

    private void OpenRunQaModal(string project)
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var dlg = Ui.Dialog(owner, $"Lancer un audit QA — {project}", panel, width: 440);

        var staticCheck = new CheckBox { Content = "Analyse statique uniquement", IsChecked = false, Margin = new Thickness(0, 4, 0, 8) };
        var kanbanCheck = new CheckBox { Content = "Créer des tickets Kanban pour les trouvailles", IsChecked = true, Margin = new Thickness(0, 0, 0, 8) };
        var jobsCheck = new CheckBox { Content = "Soumettre automatiquement des jobs de correction", IsChecked = false, Margin = new Thickness(0, 0, 0, 14) };

        panel.Children.Add(staticCheck);
        panel.Children.Add(kanbanCheck);
        panel.Children.Add(jobsCheck);

        Ui.AcceptCancel(panel, dlg, static () => true, "Lancer l’audit");
        if (dlg.ShowDialog() != true)
            return;

        _ = RunActionAsync(
            () => client.RunQaAsync(
                activeTarget,
                project,
                staticOnly: staticCheck.IsChecked == true,
                createKanban: kanbanCheck.IsChecked == true,
                createJobs: jobsCheck.IsChecked == true,
                runAsync: true),
            $"Audit QA lancé pour {project}.");
    }

    private void OpenReportBugModal()
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var dlg = Ui.Dialog(owner, "Signaler un bug", panel, width: 540);

        var projCombo = new ComboBox { IsEditable = true, Margin = new Thickness(0, 3, 0, 8) };
        foreach (var p in overview.Projects.Select(static p => p.Name)
                     .Concat(workspace.Projects.Where(p => !p.IsArchived && MatchesActiveMachine(p.Location)).Select(static p => p.Name))
                     .Where(static n => !string.IsNullOrWhiteSpace(n))
                     .Distinct(StringComparer.OrdinalIgnoreCase))
        {
            projCombo.Items.Add(p);
            if (!string.IsNullOrWhiteSpace(selectedProject) && string.Equals(p, selectedProject, StringComparison.OrdinalIgnoreCase))
                projCombo.SelectedItem = p;
        }
        if (projCombo.SelectedIndex < 0 && projCombo.Items.Count > 0)
            projCombo.SelectedIndex = 0;

        var titleBox = new TextBox { Margin = new Thickness(0, 3, 0, 8) };
        var sevCombo = new ComboBox { ItemsSource = overview.BugSeverities, SelectedItem = "high", Margin = new Thickness(0, 3, 8, 8) };
        if (sevCombo.SelectedIndex < 0) sevCombo.SelectedIndex = 0;
        var catCombo = new ComboBox { ItemsSource = overview.BugCategories, SelectedItem = "logic", Margin = new Thickness(0, 3, 0, 8) };
        if (catCombo.SelectedIndex < 0) catCombo.SelectedIndex = 0;

        var fileBox = new TextBox { Margin = new Thickness(0, 3, 0, 8), FontFamily = Ui.MonoFont };
        var observedBox = new TextBox { AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MinHeight = 64, MaxHeight = 120, Margin = new Thickness(0, 3, 0, 8) };
        var expectedBox = new TextBox { AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MinHeight = 64, MaxHeight = 120, Margin = new Thickness(0, 3, 0, 8) };
        var guardrailBox = new TextBox { Margin = new Thickness(0, 3, 0, 8) };
        var submitJobCheck = new CheckBox { Content = "Créer et lancer immédiatement un job de correction", IsChecked = true, Margin = new Thickness(0, 2, 0, 10) };
        var errText = Ui.Label("", size: 12);
        errText.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);

        panel.Children.Add(Ui.Label("Projet", muted: true));
        panel.Children.Add(projCombo);
        panel.Children.Add(Ui.Label("Titre", muted: true));
        panel.Children.Add(titleBox);

        var gridRow = new UniformGrid { Columns = 2 };
        var sevCol = new StackPanel();
        sevCol.Children.Add(Ui.Label("Sévérité", muted: true));
        sevCol.Children.Add(sevCombo);
        var catCol = new StackPanel();
        catCol.Children.Add(Ui.Label("Catégorie", muted: true));
        catCol.Children.Add(catCombo);
        gridRow.Children.Add(sevCol);
        gridRow.Children.Add(catCol);
        panel.Children.Add(gridRow);

        panel.Children.Add(Ui.Label("Fichier concerné (optionnel)", muted: true));
        panel.Children.Add(fileBox);
        panel.Children.Add(Ui.Label("Comportement observé", muted: true));
        panel.Children.Add(observedBox);
        panel.Children.Add(Ui.Label("Comportement attendu", muted: true));
        panel.Children.Add(expectedBox);
        panel.Children.Add(Ui.Label("Garde-fou / test de non-régression (optionnel)", muted: true));
        panel.Children.Add(guardrailBox);
        panel.Children.Add(submitJobCheck);
        panel.Children.Add(errText);

        Ui.AcceptCancel(panel, dlg, () =>
        {
            if (string.IsNullOrWhiteSpace(projCombo.Text) || string.IsNullOrWhiteSpace(titleBox.Text))
            {
                errText.Text = "Indique le projet et le titre du bug.";
                return false;
            }
            return true;
        }, "Signaler");

        dlg.Loaded += (_, _) => titleBox.Focus();
        if (dlg.ShowDialog() != true)
            return;

        var draft = new SFBugReportDraft
        {
            Project = projCombo.Text.Trim(),
            Title = titleBox.Text.Trim(),
            Severity = sevCombo.SelectedItem as string ?? "high",
            Category = catCombo.SelectedItem as string ?? "logic",
            File = fileBox.Text.Trim(),
            Observed = observedBox.Text.Trim(),
            Expected = expectedBox.Text.Trim(),
            Guardrail = guardrailBox.Text.Trim(),
            SubmitJob = submitJobCheck.IsChecked == true
        };
        _ = RunActionAsync(() => client.ReportBugAsync(activeTarget, draft), $"Bug signalé sur {draft.Project}.");
    }

    private void OpenResolveBugModal(SFBugItem bug)
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var dlg = Ui.Dialog(owner, $"Résoudre le bug #{bug.Id}", panel, width: 460);

        var statusCombo = new ComboBox
        {
            ItemsSource = new[] { "fixed", "wontfix", "duplicate" },
            SelectedIndex = 0,
            Margin = new Thickness(0, 4, 0, 10)
        };
        var guardrailBox = new TextBox
        {
            Text = bug.Guardrail,
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            MinHeight = 64,
            Margin = new Thickness(0, 4, 0, 12)
        };

        panel.Children.Add(Ui.Label("Statut de résolution", muted: true));
        panel.Children.Add(statusCombo);
        panel.Children.Add(Ui.Label("Garde-fou ajouté (optionnel)", muted: true));
        panel.Children.Add(guardrailBox);

        Ui.AcceptCancel(panel, dlg, static () => true, "Résoudre");
        if (dlg.ShowDialog() != true)
            return;

        var chosenStatus = statusCombo.SelectedItem as string ?? "fixed";
        var guardrail = guardrailBox.Text.Trim();
        _ = RunActionAsync(
            () => client.ResolveBugAsync(activeTarget, bug.Id, chosenStatus, string.IsNullOrEmpty(guardrail) ? null : guardrail),
            $"Bug #{bug.Id} marqué comme {chosenStatus}.");
    }

    // -------------------------------------------------------------------------
    // Tab 3: Débloqueur
    // -------------------------------------------------------------------------

    private void SyncUnblockFormFromSnapshot(SFUnblockPolicy policy)
    {
        suppressUnblockFormEvents = true;
        unblockEnabledCheck.IsChecked = policy.Enabled;
        unblockAutoFixCheck.IsChecked = policy.AutoFixSf;
        unblockMaxAttemptsBox.Text = policy.MaxAttemptsPerJob.ToString(CultureInfo.InvariantCulture);
        unblockCooldownBox.Text = policy.CooldownSeconds.ToString(CultureInfo.InvariantCulture);
        unblockMaxParallelBox.Text = policy.MaxParallel.ToString(CultureInfo.InvariantCulture);
        suppressUnblockFormEvents = false;
    }

    private void RenderUnblockerTab()
    {
        unblockStack.Children.Clear();

        // Detach persistent form controls before re-parenting
        DetachElement(unblockEnabledCheck);
        DetachElement(unblockAutoFixCheck);
        DetachElement(unblockMaxAttemptsBox);
        DetachElement(unblockCooldownBox);
        DetachElement(unblockMaxParallelBox);

        var policyStack = new StackPanel();
        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };

        var headerBtns = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        if (unblockPolicyDirty)
        {
            var dirtyBadge = BuildBadge("Modifications non enregistrées", true);
            dirtyBadge.Margin = new Thickness(0, 0, 8, 0);
            headerBtns.Children.Add(dirtyBadge);
        }

        headerBtns.Children.Add(Ui.FlatButton("Réinitialiser", () =>
        {
            unblockPolicyDirty = false;
            SyncUnblockFormFromSnapshot(overview.UnblockPolicy);
            RenderUnblockerTab();
        }));
        headerBtns.Children.Add(Ui.Button("Enregistrer la politique", async () =>
        {
            if (!int.TryParse(unblockMaxAttemptsBox.Text.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var attempts) || attempts < 1 ||
                !int.TryParse(unblockCooldownBox.Text.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var cooldown) || cooldown < 0 ||
                !int.TryParse(unblockMaxParallelBox.Text.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var maxPar) || maxPar < 1)
            {
                ShowError("Vérifie les valeurs numériques de la politique du débloqueur.");
                return;
            }
            var updated = new SFUnblockPolicy(
                Enabled: unblockEnabledCheck.IsChecked == true,
                AutoFixSf: unblockAutoFixCheck.IsChecked == true,
                MaxAttemptsPerJob: attempts,
                CooldownSeconds: cooldown,
                MaxParallel: maxPar,
                SfRepo: overview.UnblockPolicy.SfRepo);
            unblockPolicyDirty = false;
            await RunActionAsync(() => client.SetUnblockPolicyAsync(activeTarget, updated), "Politique du débloqueur enregistrée.");
        }));
        headerBtns.Children.Add(Ui.PrimaryButton("Lancer maintenant", () =>
            _ = RunActionAsync(() => client.RunUnblockAsync(activeTarget, force: true, runAsync: true), "Cycle de déblocage lancé.")));

        DockPanel.SetDock(headerBtns, Dock.Right);
        header.Children.Add(headerBtns);
        header.Children.Add(Ui.Label("Politique du Débloqueur", size: 14, bold: true));
        policyStack.Children.Add(header);

        var togglesWrap = new WrapPanel();
        togglesWrap.Children.Add(unblockEnabledCheck);
        togglesWrap.Children.Add(unblockAutoFixCheck);
        policyStack.Children.Add(togglesWrap);

        var numericWrap = new WrapPanel { Margin = new Thickness(0, 4, 0, 0) };
        numericWrap.Children.Add(BuildLabeledField("Tentatives max / job", unblockMaxAttemptsBox));
        numericWrap.Children.Add(BuildLabeledField("Cooldown (s)", unblockCooldownBox));
        numericWrap.Children.Add(BuildLabeledField("Parallélisme max", unblockMaxParallelBox));
        policyStack.Children.Add(numericWrap);

        if (!string.IsNullOrWhiteSpace(overview.UnblockPolicy.SfRepo))
            policyStack.Children.Add(Ui.Label($"Dépôt SoftwareFactory : {overview.UnblockPolicy.SfRepo}", size: 11.5, muted: true, mono: true));

        unblockStack.Children.Add(Ui.Card(policyStack));

        // Interventions list
        var runs = FilterByProject(overview.UnblockRuns, static u => u.Project);
        var runsStack = new StackPanel();
        runsStack.Children.Add(Ui.Label($"Interventions du Débloqueur ({runs.Count})", size: 14, bold: true));

        if (runs.Count == 0)
        {
            var empty = Ui.Label("Aucune intervention du débloqueur enregistrée.", muted: true);
            empty.Margin = new Thickness(0, 8, 0, 0);
            runsStack.Children.Add(empty);
        }
        else
        {
            foreach (var item in runs)
            {
                var captured = item;
                var row = new DockPanel();
                var btns = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                if (!string.IsNullOrWhiteSpace(captured.JobId))
                {
                    btns.Children.Add(Ui.FlatButton("Logs Job", () =>
                        KanbanTicketDialog.ShowJobActivityModal(owner, captured.JobId, $"Job {captured.JobId}", null, activeTarget, openUrl)));
                }
                btns.Children.Add(Ui.Button("Rapport", async () =>
                {
                    ShowError(null);
                    try
                    {
                        activeUnblockReportTitle = $"Intervention Débloqueur — {captured.Id}";
                        activeUnblockReportJson = await client.ShowUnblockJsonAsync(activeTarget, captured.Id);
                        RenderUnblockerTab();
                    }
                    catch (Exception ex)
                    {
                        ShowError(ex.GetBaseException().Message);
                    }
                }));
                DockPanel.SetDock(btns, Dock.Right);
                row.Children.Add(btns);

                var info = new StackPanel();
                info.Children.Add(Ui.Label($"{captured.Project} · Job #{captured.JobId} · {captured.State} · {captured.Action}", size: 13, bold: true));
                var detail = !string.IsNullOrWhiteSpace(captured.Summary) ? captured.Summary : captured.Category;
                info.Children.Add(Ui.Label($"#{captured.Id} · {detail} · {captured.CreatedAt}", size: 11.5, muted: true, mono: true));
                if (!string.IsNullOrWhiteSpace(captured.Error))
                {
                    var err = Ui.Label(captured.Error, size: 11.5);
                    err.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
                    info.Children.Add(err);
                }
                row.Children.Add(info);

                var box = new Border
                {
                    CornerRadius = new CornerRadius(6),
                    BorderThickness = new Thickness(1),
                    Padding = new Thickness(10, 8, 10, 8),
                    Margin = new Thickness(0, 6, 0, 0),
                    Child = row
                };
                box.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
                box.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
                runsStack.Children.Add(box);
            }
        }

        if (!string.IsNullOrWhiteSpace(activeUnblockReportJson))
        {
            runsStack.Children.Add(BuildJsonReportViewer(
                activeUnblockReportTitle ?? "Intervention Débloqueur",
                activeUnblockReportJson,
                () =>
                {
                    activeUnblockReportJson = null;
                    RenderUnblockerTab();
                }));
        }

        unblockStack.Children.Add(Ui.Card(runsStack));
    }

    // -------------------------------------------------------------------------
    // Tab 4: Métriques (with Custom WPF Vector Per-Role Sparkline Charts)
    // -------------------------------------------------------------------------

    private void RenderMetricsTab()
    {
        metricsStack.Children.Clear();
        var m = overview.Metrics;

        // 1. 4 KPI cards
        var kpiGrid = new UniformGrid { Columns = 4, Margin = new Thickness(0, 0, 0, 4) };
        kpiGrid.Children.Add(BuildKpiCard(
            "Jobs",
            $"{m.Jobs.Verified}/{m.Jobs.Total} vérifiés",
            $"1er essai : {m.Jobs.VerifiedFirstTry} · Réparés : {m.Jobs.RepairedThenVerified} · Échecs : {m.Jobs.Failed}"));
        kpiGrid.Children.Add(BuildKpiCard(
            "Preuves",
            $"{m.Proofs.Passed}/{m.Proofs.Total} validées",
            $"Régressions détectées : {m.Proofs.RegressionsCaught}/{m.Proofs.RegressionRuns}"));
        var detRate = m.Bugs.DetectionRate.HasValue ? $"{m.Bugs.DetectionRate.Value * 100.0:F0}%" : "—";
        kpiGrid.Children.Add(BuildKpiCard(
            "Bugs & Garde-fous",
            $"{m.Bugs.CaughtBySf} détectés ({detRate})",
            $"Ouverts : {m.Bugs.Open} · Corrigés : {m.Bugs.Fixed} · Garde-fous : {m.Bugs.GuardrailsCount}"));
        kpiGrid.Children.Add(BuildKpiCard(
            "Jetons & Coût",
            $"{SoftwareFactoryFormat.FormatCompactTokens(m.Usage.TotalTokens)} tok · {SoftwareFactoryFormat.FormatUsd(m.Usage.CostUsd)}",
            $"{m.Usage.Calls} appels · Cache : {SoftwareFactoryFormat.FormatCompactTokens(m.Usage.CacheReadTokens)}"));
        metricsStack.Children.Add(kpiGrid);

        // 2. Per-role token evolution vector sparklines
        var chartsCardStack = new StackPanel();
        var chartsHeader = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };

        var modeBtns = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        foreach (var mode in new[] { SFRoleChartMode.Periodic, SFRoleChartMode.Cumulative })
        {
            var capturedMode = mode;
            var btn = chartMode == capturedMode
                ? Ui.SelectedButton(capturedMode.DisplayLabel(), () => { chartMode = capturedMode; RenderMetricsTab(); })
                : Ui.FlatButton(capturedMode.DisplayLabel(), () => { chartMode = capturedMode; RenderMetricsTab(); });
            modeBtns.Children.Add(btn);
        }
        DockPanel.SetDock(modeBtns, Dock.Right);
        chartsHeader.Children.Add(modeBtns);
        chartsHeader.Children.Add(Ui.Label("Évolution des jetons par rôle", size: 14, bold: true));
        chartsCardStack.Children.Add(chartsHeader);

        var seriesList = SoftwareFactoryRoleCharts.BuildSeries(usageHistoryPoints, selectedProject, chartMode);
        if (seriesList.Count == 0)
        {
            chartsCardStack.Children.Add(Ui.Label("Aucun historique chronologique d’appels IA dans factory.sqlite3 pour cette sélection.", muted: true));
        }
        else
        {
            var chartsGrid = new UniformGrid { Columns = seriesList.Count > 1 ? 2 : 1 };
            foreach (var series in seriesList)
                chartsGrid.Children.Add(BuildRoleSparklineCard(series));
            chartsCardStack.Children.Add(chartsGrid);
        }
        metricsStack.Children.Add(Ui.Card(chartsCardStack));

        // 3. Usage Breakdown by Provider & Role
        var breakdownGrid = new UniformGrid { Columns = 2 };
        breakdownGrid.Children.Add(BuildUsageTableCard("Par fournisseur", m.Usage.ByProvider));
        breakdownGrid.Children.Add(BuildUsageTableCard("Par rôle", m.Usage.ByRole));
        metricsStack.Children.Add(breakdownGrid);

        // 4. Memory Journeys & Design Profile Inspector
        var memSection = new StackPanel();
        var memHeader = new DockPanel { Margin = new Thickness(0, 0, 0, 8) };

        var targetProject = selectedProject ?? overview.Projects.FirstOrDefault()?.Name;
        if (!string.IsNullOrWhiteSpace(targetProject))
        {
            var loadMemBtn = Ui.Button($"Charger mémoire & design ({targetProject})", async () =>
            {
                ShowError(null);
                try
                {
                    var memTask = client.ListMemoryAsync(activeTarget, targetProject);
                    var desTask = client.ShowDesignAsync(activeTarget, targetProject);
                    await Task.WhenAll(memTask, desTask);
                    loadedMemory = await memTask;
                    loadedDesign = await desTask;
                    RenderMetricsTab();
                }
                catch (Exception ex)
                {
                    ShowError(ex.GetBaseException().Message);
                }
            });
            DockPanel.SetDock(loadMemBtn, Dock.Right);
            memHeader.Children.Add(loadMemBtn);
        }

        memHeader.Children.Add(Ui.Label($"Mémoire vérifiée & profil design ({m.ProjectMemoryJourneys} parcours)", size: 14, bold: true));
        memSection.Children.Add(memHeader);

        if (loadedDesign is not null)
        {
            var desText = loadedDesign.Configured
                ? $"Design configuré pour {loadedDesign.Project} · Police : {loadedDesign.Policy?.Font ?? "par défaut"} · Vues : {loadedDesign.Policy?.Views.Count ?? 0}"
                : $"Aucun profil design explicite pour {loadedDesign.Project}.";
            memSection.Children.Add(Ui.Label(desText, size: 12, muted: true, mono: true));
        }

        if (loadedMemory is not null)
        {
            if (loadedMemory.Journeys.Count == 0)
            {
                memSection.Children.Add(Ui.Label($"Aucun parcours mémoire enregistré pour {loadedMemory.Project}.", muted: true));
            }
            else
            {
                foreach (var j in loadedMemory.Journeys)
                {
                    var jStack = new StackPanel();
                    jStack.Children.Add(Ui.Label($"{j.Id} · {j.Criterion}", size: 12.5, bold: true));
                    if (!string.IsNullOrWhiteSpace(j.Expected))
                        jStack.Children.Add(Ui.Label($"Attendu : {j.Expected}", size: 12, muted: true));
                    if (j.Command.Count > 0)
                        jStack.Children.Add(Ui.Label(string.Join(" ", j.Command), size: 11.5, muted: true, mono: true));

                    var jBox = new Border
                    {
                        CornerRadius = new CornerRadius(5),
                        BorderThickness = new Thickness(1),
                        Padding = new Thickness(9, 6, 9, 6),
                        Margin = new Thickness(0, 6, 0, 0),
                        Child = jStack
                    };
                    jBox.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
                    jBox.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
                    memSection.Children.Add(jBox);
                }
            }
        }
        metricsStack.Children.Add(Ui.Card(memSection));
    }

    private static Border BuildRoleSparklineCard(SFRoleChartSeries series)
    {
        var box = new Border
        {
            CornerRadius = new CornerRadius(6),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(12, 10, 12, 10),
            Margin = new Thickness(0, 0, 8, 8)
        };
        box.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        box.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var stack = new StackPanel();
        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 6) };

        var readoutText = Ui.Label(series.DefaultSummaryText, size: 11.5, muted: true, mono: true);
        DockPanel.SetDock(readoutText, Dock.Right);
        header.Children.Add(readoutText);

        var leftTitle = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var roleColor = series.ColorFor(Ui.Theme.IsNight);
        leftTitle.Children.Add(new Ellipse
        {
            Width = 8,
            Height = 8,
            Fill = Ui.Brush(roleColor),
            Margin = new Thickness(0, 0, 6, 0),
            VerticalAlignment = VerticalAlignment.Center
        });
        var roleTitle = SFRoleIdExtensions.TryParse(series.Role, out var parsedRole) ? parsedRole.Label() : series.Role;
        leftTitle.Children.Add(Ui.Label(roleTitle, size: 13, bold: true));
        var bucketLbl = Ui.Label($" ({series.BucketLabel} · {SoftwareFactoryFormat.FormatUsd(series.TotalCostUsd)})", size: 11.5, muted: true, mono: true);
        leftTitle.Children.Add(bucketLbl);
        header.Children.Add(leftTitle);
        stack.Children.Add(header);

        var chart = new RoleSparklineCanvas(series, sample =>
        {
            readoutText.Text = sample is not null
                ? series.FormatHoverReadout(sample)
                : series.DefaultSummaryText;
        })
        {
            Height = 86,
            Margin = new Thickness(0, 2, 0, 4)
        };
        stack.Children.Add(chart);

        var (startLabel, endLabel) = series.FormatAxisDateLabels();
        var axisDock = new DockPanel();
        var endBlock = Ui.Label(endLabel, size: 10.5, muted: true, mono: true);
        DockPanel.SetDock(endBlock, Dock.Right);
        axisDock.Children.Add(endBlock);
        axisDock.Children.Add(Ui.Label(startLabel, size: 10.5, muted: true, mono: true));
        stack.Children.Add(axisDock);

        box.Child = stack;
        return box;
    }

    private static Border BuildKpiCard(string title, string value, string subtitle)
    {
        var stack = new StackPanel();
        stack.Children.Add(Ui.Label(title, size: 11.5, muted: true));
        var val = Ui.Label(value, size: 16, bold: true, mono: true);
        val.Margin = new Thickness(0, 4, 0, 4);
        stack.Children.Add(val);
        var sub = Ui.Label(subtitle, size: 11, muted: true);
        sub.TextWrapping = TextWrapping.Wrap;
        stack.Children.Add(sub);
        return Ui.Card(stack, padding: new Thickness(12, 10, 12, 10), margin: new Thickness(0, 0, 8, 8));
    }

    private static Border BuildUsageTableCard(string title, IReadOnlyDictionary<string, SFUsageBucket> buckets)
    {
        var stack = new StackPanel();
        stack.Children.Add(Ui.Label(title, size: 13.5, bold: true));

        if (buckets.Count == 0)
        {
            var empty = Ui.Label("Aucune donnée d’utilisation.", muted: true);
            empty.Margin = new Thickness(0, 8, 0, 0);
            stack.Children.Add(empty);
        }
        else
        {
            foreach (var (name, bucket) in buckets.OrderByDescending(static kv => kv.Value.TotalTokens))
            {
                var row = new DockPanel { Margin = new Thickness(0, 6, 0, 0) };
                var right = Ui.Label(
                    $"{SoftwareFactoryFormat.FormatCompactTokens(bucket.TotalTokens)} tok · {SoftwareFactoryFormat.FormatUsd(bucket.CostUsd)} · {bucket.Calls} app.",
                    size: 11.5,
                    muted: true,
                    mono: true);
                DockPanel.SetDock(right, Dock.Right);
                row.Children.Add(right);
                row.Children.Add(Ui.Label(name, size: 12.5, bold: true, mono: true));
                stack.Children.Add(row);
            }
        }
        return Ui.Card(stack, margin: new Thickness(0, 0, 8, 8));
    }

    // -------------------------------------------------------------------------
    // Shared UI Helpers
    // -------------------------------------------------------------------------

    private Border BuildJsonReportViewer(string title, string json, Action onClose)
    {
        var stack = new StackPanel();
        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 6) };
        var btns = new StackPanel { Orientation = Orientation.Horizontal };
        btns.Children.Add(Ui.FlatButton("Copier", () => Clipboard.SetText(json)));
        btns.Children.Add(Ui.FlatButton("Fermer", onClose));
        DockPanel.SetDock(btns, Dock.Right);
        header.Children.Add(btns);
        header.Children.Add(Ui.Label(title, size: 12.5, bold: true));
        stack.Children.Add(header);

        var box = new TextBox
        {
            Text = json,
            IsReadOnly = true,
            AcceptsReturn = true,
            FontFamily = Ui.MonoFont,
            FontSize = 11.5,
            MaxHeight = 260,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto
        };
        stack.Children.Add(box);

        var border = new Border
        {
            CornerRadius = new CornerRadius(6),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(10, 8, 10, 8),
            Margin = new Thickness(0, 10, 0, 0),
            Child = stack
        };
        border.SetResourceReference(Border.BackgroundProperty, Ui.KeyInput);
        border.SetResourceReference(Border.BorderBrushProperty, Ui.KeyAccent);
        return border;
    }

    private static StackPanel BuildLabeledField(string label, FrameworkElement input)
    {
        var col = new StackPanel { Margin = new Thickness(0, 0, 12, 0) };
        col.Children.Add(Ui.Label(label, size: 11.5, muted: true));
        col.Children.Add(input);
        return col;
    }

    private static Border BuildBadge(string text, bool attention)
    {
        var lbl = Ui.Label(text, size: 11, bold: true, mono: true);
        lbl.SetResourceReference(TextBlock.ForegroundProperty, attention ? Ui.KeyAttention : Ui.KeyText);
        var pill = new Border
        {
            CornerRadius = new CornerRadius(4),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(6, 1, 6, 1),
            Margin = new Thickness(0, 0, 4, 0),
            VerticalAlignment = VerticalAlignment.Center,
            Child = lbl
        };
        pill.SetResourceReference(Border.BackgroundProperty, Ui.KeySelected);
        pill.SetResourceReference(Border.BorderBrushProperty, attention ? Ui.KeyAttention : Ui.KeyBorder);
        return pill;
    }

    private IReadOnlyList<SFProjectSummary> FilterProjects(IReadOnlyList<SFProjectSummary> list) =>
        string.IsNullOrWhiteSpace(selectedProject)
            ? list
            : list.Where(p => string.Equals(p.Name, selectedProject, StringComparison.OrdinalIgnoreCase)).ToList();

    private IReadOnlyList<T> FilterByProject<T>(IReadOnlyList<T> items, Func<T, string> projectSelector) =>
        string.IsNullOrWhiteSpace(selectedProject)
            ? items
            : items.Where(item => string.Equals(projectSelector(item), selectedProject, StringComparison.OrdinalIgnoreCase)).ToList();

    private async Task RunActionAsync<T>(Func<Task<T>> action, string successMessage)
    {
        ShowError(null);
        try
        {
            _ = await action();
            ShowInfo(successMessage);
            await RefreshOverviewAsync(force: true);
        }
        catch (Exception ex)
        {
            ShowError(ex.GetBaseException().Message);
        }
    }

    private void ShowError(string? text)
    {
        errorBanner.Text = text ?? "";
        errorBanner.Visibility = string.IsNullOrWhiteSpace(text) ? Visibility.Collapsed : Visibility.Visible;
    }

    private void ShowInfo(string? text)
    {
        infoBanner.Text = text ?? "";
        infoBanner.Visibility = string.IsNullOrWhiteSpace(text) ? Visibility.Collapsed : Visibility.Visible;
    }

    private static void DetachElement(FrameworkElement element)
    {
        if (element.Parent is Panel p)
            p.Children.Remove(element);
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        pollTimer.Stop();
    }

    /// <summary>
    /// Custom vector WPF sparkline canvas rendering adaptive per-role token evolution curves with live hover readout.
    /// </summary>
    private sealed class RoleSparklineCanvas : FrameworkElement
    {
        private readonly SFRoleChartSeries series;
        private readonly Action<SFRoleChartSample?> onHoverChanged;
        private int hoveredIndex = -1;

        internal RoleSparklineCanvas(SFRoleChartSeries series, Action<SFRoleChartSample?> onHoverChanged)
        {
            this.series = series;
            this.onHoverChanged = onHoverChanged;
            Cursor = Cursors.Cross;
            ClipToBounds = true;

            MouseMove += OnMouseMove;
            MouseLeave += (_, _) =>
            {
                if (hoveredIndex != -1)
                {
                    hoveredIndex = -1;
                    onHoverChanged(null);
                    InvalidateVisual();
                }
            };
        }

        private void OnMouseMove(object sender, MouseEventArgs e)
        {
            if (series.Samples.Count == 0 || ActualWidth <= 2)
                return;

            var relX = Math.Clamp(e.GetPosition(this).X / ActualWidth, 0.0, 1.0);
            var bestIdx = 0;
            var bestDist = double.MaxValue;
            for (var i = 0; i < series.Samples.Count; i++)
            {
                var dist = Math.Abs(series.Samples[i].NormalizedX - relX);
                if (dist < bestDist)
                {
                    bestDist = dist;
                    bestIdx = i;
                }
            }

            if (bestIdx != hoveredIndex)
            {
                hoveredIndex = bestIdx;
                onHoverChanged(series.Samples[bestIdx]);
                InvalidateVisual();
            }
        }

        protected override void OnRender(DrawingContext dc)
        {
            var w = ActualWidth;
            var h = ActualHeight;
            if (w <= 4 || h <= 4)
                return;

            // Transparent hit-test surface
            dc.DrawRectangle(Brushes.Transparent, null, new Rect(0, 0, w, h));

            var gridPen = new Pen(Ui.Brush(Ui.Theme.Border, 0.75), 1.0);
            gridPen.Freeze();
            dc.DrawLine(gridPen, new Point(0, h - 1), new Point(w, h - 1));
            dc.DrawLine(gridPen, new Point(0, h * 0.5), new Point(w, h * 0.5));

            if (series.Samples.Count == 0)
                return;

            const double padX = 5.0;
            const double padTop = 6.0;
            const double padBottom = 4.0;
            var plotW = Math.Max(1.0, w - padX * 2);
            var plotH = Math.Max(1.0, h - padTop - padBottom);

            Point ToPoint(SFRoleChartSample s) =>
                new(padX + s.NormalizedX * plotW, padTop + (1.0 - s.NormalizedY) * plotH);

            var colorRgb = series.ColorFor(Ui.Theme.IsNight);
            var strokeBrush = Ui.Brush(colorRgb);
            var linePen = new Pen(strokeBrush, 1.85)
            {
                StartLineCap = PenLineCap.Round,
                EndLineCap = PenLineCap.Round,
                LineJoin = PenLineJoin.Round
            };
            linePen.Freeze();

            if (series.Samples.Count == 1)
            {
                var pt = ToPoint(series.Samples[0]);
                dc.DrawEllipse(strokeBrush, null, pt, 3.5, 3.5);
                return;
            }

            var fillGeo = new StreamGeometry();
            var strokeGeo = new StreamGeometry();
            using (var fCtx = fillGeo.Open())
            using (var sCtx = strokeGeo.Open())
            {
                var firstPt = ToPoint(series.Samples[0]);
                fCtx.BeginFigure(new Point(firstPt.X, h - 1), isFilled: true, isClosed: true);
                fCtx.LineTo(firstPt, isStroked: false, isSmoothJoin: false);
                sCtx.BeginFigure(firstPt, isFilled: false, isClosed: false);

                for (var i = 1; i < series.Samples.Count; i++)
                {
                    var pt = ToPoint(series.Samples[i]);
                    fCtx.LineTo(pt, isStroked: false, isSmoothJoin: true);
                    sCtx.LineTo(pt, isStroked: true, isSmoothJoin: true);
                }

                var lastPt = ToPoint(series.Samples[^1]);
                fCtx.LineTo(new Point(lastPt.X, h - 1), isStroked: false, isSmoothJoin: false);
            }
            fillGeo.Freeze();
            strokeGeo.Freeze();

            var areaBrush = new LinearGradientBrush(
                Ui.ColorOf(colorRgb, 64),
                Ui.ColorOf(colorRgb, 6),
                new Point(0, 0),
                new Point(0, 1));
            areaBrush.Freeze();

            dc.DrawGeometry(areaBrush, null, fillGeo);
            dc.DrawGeometry(null, linePen, strokeGeo);

            if (hoveredIndex >= 0 && hoveredIndex < series.Samples.Count)
            {
                var hPt = ToPoint(series.Samples[hoveredIndex]);
                var guidePen = new Pen(Ui.Brush(Ui.Theme.Muted, 0.55), 1.0) { DashStyle = DashStyles.Dot };
                guidePen.Freeze();
                dc.DrawLine(guidePen, new Point(hPt.X, 0), new Point(hPt.X, h));
                dc.DrawEllipse(Ui.Brush(Ui.Theme.Canvas), linePen, hPt, 4.2, 4.2);
                dc.DrawEllipse(strokeBrush, null, hPt, 2.4, 2.4);
            }
        }
    }
}
