using System.Globalization;
using Termiable.Core.Identity;
using Termiable.Core.Kanban;
using Termiable.Core.SoftwareFactory;
using Termiable.Core.Workspace;
using Termiable.Linux.Kanban;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.SoftwareFactory;

internal sealed class LinuxSoftwareFactoryView : IDisposable
{
    private readonly WorkspaceState state;
    private readonly SoftwareFactoryClient client = new();
    private readonly nint parentWindow;
    private readonly Func<ThemePalette> paletteProvider;
    private readonly Action onWorkspaceDirty;

    private readonly nint machineDropdown;
    private readonly nint projectDropdown;
    private readonly nint serviceStatusPill;
    private readonly nint serviceToggleBtn;
    private readonly nint globalPauseBtn;
    private readonly nint errorBanner;
    private readonly nint errorBannerLabel;
    private readonly nint[] subTabButtons = new nint[5];
    private readonly nint[] subTabPages = new nint[5];

    private readonly nint activityContentBox;
    private readonly nint qaBugsContentBox;
    private readonly nint unblockPolicyCard;
    private readonly nint unblockRunsBox;
    private readonly nint metricsContentBox;
    private readonly LinuxSoftwareFactorySettingsView embeddedSettingsView;

    // Unblocker form controls (preserves unsaved user edits across background polls!)
    private nint ubEnabledChk;
    private nint ubAutoFixChk;
    private nint ubMaxAttemptsEntry;
    private nint ubCooldownEntry;
    private nint ubMaxParallelEntry;
    private nint ubRepoLabel;
    private bool ubFormInitialized;
    private bool ubFormDirty;
    private bool suppressUbDirty;

    private SFOverviewSnapshot snapshot = SFOverviewSnapshot.Empty;
    private List<SFUsagePoint> usagePoints = [];
    private SFRoleChartMode chartMode = SFRoleChartMode.Periodic;
    private string bugStatusFilter = "open"; // "open" | "fixed" | "all"
    private SFMemoryResponse? loadedMemory;
    private SFDesignResponse? loadedDesign;

    private List<KanbanMachineTarget> machineTargets = [];
    private List<string> projectNames = [];
    private string? selectedProjectName;
    private int activeSubTab;
    private uint pollTimerId;
    private int refreshBusy;
    private bool suppressMachineDd;
    private bool suppressProjectDd;
    private bool isVisible;
    private bool disposed;

    // Retains active sparkline chart widgets so their Cairo DrawCb & MouseMoveCb stay alive
    private readonly List<RoleSparklineCard> liveSparklines = [];

    public nint RootWidget { get; }

    public LinuxSoftwareFactoryView(
        WorkspaceState state,
        nint parentWindow,
        Func<ThemePalette> paletteProvider,
        Action onWorkspaceDirty)
    {
        this.state = state;
        this.parentWindow = parentWindow;
        this.paletteProvider = paletteProvider;
        this.onWorkspaceDirty = onWorkspaceDirty;

        RootWidget = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 1);

        // Top Control Bar
        var topBar = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-toolbar");
        LinuxNative.tl_gtk_box_append(topBar, GtkUi.Label("SOFTWARE FACTORY", cssClass: "tl-section-title"));

        machineDropdown = GtkUi.DropDown(["Ce PC Linux"], 0, OnMachineChanged);
        projectDropdown = GtkUi.DropDown(["Tous les projets"], 0, OnProjectFilterChanged);
        serviceStatusPill = GtkUi.Label("Service: —", cssClass: "tl-pill tl-mono");
        serviceToggleBtn = GtkUi.Button("Lancer", () => _ = ToggleServiceAsync(), cssClass: "tl-btn-flat");
        globalPauseBtn = GtkUi.Button("⏸ Pause", () => _ = ToggleGlobalPauseAsync(), cssClass: "tl-btn-flat");

        LinuxNative.tl_gtk_box_append(topBar, machineDropdown);
        LinuxNative.tl_gtk_box_append(topBar, projectDropdown);
        LinuxNative.tl_gtk_box_append(topBar, serviceStatusPill);
        LinuxNative.tl_gtk_box_append(topBar, serviceToggleBtn);
        LinuxNative.tl_gtk_box_append(topBar, globalPauseBtn);

        var spacer = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(spacer, 1, 0);
        LinuxNative.tl_gtk_box_append(topBar, spacer);

        LinuxNative.tl_gtk_box_append(topBar, GtkUi.Button("↻ Rafraîchir", () => _ = RefreshAsync(includeChartHistory: true), cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(topBar, GtkUi.Button("+ Demande", () => _ = ShowSubmitJobModalAsync(), cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(RootWidget, topBar);

        // 5 Sub-Tabs Bar
        var subTabsBar = GtkUi.Box(vertical: false, spacing: 4, cssClass: "tl-tabbar");
        string[] tabTitles = ["1. Activité", "2. QA & Bugs", "3. Débloqueur", "4. Métriques", "5. Réglages"];
        for (var i = 0; i < 5; i++)
        {
            var idx = i;
            subTabButtons[i] = GtkUi.Button(tabTitles[i], () => SelectSubTab(idx), cssClass: "tl-tab");
            LinuxNative.tl_gtk_box_append(subTabsBar, subTabButtons[i]);
        }
        LinuxNative.tl_gtk_box_append(RootWidget, subTabsBar);

        // Error banner
        errorBanner = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card-attention");
        LinuxNative.tl_gtk_widget_set_margins(errorBanner, 6, 0, 12, 12);
        errorBannerLabel = GtkUi.Label("", cssClass: "tl-attention", selectable: true, wrap: true);
        LinuxNative.tl_gtk_widget_set_expand(errorBannerLabel, 1, 0);
        LinuxNative.tl_gtk_box_append(errorBanner, errorBannerLabel);
        LinuxNative.tl_gtk_widget_set_visible(errorBanner, 0);
        LinuxNative.tl_gtk_box_append(RootWidget, errorBanner);

        // Pages host
        var pagesHost = GtkUi.Box(vertical: true, spacing: 0);
        LinuxNative.tl_gtk_widget_set_expand(pagesHost, 1, 1);

        // Tab 0: Activité
        activityContentBox = GtkUi.Box(vertical: true, spacing: 12);
        LinuxNative.tl_gtk_widget_set_margins(activityContentBox, 12, 16, 14, 14);
        subTabPages[0] = GtkUi.Scrolled(activityContentBox);

        // Tab 1: QA & Bugs
        qaBugsContentBox = GtkUi.Box(vertical: true, spacing: 12);
        LinuxNative.tl_gtk_widget_set_margins(qaBugsContentBox, 12, 16, 14, 14);
        subTabPages[1] = GtkUi.Scrolled(qaBugsContentBox);

        // Tab 2: Débloqueur
        var unblockInner = GtkUi.Box(vertical: true, spacing: 12);
        LinuxNative.tl_gtk_widget_set_margins(unblockInner, 12, 16, 14, 14);
        unblockPolicyCard = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-card");
        unblockRunsBox = GtkUi.Box(vertical: true, spacing: 8);
        BuildUnblockerPolicyForm();
        LinuxNative.tl_gtk_box_append(unblockInner, unblockPolicyCard);
        LinuxNative.tl_gtk_box_append(unblockInner, GtkUi.Label("INTERVENTIONS DU DÉBLOQUEUR", cssClass: "tl-section-title"));
        LinuxNative.tl_gtk_box_append(unblockInner, unblockRunsBox);
        subTabPages[2] = GtkUi.Scrolled(unblockInner);

        // Tab 3: Métriques
        metricsContentBox = GtkUi.Box(vertical: true, spacing: 12);
        LinuxNative.tl_gtk_widget_set_margins(metricsContentBox, 12, 16, 14, 14);
        subTabPages[3] = GtkUi.Scrolled(metricsContentBox);

        // Tab 4: Réglages
        embeddedSettingsView = new LinuxSoftwareFactorySettingsView(parentWindow, ActiveTarget());
        subTabPages[4] = embeddedSettingsView.RootWidget;

        for (var i = 0; i < 5; i++)
            LinuxNative.tl_gtk_box_append(pagesHost, subTabPages[i]);
        LinuxNative.tl_gtk_box_append(RootWidget, pagesHost);

        RebuildMachineDropdown();
        SelectSubTab(0);

        pollTimerId = GtkUi.StartTimer(6000, () =>
        {
            if (disposed) return false;
            if (isVisible && activeSubTab != 4)
                _ = RefreshAsync(includeChartHistory: false);
            return true;
        });
    }

    public KanbanMachineTarget ActiveTarget() =>
        KanbanMachineTarget.FromPreferences(state.Preferences, state.Connections);

    public void SetVisible(bool visible)
    {
        isVisible = visible;
        if (visible)
        {
            RebuildMachineDropdown();
            _ = RefreshAsync(includeChartHistory: true);
        }
    }

    public void SelectSubTab(int index)
    {
        activeSubTab = Math.Clamp(index, 0, 4);
        for (var i = 0; i < 5; i++)
        {
            LinuxNative.tl_gtk_widget_set_visible(subTabPages[i], i == activeSubTab ? 1 : 0);
            if (i == activeSubTab)
                LinuxNative.tl_gtk_widget_add_css_class(subTabButtons[i], "tl-tab-active");
            else
                LinuxNative.tl_gtk_widget_remove_css_class(subTabButtons[i], "tl-tab-active");
        }

        if (activeSubTab == 4)
            embeddedSettingsView.SetTarget(ActiveTarget());
        else if (activeSubTab == 3 && usagePoints.Count == 0 && isVisible)
            _ = LoadChartHistoryAsync();
    }

    public void RefreshTheme()
    {
        foreach (var chart in liveSparklines)
            chart.Redraw();
    }

    public void RebuildMachineDropdown()
    {
        machineTargets = [KanbanMachineTarget.Local];
        foreach (var conn in state.Connections)
            machineTargets.Add(KanbanMachineTarget.ForSsh(conn));

        var selIdx = 0;
        if (state.Preferences.KanbanConnectionId is { } cid)
        {
            var found = machineTargets.FindIndex(t => t.ConnectionId == cid);
            if (found >= 0) selIdx = found;
        }

        suppressMachineDd = true;
        try
        {
            GtkUi.SetDropDownItems(machineDropdown, machineTargets.Select(t => t.DisplayName).ToArray(), selIdx);
        }
        finally
        {
            suppressMachineDd = false;
        }
    }

    private void OnMachineChanged(int idx)
    {
        if (suppressMachineDd || idx < 0 || idx >= machineTargets.Count) return;
        state.Preferences.KanbanConnectionId = machineTargets[idx].ConnectionId;
        selectedProjectName = null;
        ubFormDirty = false;
        ubFormInitialized = false;
        usagePoints = [];
        loadedMemory = null;
        loadedDesign = null;
        onWorkspaceDirty();

        if (activeSubTab == 4)
            embeddedSettingsView.SetTarget(ActiveTarget());
        _ = RefreshAsync(includeChartHistory: true);
    }

    private void OnProjectFilterChanged(int idx)
    {
        if (suppressProjectDd) return;
        selectedProjectName = idx > 0 && idx - 1 < projectNames.Count ? projectNames[idx - 1] : null;
        loadedMemory = null;
        loadedDesign = null;
        _ = RefreshAsync(includeChartHistory: false);
    }

    public async Task RefreshAsync(bool includeChartHistory = false)
    {
        if (disposed || Interlocked.Exchange(ref refreshBusy, 1) != 0)
            return;

        var target = ActiveTarget();
        try
        {
            var overview = await client.GetOverviewAsync(target, selectedProjectName);
            GtkUi.Dispatch(() =>
            {
                if (disposed) return;
                LinuxNative.tl_gtk_widget_set_visible(errorBanner, 0);
                snapshot = overview;
                UpdateTopBarAndProjects();
                RenderActivitySubTab();
                RenderQaAndBugsSubTab();
                RenderUnblockerSubTab();
                RenderMetricsSubTab();
            });

            if (includeChartHistory || activeSubTab == 3)
                await LoadChartHistoryAsync();
        }
        catch (Exception ex)
        {
            GtkUi.Dispatch(() =>
            {
                if (disposed) return;
                LinuxNative.tl_gtk_label_set_text(errorBannerLabel, $"{target.DisplayName} : {ex.Message}");
                LinuxNative.tl_gtk_widget_set_visible(errorBanner, 1);
            });
        }
        finally
        {
            Interlocked.Exchange(ref refreshBusy, 0);
        }
    }

    private async Task LoadChartHistoryAsync()
    {
        try
        {
            var pts = await SoftwareFactoryRoleCharts.LoadUsageHistoryAsync(
                ActiveTarget(),
                string.IsNullOrWhiteSpace(snapshot.SfHome) ? null : snapshot.SfHome);
            GtkUi.Dispatch(() =>
            {
                if (disposed) return;
                usagePoints = pts;
                if (activeSubTab == 3)
                    RenderMetricsSubTab();
            });
        }
        catch { /* SQLite history optional when SF has no usage rows yet */ }
    }

    private void UpdateTopBarAndProjects()
    {
        var svc = snapshot.Service;
        LinuxNative.tl_gtk_label_set_text(serviceStatusPill,
            svc.Loaded ? $"● Actif ({svc.LinkedJobs} jobs)" : "○ Arrêté");
        LinuxNative.tl_gtk_button_set_label(serviceToggleBtn, svc.Loaded ? "Stop" : "Lancer");
        LinuxNative.tl_gtk_button_set_label(globalPauseBtn, svc.PausedAll ? "▶ Reprendre" : "⏸ Pause");

        var names = snapshot.Projects.Select(p => p.Name).Where(n => !string.IsNullOrEmpty(n)).Distinct().OrderBy(n => n).ToList();
        if (!names.SequenceEqual(projectNames))
        {
            projectNames = names;
            var labels = new List<string> { "Tous les projets" };
            labels.AddRange(projectNames);
            var sel = string.IsNullOrEmpty(selectedProjectName) ? 0 : Math.Max(0, projectNames.IndexOf(selectedProjectName) + 1);
            suppressProjectDd = true;
            try
            {
                GtkUi.SetDropDownItems(projectDropdown, labels, sel);
            }
            finally
            {
                suppressProjectDd = false;
            }
        }
    }

    private async Task ToggleServiceAsync()
    {
        try
        {
            if (snapshot.Service.Loaded)
                await client.StopServiceAsync(ActiveTarget());
            else
                await client.LaunchServiceAsync(ActiveTarget());
            await RefreshAsync();
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Service SoftwareFactory", ex.Message);
        }
    }

    private async Task ToggleGlobalPauseAsync()
    {
        try
        {
            await client.SetPauseAsync(ActiveTarget(), paused: !snapshot.Service.PausedAll, all: true);
            await RefreshAsync();
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Pause Globale", ex.Message);
        }
    }

    // =========================================================================
    // SUB-TAB 1: ACTIVITÉ
    // =========================================================================

    private void RenderActivitySubTab()
    {
        LinuxNative.tl_gtk_box_clear(activityContentBox);
        var svc = snapshot.Service;

        // Service Summary Card + Sync Kanban
        var svcCard = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-card");
        var svcRow = GtkUi.Box(vertical: false, spacing: 10);
        var ver = string.IsNullOrEmpty(snapshot.Version.Commit) ? "" : $" · {snapshot.Version.Branch}@{snapshot.Version.Commit}";
        var summaryLbl = GtkUi.Label(
            $"Service {(svc.Loaded ? "Actif" : "Arrêté")}{ver} · {svc.Tickets} tickets Kanban · {svc.LinkedJobs} jobs liés · Allocation {snapshot.Allocation.TasksRunning}/{snapshot.Allocation.Tasks}",
            cssClass: "tl-bold", wrap: true);
        LinuxNative.tl_gtk_widget_set_expand(summaryLbl, 1, 0);
        LinuxNative.tl_gtk_box_append(svcRow, summaryLbl);
        LinuxNative.tl_gtk_box_append(svcRow, GtkUi.Button("⇄ Sync Kanban", () => _ = RunRpcActionAsync(() => client.SyncServiceAsync(ActiveTarget()))));
        LinuxNative.tl_gtk_box_append(svcCard, svcRow);

        if (!string.IsNullOrWhiteSpace(svc.ErrorLogTail))
        {
            LinuxNative.tl_gtk_box_append(svcCard, GtkUi.Label(svc.ErrorLogTail.Trim(), cssClass: "tl-mono tl-small tl-attention", selectable: true, wrap: true));
        }
        LinuxNative.tl_gtk_box_append(activityContentBox, svcCard);

        // Per-Project Controls (Target Branch, Full-Auto, Auto-Merge, Pause)
        var visibleProjects = FilteredProjects();
        if (visibleProjects.Count > 0)
        {
            LinuxNative.tl_gtk_box_append(activityContentBox, GtkUi.Label("PROJETS & POLITIQUES D’EXÉCUTION", cssClass: "tl-section-title"));
            foreach (var proj in visibleProjects)
            {
                var pCard = GtkUi.Box(vertical: false, spacing: 10, cssClass: "tl-card");
                var pTitle = GtkUi.Label($"{proj.Name}  ({proj.JobsActive} actifs / {proj.JobsTotal})", cssClass: "tl-bold");
                LinuxNative.tl_gtk_widget_set_expand(pTitle, 1, 0);
                LinuxNative.tl_gtk_box_append(pCard, pTitle);

                var branches = proj.EffectiveAvailableBranches;
                var bIdx = Math.Max(0, branches.ToList().IndexOf(proj.Branch));
                var capturedProj = proj;
                var branchDd = GtkUi.DropDown(branches, bIdx, idx =>
                {
                    if (idx >= 0 && idx < branches.Count && branches[idx] != capturedProj.Branch)
                        _ = RunRpcActionAsync(() => client.SetProjectBranchAsync(ActiveTarget(), capturedProj.Name, branches[idx]));
                });
                LinuxNative.tl_gtk_box_append(pCard, GtkUi.Label("Branche:", cssClass: "tl-muted tl-small"));
                LinuxNative.tl_gtk_box_append(pCard, branchDd);

                LinuxNative.tl_gtk_box_append(pCard, GtkUi.Check("Full-Auto", proj.FullAuto,
                    en => _ = RunRpcActionAsync(() => client.SetFullAutoAsync(ActiveTarget(), capturedProj.Name, en, capturedProj.Branch))));
                LinuxNative.tl_gtk_box_append(pCard, GtkUi.Check("Auto-Merge", proj.AutoMerge,
                    en => _ = RunRpcActionAsync(() => client.SetAutoMergeAsync(ActiveTarget(), en, project: capturedProj.Name))));
                LinuxNative.tl_gtk_box_append(pCard, GtkUi.Check("Pause", proj.Paused,
                    en => _ = RunRpcActionAsync(() => client.SetPauseAsync(ActiveTarget(), en, project: capturedProj.Name))));

                LinuxNative.tl_gtk_box_append(activityContentBox, pCard);
            }
        }

        // Merge Queue
        var queue = FilteredMergeQueue();
        if (queue.Count > 0)
        {
            LinuxNative.tl_gtk_box_append(activityContentBox, GtkUi.Label($"FILE DE FUSION ({queue.Count})", cssClass: "tl-section-title"));
            foreach (var item in queue)
            {
                var captured = item;
                var qCard = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card");
                var qLbl = GtkUi.Label($"PR #{item.Number} · {item.Project} · {item.Title}  [{item.State}] {item.Detail}", wrap: true);
                LinuxNative.tl_gtk_widget_set_expand(qLbl, 1, 0);
                LinuxNative.tl_gtk_box_append(qCard, qLbl);
                LinuxNative.tl_gtk_box_append(qCard, GtkUi.Button("Annuler",
                    () => _ = RunRpcActionAsync(() => client.CancelMergeQueueAsync(ActiveTarget(), captured.Slug, captured.Number)),
                    cssClass: "tl-btn-danger tl-small"));
                LinuxNative.tl_gtk_box_append(activityContentBox, qCard);
            }
        }

        // Active & Recent Jobs
        var jobs = FilteredJobs();
        LinuxNative.tl_gtk_box_append(activityContentBox, GtkUi.Label($"JOBS ACTIFS & RÉCENTS ({jobs.Count})", cssClass: "tl-section-title"));
        if (jobs.Count == 0)
        {
            LinuxNative.tl_gtk_box_append(activityContentBox, GtkUi.Label("Aucun job SoftwareFactory.", cssClass: "tl-muted tl-small"));
        }
        else
        {
            foreach (var job in jobs)
            {
                var captured = job;
                var jCard = GtkUi.Box(vertical: true, spacing: 6, cssClass: job.State is "failed" or "clarify" ? "tl-card-attention" : "tl-card");
                var hdr = GtkUi.Box(vertical: false, spacing: 8);
                var badgeCss = job.IsLive ? "tl-pill-live" : "tl-pill tl-mono";
                LinuxNative.tl_gtk_box_append(hdr, GtkUi.Label(job.IsLive ? $"● {job.State}" : job.State, cssClass: badgeCss));
                LinuxNative.tl_gtk_box_append(hdr, GtkUi.Label($"{job.Project} · {job.Id} (T{job.Attempt})", cssClass: "tl-mono tl-small tl-muted"));

                var hdrSpacer = GtkUi.Box(false);
                LinuxNative.tl_gtk_widget_set_expand(hdrSpacer, 1, 0);
                LinuxNative.tl_gtk_box_append(hdr, hdrSpacer);

                if (job.TotalTokens > 0 || job.CostUsd > 0)
                {
                    LinuxNative.tl_gtk_box_append(hdr, GtkUi.Label(
                        $"{SoftwareFactoryFormat.FormatCompactTokens(job.TotalTokens)} tok · {SoftwareFactoryFormat.FormatUsd(job.CostUsd)}",
                        cssClass: "tl-pill tl-mono tl-small"));
                }
                LinuxNative.tl_gtk_box_append(jCard, hdr);

                var title = !string.IsNullOrWhiteSpace(job.Title) ? job.Title : job.RequestPreview;
                if (!string.IsNullOrEmpty(title))
                    LinuxNative.tl_gtk_box_append(jCard, GtkUi.Label(title, cssClass: "tl-bold", wrap: true));
                if (!string.IsNullOrWhiteSpace(job.Feedback))
                    LinuxNative.tl_gtk_box_append(jCard, GtkUi.Label(job.Feedback, cssClass: "tl-muted tl-small", wrap: true));

                var actions = GtkUi.Box(vertical: false, spacing: 6);
                foreach (var pr in job.EffectivePrUrls)
                {
                    var url = pr;
                    LinuxNative.tl_gtk_box_append(actions, GtkUi.Button($"↗ {KanbanTicket.ShortPrLabel(pr)}",
                        () => GtkUi.OpenExternally(url), tooltip: pr, cssClass: "tl-pill"));
                }

                var actSp = GtkUi.Box(false);
                LinuxNative.tl_gtk_widget_set_expand(actSp, 1, 0);
                LinuxNative.tl_gtk_box_append(actions, actSp);

                LinuxNative.tl_gtk_box_append(actions, GtkUi.Button("Répondre", () => _ = PromptJobFeedbackAsync(captured, isRevision: false), cssClass: "tl-btn-flat tl-small"));
                LinuxNative.tl_gtk_box_append(actions, GtkUi.Button("Réviser", () => _ = PromptJobFeedbackAsync(captured, isRevision: true), cssClass: "tl-btn-flat tl-small"));
                LinuxNative.tl_gtk_box_append(actions, GtkUi.Button("▶ Reprendre",
                    () => _ = RunRpcActionAsync(() => client.ResumeJobAsync(ActiveTarget(), captured.Id)),
                    cssClass: "tl-btn-flat tl-small"));
                LinuxNative.tl_gtk_box_append(actions, GtkUi.Button(job.Paused ? "▶ Unpause" : "⏸ Pause",
                    () => _ = RunRpcActionAsync(() => client.SetPauseAsync(ActiveTarget(), !captured.Paused, jobId: captured.Id)),
                    cssClass: "tl-btn-flat tl-small"));
                LinuxNative.tl_gtk_box_append(actions, GtkUi.Button("📋 Logs", () => ShowJobLogsModal(captured), cssClass: "tl-btn-flat tl-small"));

                LinuxNative.tl_gtk_box_append(jCard, actions);
                LinuxNative.tl_gtk_box_append(activityContentBox, jCard);
            }
        }
    }

    // =========================================================================
    // SUB-TAB 2: QA & BUGS
    // =========================================================================

    private void RenderQaAndBugsSubTab()
    {
        LinuxNative.tl_gtk_box_clear(qaBugsContentBox);

        // QA Policy per Project + Run QA Audit
        LinuxNative.tl_gtk_box_append(qaBugsContentBox, GtkUi.Label("POLITIQUE QA & AUDITS", cssClass: "tl-section-title"));
        foreach (var proj in FilteredProjects())
        {
            var captured = proj;
            var card = GtkUi.Box(vertical: false, spacing: 10, cssClass: "tl-card");
            var nameLbl = GtkUi.Label($"{proj.Name}  ({proj.BugsOpen} bugs ouverts)", cssClass: "tl-bold");
            LinuxNative.tl_gtk_widget_set_expand(nameLbl, 1, 0);
            LinuxNative.tl_gtk_box_append(card, nameLbl);

            var bugHunt = proj.BugHunt;
            var webHealth = proj.WebHealth;
            LinuxNative.tl_gtk_box_append(card, GtkUi.Check("Chasse aux bugs", bugHunt, v =>
            {
                bugHunt = v;
                _ = RunRpcActionAsync(() => client.SetQaPolicyAsync(ActiveTarget(), captured.Name, bugHunt, webHealth));
            }));
            LinuxNative.tl_gtk_box_append(card, GtkUi.Check("Santé Web", webHealth, v =>
            {
                webHealth = v;
                _ = RunRpcActionAsync(() => client.SetQaPolicyAsync(ActiveTarget(), captured.Name, bugHunt, webHealth));
            }));
            LinuxNative.tl_gtk_box_append(card, GtkUi.Button("▶ Lancer un audit QA",
                () => _ = ShowRunQaModalAsync(captured.Name), cssClass: "tl-btn-primary tl-small"));
            LinuxNative.tl_gtk_box_append(qaBugsContentBox, card);
        }

        // Recent QA Runs
        var qaRuns = snapshot.QaRuns
            .Where(r => string.IsNullOrEmpty(selectedProjectName) || string.Equals(r.Project, selectedProjectName, StringComparison.OrdinalIgnoreCase))
            .ToArray();
        if (qaRuns.Length > 0)
        {
            LinuxNative.tl_gtk_box_append(qaBugsContentBox, GtkUi.Label($"AUDITS QA RÉCENTS ({qaRuns.Length})", cssClass: "tl-section-title"));
            foreach (var qa in qaRuns)
            {
                var captured = qa;
                var row = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card");
                var lbl = GtkUi.Label($"[{qa.State}] {qa.Project} ({qa.Rev}) · {qa.Summary} · {qa.CreatedAt}", wrap: true);
                LinuxNative.tl_gtk_widget_set_expand(lbl, 1, 0);
                LinuxNative.tl_gtk_box_append(row, lbl);
                LinuxNative.tl_gtk_box_append(row, GtkUi.Button("Rapport", () => _ = ShowJsonReportModalAsync($"Rapport QA · {captured.Id}",
                    () => client.GetQaReportJsonAsync(ActiveTarget(), captured.Id)), cssClass: "tl-btn-flat tl-small"));
                LinuxNative.tl_gtk_box_append(qaBugsContentBox, row);
            }
        }

        // Bugs Header + Filter + Report Bug button
        var bugsHeader = GtkUi.Box(vertical: false, spacing: 6);
        LinuxNative.tl_gtk_box_append(bugsHeader, GtkUi.Label("BUGS & RÉGRESSIONS", cssClass: "tl-section-title"));
        var bSpacer = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(bSpacer, 1, 0);
        LinuxNative.tl_gtk_box_append(bugsHeader, bSpacer);

        foreach (var (key, lbl) in new[] { ("open", "Ouverts"), ("fixed", "Résolus"), ("all", "Tous") })
        {
            var capturedKey = key;
            var css = bugStatusFilter == key ? "tl-btn-flat tl-btn-selected tl-small" : "tl-btn-flat tl-small";
            LinuxNative.tl_gtk_box_append(bugsHeader, GtkUi.Button(lbl, () => { bugStatusFilter = capturedKey; RenderQaAndBugsSubTab(); }, cssClass: css));
        }
        LinuxNative.tl_gtk_box_append(bugsHeader, GtkUi.Button("+ Signaler un bug", ShowReportBugModal, cssClass: "tl-btn-primary tl-small"));
        LinuxNative.tl_gtk_box_append(qaBugsContentBox, bugsHeader);

        var bugs = snapshot.Bugs
            .Where(b => (string.IsNullOrEmpty(selectedProjectName) || string.Equals(b.Project, selectedProjectName, StringComparison.OrdinalIgnoreCase)) &&
                        (bugStatusFilter == "all" || string.Equals(b.Status, bugStatusFilter, StringComparison.OrdinalIgnoreCase)))
            .ToArray();

        if (bugs.Length == 0)
        {
            LinuxNative.tl_gtk_box_append(qaBugsContentBox, GtkUi.Label("Aucun bug dans ce filtre.", cssClass: "tl-muted tl-small"));
        }
        else
        {
            foreach (var bug in bugs)
            {
                var captured = bug;
                var bCard = GtkUi.Box(vertical: true, spacing: 4, cssClass: bug.Status == "open" ? "tl-card-attention" : "tl-card");
                var top = GtkUi.Box(vertical: false, spacing: 8);
                LinuxNative.tl_gtk_box_append(top, GtkUi.Label($"[{bug.Severity.ToUpperInvariant()}] {bug.Title}", cssClass: "tl-bold", wrap: true));
                var sp = GtkUi.Box(false);
                LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
                LinuxNative.tl_gtk_box_append(top, sp);
                LinuxNative.tl_gtk_box_append(top, GtkUi.Label($"{bug.Project} · {bug.Category} · {bug.Status}", cssClass: "tl-pill tl-mono tl-small"));
                if (bug.Status == "open")
                {
                    LinuxNative.tl_gtk_box_append(top, GtkUi.Button("Résoudre…", () => ShowResolveBugModal(captured), cssClass: "tl-btn-flat tl-small"));
                }
                LinuxNative.tl_gtk_box_append(bCard, top);

                if (!string.IsNullOrWhiteSpace(bug.Observed))
                    LinuxNative.tl_gtk_box_append(bCard, GtkUi.Label($"Observé : {bug.Observed}", cssClass: "tl-small", wrap: true));
                if (!string.IsNullOrWhiteSpace(bug.Guardrail))
                    LinuxNative.tl_gtk_box_append(bCard, GtkUi.Label($"Garde-fou : {bug.Guardrail}", cssClass: "tl-muted tl-small", wrap: true));

                LinuxNative.tl_gtk_box_append(qaBugsContentBox, bCard);
            }
        }
    }

    // =========================================================================
    // SUB-TAB 3: DÉBLOQUEUR (Preserves unsaved edits across polls!)
    // =========================================================================

    private void BuildUnblockerPolicyForm()
    {
        LinuxNative.tl_gtk_box_append(unblockPolicyCard, GtkUi.Label("POLITIQUE DU DÉBLOQUEUR AUTOMATIQUE", cssClass: "tl-section-title"));

        ubEnabledChk = GtkUi.Check("Activer la surveillance automatique des jobs bloqués", false, _ => MarkUbDirty());
        ubAutoFixChk = GtkUi.Check("Autoriser l’auto-réparation du code SoftwareFactory (auto_fix_sf)", true, _ => MarkUbDirty());
        LinuxNative.tl_gtk_box_append(unblockPolicyCard, ubEnabledChk);
        LinuxNative.tl_gtk_box_append(unblockPolicyCard, ubAutoFixChk);

        var row = GtkUi.Box(vertical: false, spacing: 10);
        ubMaxAttemptsEntry = GtkUi.Entry("2", "2", onChanged: _ => MarkUbDirty());
        ubCooldownEntry = GtkUi.Entry("120", "120", onChanged: _ => MarkUbDirty());
        ubMaxParallelEntry = GtkUi.Entry("1", "1", onChanged: _ => MarkUbDirty());
        LinuxNative.tl_gtk_widget_set_size_request(ubMaxAttemptsEntry, 70, -1);
        LinuxNative.tl_gtk_widget_set_size_request(ubCooldownEntry, 80, -1);
        LinuxNative.tl_gtk_widget_set_size_request(ubMaxParallelEntry, 70, -1);

        LinuxNative.tl_gtk_box_append(row, GtkUi.Label("Max tentatives/job :", cssClass: "tl-small tl-muted"));
        LinuxNative.tl_gtk_box_append(row, ubMaxAttemptsEntry);
        LinuxNative.tl_gtk_box_append(row, GtkUi.Label("Cooldown (s) :", cssClass: "tl-small tl-muted"));
        LinuxNative.tl_gtk_box_append(row, ubCooldownEntry);
        LinuxNative.tl_gtk_box_append(row, GtkUi.Label("Parallélisme :", cssClass: "tl-small tl-muted"));
        LinuxNative.tl_gtk_box_append(row, ubMaxParallelEntry);
        LinuxNative.tl_gtk_box_append(unblockPolicyCard, row);

        ubRepoLabel = GtkUi.Label("", cssClass: "tl-muted tl-mono tl-small");
        LinuxNative.tl_gtk_box_append(unblockPolicyCard, ubRepoLabel);

        var btns = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("▶ Lancer maintenant", () =>
            _ = RunRpcActionAsync(() => client.RunUnblockAsync(ActiveTarget(), force: true))));
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(btns, sp);
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Réinitialiser", () =>
        {
            ubFormDirty = false;
            ApplyUnblockPolicyToForm(snapshot.UnblockPolicy);
        }));
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Enregistrer la politique", () => _ = SaveUnblockPolicyAsync(), cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(unblockPolicyCard, btns);
    }

    private void MarkUbDirty()
    {
        if (!suppressUbDirty)
            ubFormDirty = true;
    }

    private void ApplyUnblockPolicyToForm(SFUnblockPolicy pol)
    {
        suppressUbDirty = true;
        try
        {
            LinuxNative.tl_gtk_check_set_active(ubEnabledChk, pol.Enabled ? 1 : 0);
            LinuxNative.tl_gtk_check_set_active(ubAutoFixChk, pol.AutoFixSf ? 1 : 0);
            LinuxNative.tl_gtk_entry_set_text(ubMaxAttemptsEntry, pol.MaxAttemptsPerJob.ToString(CultureInfo.InvariantCulture));
            LinuxNative.tl_gtk_entry_set_text(ubCooldownEntry, pol.CooldownSeconds.ToString(CultureInfo.InvariantCulture));
            LinuxNative.tl_gtk_entry_set_text(ubMaxParallelEntry, pol.MaxParallel.ToString(CultureInfo.InvariantCulture));
            LinuxNative.tl_gtk_label_set_text(ubRepoLabel, string.IsNullOrEmpty(pol.SfRepo) ? "" : $"Dépôt SF : {pol.SfRepo}");
            ubFormInitialized = true;
        }
        finally
        {
            suppressUbDirty = false;
        }
    }

    private async Task SaveUnblockPolicyAsync()
    {
        var policy = new SFUnblockPolicy(
            Enabled: LinuxNative.tl_gtk_check_get_active(ubEnabledChk) != 0,
            AutoFixSf: LinuxNative.tl_gtk_check_get_active(ubAutoFixChk) != 0,
            MaxAttemptsPerJob: int.TryParse(GtkUi.GetEntryText(ubMaxAttemptsEntry), out var ma) ? Math.Clamp(ma, 1, 20) : 2,
            CooldownSeconds: int.TryParse(GtkUi.GetEntryText(ubCooldownEntry), out var cd) ? Math.Max(0, cd) : 120,
            MaxParallel: int.TryParse(GtkUi.GetEntryText(ubMaxParallelEntry), out var mp) ? Math.Clamp(mp, 1, 6) : 1,
            SfRepo: snapshot.UnblockPolicy.SfRepo);

        try
        {
            var saved = await client.SetUnblockPolicyAsync(ActiveTarget(), policy);
            ubFormDirty = false;
            GtkUi.Dispatch(() => ApplyUnblockPolicyToForm(saved));
            await RefreshAsync();
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Erreur Débloqueur", ex.Message);
        }
    }

    private void RenderUnblockerSubTab()
    {
        // Only overwrite policy form when user does NOT have unsaved edits!
        if (!ubFormInitialized || !ubFormDirty)
            ApplyUnblockPolicyToForm(snapshot.UnblockPolicy);

        LinuxNative.tl_gtk_box_clear(unblockRunsBox);
        var runs = snapshot.UnblockRuns
            .Where(r => string.IsNullOrEmpty(selectedProjectName) || string.Equals(r.Project, selectedProjectName, StringComparison.OrdinalIgnoreCase))
            .ToArray();

        if (runs.Length == 0)
        {
            LinuxNative.tl_gtk_box_append(unblockRunsBox, GtkUi.Label("Aucune intervention du débloqueur enregistrée.", cssClass: "tl-muted tl-small"));
            return;
        }

        foreach (var run in runs)
        {
            var captured = run;
            var card = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card");
            var info = $"[{run.State}] Job {run.JobId} ({run.Project}) · {run.Action} · {run.Summary} · {run.CreatedAt}";
            var lbl = GtkUi.Label(info, wrap: true);
            LinuxNative.tl_gtk_widget_set_expand(lbl, 1, 0);
            LinuxNative.tl_gtk_box_append(card, lbl);
            LinuxNative.tl_gtk_box_append(card, GtkUi.Button("Rapport", () =>
                _ = ShowJsonReportModalAsync($"Intervention · {captured.Id}",
                    () => client.ShowUnblockJsonAsync(ActiveTarget(), captured.Id)), cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(unblockRunsBox, card);
        }
    }

    // =========================================================================
    // SUB-TAB 4: MÉTRIQUES & CAIRO ROLE TOKEN SPARKLINES
    // =========================================================================

    private void RenderMetricsSubTab()
    {
        LinuxNative.tl_gtk_box_clear(metricsContentBox);
        liveSparklines.Clear();

        var m = snapshot.Metrics;

        // 4 KPI Summary Cards Row
        var kpiRow = GtkUi.Box(vertical: false, spacing: 10);
        LinuxNative.tl_gtk_box_append(kpiRow, BuildKpiCard(
            "JOBS",
            $"{m.Jobs.Verified} vérifiés / {m.Jobs.Total}",
            $"1er essai: {m.Jobs.VerifiedFirstTry} · Réparés: {m.Jobs.RepairedThenVerified} · Échecs: {m.Jobs.Failed}"));
        LinuxNative.tl_gtk_box_append(kpiRow, BuildKpiCard(
            "PREUVES & TESTS",
            $"{m.Proofs.Passed} réussies / {m.Proofs.Total}",
            $"Régressions stoppées: {m.Proofs.RegressionsCaught}/{m.Proofs.RegressionRuns}"));
        var detRate = m.Bugs.DetectionRate.HasValue ? $"{m.Bugs.DetectionRate.Value * 100.0:F0}%" : "—";
        LinuxNative.tl_gtk_box_append(kpiRow, BuildKpiCard(
            "QUALITÉ & GARDE-FOUS",
            $"Détection {detRate}",
            $"Ouverts: {m.Bugs.Open} · Résolus: {m.Bugs.Fixed} · Garde-fous: {m.Bugs.GuardrailsCount}"));
        LinuxNative.tl_gtk_box_append(kpiRow, BuildKpiCard(
            "CONSOMMATION IA",
            $"{SoftwareFactoryFormat.FormatCompactTokens(m.Usage.TotalTokens)} tok",
            $"{SoftwareFactoryFormat.FormatUsd(m.Usage.CostUsd)} · {m.Usage.Calls} appels"));
        LinuxNative.tl_gtk_box_append(metricsContentBox, kpiRow);

        // Per-Role Token Evolution Cairo Sparkline Charts (Par période / Cumulé toggle!)
        var chartHeader = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(chartHeader, GtkUi.Label("ÉVOLUTION DES TOKENS PAR RÔLE", cssClass: "tl-section-title"));
        var chSp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(chSp, 1, 0);
        LinuxNative.tl_gtk_box_append(chartHeader, chSp);

        var periodicBtn = GtkUi.Button("Par période", () =>
        {
            chartMode = SFRoleChartMode.Periodic;
            RenderMetricsSubTab();
        }, cssClass: chartMode == SFRoleChartMode.Periodic ? "tl-btn-flat tl-btn-selected tl-small" : "tl-btn-flat tl-small");
        var cumulBtn = GtkUi.Button("Cumulé", () =>
        {
            chartMode = SFRoleChartMode.Cumulative;
            RenderMetricsSubTab();
        }, cssClass: chartMode == SFRoleChartMode.Cumulative ? "tl-btn-flat tl-btn-selected tl-small" : "tl-btn-flat tl-small");
        LinuxNative.tl_gtk_box_append(chartHeader, periodicBtn);
        LinuxNative.tl_gtk_box_append(chartHeader, cumulBtn);
        LinuxNative.tl_gtk_box_append(metricsContentBox, chartHeader);

        var seriesList = SoftwareFactoryRoleCharts.BuildSeries(usagePoints, selectedProjectName, chartMode);
        if (seriesList.Count == 0)
        {
            LinuxNative.tl_gtk_box_append(metricsContentBox,
                GtkUi.Label("Aucun historique `agent_usage` disponible pour tracer les courbes par rôle.", cssClass: "tl-muted tl-small"));
        }
        else
        {
            foreach (var series in seriesList)
            {
                var sparkCard = new RoleSparklineCard(series, paletteProvider);
                liveSparklines.Add(sparkCard);
                LinuxNative.tl_gtk_box_append(metricsContentBox, sparkCard.Widget);
            }
        }

        // Provider & Role Breakdown
        if (m.Usage.ByProvider.Count > 0)
        {
            LinuxNative.tl_gtk_box_append(metricsContentBox, GtkUi.Label("RÉPARTITION PAR FOURNISSEUR", cssClass: "tl-section-title"));
            foreach (var (prov, bucket) in m.Usage.ByProvider.OrderByDescending(kv => kv.Value.TotalTokens))
            {
                var r = GtkUi.Box(vertical: false, spacing: 10, cssClass: "tl-card");
                var l = GtkUi.Label(prov, cssClass: "tl-bold");
                LinuxNative.tl_gtk_widget_set_expand(l, 1, 0);
                LinuxNative.tl_gtk_box_append(r, l);
                LinuxNative.tl_gtk_box_append(r, GtkUi.Label(
                    $"{bucket.Calls} appels · {SoftwareFactoryFormat.FormatCompactTokens(bucket.TotalTokens)} tok · {SoftwareFactoryFormat.FormatUsd(bucket.CostUsd)}",
                    cssClass: "tl-mono tl-small"));
                LinuxNative.tl_gtk_box_append(metricsContentBox, r);
            }
        }

        if (m.Usage.ByRole.Count > 0)
        {
            LinuxNative.tl_gtk_box_append(metricsContentBox, GtkUi.Label("RÉPARTITION PAR RÔLE", cssClass: "tl-section-title"));
            foreach (var (role, bucket) in m.Usage.ByRole.OrderByDescending(kv => kv.Value.TotalTokens))
            {
                var r = GtkUi.Box(vertical: false, spacing: 10, cssClass: "tl-card");
                var l = GtkUi.Label(role, cssClass: "tl-bold");
                LinuxNative.tl_gtk_widget_set_expand(l, 1, 0);
                LinuxNative.tl_gtk_box_append(r, l);
                LinuxNative.tl_gtk_box_append(r, GtkUi.Label(
                    $"{bucket.Calls} appels · {SoftwareFactoryFormat.FormatCompactTokens(bucket.TotalTokens)} tok · {SoftwareFactoryFormat.FormatUsd(bucket.CostUsd)}",
                    cssClass: "tl-mono tl-small"));
                LinuxNative.tl_gtk_box_append(metricsContentBox, r);
            }
        }

        // Memory Journeys & Design Profile Inspector
        var targetProj = selectedProjectName ?? projectNames.FirstOrDefault();
        if (!string.IsNullOrEmpty(targetProj))
        {
            var memHeader = GtkUi.Box(vertical: false, spacing: 8);
            LinuxNative.tl_gtk_box_append(memHeader, GtkUi.Label($"MÉMOIRE & PROFIL DESIGN ({targetProj})", cssClass: "tl-section-title"));
            LinuxNative.tl_gtk_box_append(memHeader, GtkUi.Button("Charger parcours & design", () => _ = LoadProjectMemoryAndDesignAsync(targetProj), cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(metricsContentBox, memHeader);

            if (loadedMemory is not null && string.Equals(loadedMemory.Project, targetProj, StringComparison.OrdinalIgnoreCase))
            {
                var mCard = GtkUi.Box(vertical: true, spacing: 4, cssClass: "tl-card");
                LinuxNative.tl_gtk_box_append(mCard, GtkUi.Label($"{loadedMemory.Journeys.Count} parcours vérifié(s) en mémoire", cssClass: "tl-bold"));
                foreach (var j in loadedMemory.Journeys.Take(12))
                    LinuxNative.tl_gtk_box_append(mCard, GtkUi.Label($"• [{j.Id}] {j.Criterion} → {j.Expected}", cssClass: "tl-small tl-muted", wrap: true));
                LinuxNative.tl_gtk_box_append(metricsContentBox, mCard);
            }
            if (loadedDesign is not null && string.Equals(loadedDesign.Project, targetProj, StringComparison.OrdinalIgnoreCase))
            {
                var dCard = GtkUi.Box(vertical: true, spacing: 4, cssClass: "tl-card");
                LinuxNative.tl_gtk_box_append(dCard, GtkUi.Label(
                    loadedDesign.Configured
                        ? $"Design configuré · Police: {loadedDesign.Policy?.Font ?? "auto"} · {loadedDesign.Policy?.Views.Count ?? 0} vue(s)"
                        : "Aucun profil design configuré.",
                    cssClass: "tl-small"));
                LinuxNative.tl_gtk_box_append(metricsContentBox, dCard);
            }
        }
    }

    private static nint BuildKpiCard(string label, string primary, string secondary)
    {
        var card = GtkUi.Box(vertical: true, spacing: 4, cssClass: "tl-card");
        LinuxNative.tl_gtk_widget_set_expand(card, 1, 0);
        LinuxNative.tl_gtk_box_append(card, GtkUi.Label(label, cssClass: "tl-section-title"));
        LinuxNative.tl_gtk_box_append(card, GtkUi.Label(primary, cssClass: "tl-h2"));
        LinuxNative.tl_gtk_box_append(card, GtkUi.Label(secondary, cssClass: "tl-muted tl-small", wrap: true));
        return card;
    }

    private async Task LoadProjectMemoryAndDesignAsync(string project)
    {
        try
        {
            var memTask = client.ListMemoryAsync(ActiveTarget(), project);
            var desTask = client.ShowDesignAsync(ActiveTarget(), project);
            await Task.WhenAll(memTask, desTask);
            GtkUi.Dispatch(() =>
            {
                loadedMemory = memTask.Result;
                loadedDesign = desTask.Result;
                if (activeSubTab == 3)
                    RenderMetricsSubTab();
            });
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Mémoire & Design", ex.Message);
        }
    }

    /// <summary>
    /// Custom Cairo GtkDrawingArea sparkline card for a single SoftwareFactory AI role's token time-series.
    /// </summary>
    private sealed class RoleSparklineCard
    {
        private readonly SFRoleChartSeries series;
        private readonly Func<ThemePalette> paletteProvider;
        private readonly nint readoutLabel;
        private readonly nint canvas;
        private readonly LinuxNative.DrawCb drawCb;
        private readonly LinuxNative.MouseMoveCb moveCb;
        private readonly LinuxNative.IntCb hoverCb;
        private int hoveredSampleIndex = -1;

        public nint Widget { get; }

        public RoleSparklineCard(SFRoleChartSeries series, Func<ThemePalette> paletteProvider)
        {
            this.series = series;
            this.paletteProvider = paletteProvider;

            Widget = GtkUi.Box(vertical: true, spacing: 4, cssClass: "tl-card");
            var top = GtkUi.Box(vertical: false, spacing: 8);
            var title = $"{series.Role}  ·  {SoftwareFactoryFormat.FormatUsd(series.TotalCostUsd)}  ({series.BucketLabel})";
            var titleLbl = GtkUi.Label(title, cssClass: "tl-bold");
            LinuxNative.tl_gtk_widget_set_expand(titleLbl, 1, 0);
            readoutLabel = GtkUi.Label(series.DefaultSummaryText, cssClass: "tl-mono tl-small tl-muted");
            LinuxNative.tl_gtk_box_append(top, titleLbl);
            LinuxNative.tl_gtk_box_append(top, readoutLabel);
            LinuxNative.tl_gtk_box_append(Widget, top);

            drawCb = GtkUi.Pin<LinuxNative.DrawCb>(OnDraw);
            moveCb = GtkUi.Pin<LinuxNative.MouseMoveCb>(OnMouseMove);
            hoverCb = GtkUi.Pin<LinuxNative.IntCb>((_, h) =>
            {
                if (h == 0)
                {
                    hoveredSampleIndex = -1;
                    LinuxNative.tl_gtk_label_set_text(readoutLabel, series.DefaultSummaryText);
                    LinuxNative.tl_gtk_widget_queue_draw(canvas);
                }
            });

            canvas = LinuxNative.tl_gtk_canvas_new(drawCb, null, 0);
            LinuxNative.tl_gtk_widget_set_size_request(canvas, -1, 78);
            LinuxNative.tl_gtk_widget_set_expand(canvas, 1, 0);
            LinuxNative.tl_gtk_attach_mouse(canvas, null, moveCb, hoverCb, 0);
            LinuxNative.tl_gtk_box_append(Widget, canvas);

            var axis = GtkUi.Box(vertical: false, spacing: 8);
            var (startLbl, endLbl) = series.FormatAxisDateLabels();
            LinuxNative.tl_gtk_box_append(axis, GtkUi.Label(startLbl, cssClass: "tl-muted tl-small tl-mono"));
            var sp = GtkUi.Box(false);
            LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
            LinuxNative.tl_gtk_box_append(axis, sp);
            LinuxNative.tl_gtk_box_append(axis, GtkUi.Label($"max {SoftwareFactoryFormat.FormatCompactTokens(series.PeakTokens)}", cssClass: "tl-muted tl-small tl-mono"));
            LinuxNative.tl_gtk_box_append(axis, GtkUi.Label(endLbl, cssClass: "tl-muted tl-small tl-mono"));
            LinuxNative.tl_gtk_box_append(Widget, axis);
        }

        public void Redraw() => LinuxNative.tl_gtk_widget_queue_draw(canvas);

        private void OnMouseMove(nint userData, double x, double y, uint state)
        {
            var w = Math.Max(1, LinuxNative.tl_gtk_widget_get_width(canvas));
            if (series.Samples.Count == 0) return;

            var normX = Math.Clamp((x - 8.0) / Math.Max(1.0, w - 16.0), 0.0, 1.0);
            var bestIdx = 0;
            var bestDist = double.MaxValue;
            for (var i = 0; i < series.Samples.Count; i++)
            {
                var d = Math.Abs(series.Samples[i].NormalizedX - normX);
                if (d < bestDist) { bestDist = d; bestIdx = i; }
            }
            if (bestIdx != hoveredSampleIndex)
            {
                hoveredSampleIndex = bestIdx;
                LinuxNative.tl_gtk_label_set_text(readoutLabel, series.FormatHoverReadout(series.Samples[bestIdx]));
                LinuxNative.tl_gtk_widget_queue_draw(canvas);
            }
        }

        private void OnDraw(nint userData, nint cr, int width, int height)
        {
            var pal = paletteProvider();
            var color = series.ColorFor(pal.IsNight);
            const double padX = 8.0;
            const double padY = 8.0;
            var plotW = Math.Max(4.0, width - padX * 2.0);
            var plotH = Math.Max(4.0, height - padY * 2.0);

            LinuxNative.tl_cairo_rounded_rect(cr, 0, 0, width, height, 5.0, pal.InputSurface, 1.0, pal.Border, 1.0, 1.0);
            LinuxNative.tl_cairo_line(cr, padX, padY + plotH * 0.5, padX + plotW, padY + plotH * 0.5, pal.Border, 0.55, 1.0);

            if (series.Samples.Count == 0) return;

            double prevX = 0, prevY = 0;
            for (var i = 0; i < series.Samples.Count; i++)
            {
                var s = series.Samples[i];
                var px = padX + s.NormalizedX * plotW;
                var py = padY + (1.0 - s.NormalizedY) * plotH;

                // Subtle vertical stem fill under sparkline
                LinuxNative.tl_cairo_line(cr, px, py, px, padY + plotH, color, 0.14, Math.Max(2.0, plotW / Math.Max(12, series.Samples.Count)));

                if (i > 0)
                    LinuxNative.tl_cairo_line(cr, prevX, prevY, px, py, color, 0.95, 2.0);

                var dotRadius = i == hoveredSampleIndex ? 3.5 : (series.Samples.Count <= 36 ? 2.0 : 0.0);
                if (dotRadius > 0)
                {
                    LinuxNative.tl_cairo_rounded_rect(cr, px - dotRadius, py - dotRadius, dotRadius * 2, dotRadius * 2, dotRadius,
                        i == hoveredSampleIndex ? pal.Text : color, 1.0, 0, 0, 0);
                }

                prevX = px;
                prevY = py;
            }
        }
    }

    // =========================================================================
    // MODALS (Submit Job, Answer/Revise, Job Logs, Run QA, Report/Resolve Bug, JSON Report)
    // =========================================================================

    private async Task ShowSubmitJobModalAsync()
    {
        var projects = projectNames.Count > 0
            ? projectNames
            : state.Projects.Where(p => !p.IsArchived && p.Location.ConnectionId == ActiveTarget().ConnectionId).Select(p => p.Name).ToList();
        if (projects.Count == 0)
        {
            GtkDialogs.ShowInfo(parentWindow, "Nouvelle demande", "Ajoutez ou ouvrez d’abord un projet sur cette machine.");
            return;
        }

        nint dlg = 0;
        var closeCb = GtkUi.Pin<LinuxNative.BoolCb>(_ => { if (dlg != 0) LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; return 1; });
        dlg = LinuxNative.tl_gtk_dialog_new(parentWindow, "Nouvelle demande SoftwareFactory", 560, 360, 1, closeCb, 0);

        var box = GtkUi.Box(vertical: true, spacing: 10, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(box, 16, 16, 16, 16);

        var defIdx = !string.IsNullOrEmpty(selectedProjectName) ? Math.Max(0, projects.IndexOf(selectedProjectName)) : 0;
        var projDd = GtkUi.DropDown(projects, defIdx);
        var reqTv = GtkUi.TextView(monospace: false, editable: true, wrap: true);
        var runNowChk = GtkUi.Check("Lancer l’exécution immédiatement", true);

        LinuxNative.tl_gtk_box_append(box, GtkUi.Label("Projet :", cssClass: "tl-small tl-muted"));
        LinuxNative.tl_gtk_box_append(box, projDd);
        LinuxNative.tl_gtk_box_append(box, GtkUi.Label("Demande détaillée :", cssClass: "tl-small tl-muted"));
        LinuxNative.tl_gtk_box_append(box, GtkUi.Scrolled(reqTv));
        LinuxNative.tl_gtk_box_append(box, runNowChk);

        var btns = GtkUi.Box(vertical: false, spacing: 8);
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(btns, sp);
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Annuler", () => { LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; }));
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Soumettre", () =>
        {
            var pIdx = Math.Clamp(LinuxNative.tl_gtk_dropdown_get_selected(projDd), 0, projects.Count - 1);
            var reqText = GtkUi.GetTextViewText(reqTv).Trim();
            var runNow = LinuxNative.tl_gtk_check_get_active(runNowChk) != 0;
            if (string.IsNullOrEmpty(reqText)) return;
            LinuxNative.tl_gtk_window_destroy(dlg);
            dlg = 0;
            _ = RunRpcActionAsync(() => client.SubmitJobAsync(ActiveTarget(), projects[pIdx], reqText, runNow));
        }, cssClass: "tl-btn-primary"));

        LinuxNative.tl_gtk_box_append(box, btns);
        LinuxNative.tl_gtk_window_set_child(dlg, box);
        LinuxNative.tl_gtk_window_present(dlg);
        await Task.CompletedTask;
    }

    private async Task PromptJobFeedbackAsync(SFJobSummary job, bool isRevision)
    {
        var text = await GtkDialogs.PromptTextAsync(
            parentWindow,
            isRevision ? $"Demander une révision · {job.Id}" : $"Répondre au job · {job.Id}",
            isRevision ? "Consignes de révision :" : "Réponse pour l’agent :",
            confirmLabel: "Envoyer");
        if (string.IsNullOrWhiteSpace(text)) return;

        await RunRpcActionAsync(() => isRevision
            ? client.ReviseJobAsync(ActiveTarget(), job.Id, text)
            : client.AnswerJobAsync(ActiveTarget(), job.Id, text));
    }

    private void ShowJobLogsModal(SFJobSummary job)
    {
        nint dlg = 0;
        uint pollTimer = 0;
        var closed = false;

        void Close()
        {
            if (closed) return;
            closed = true;
            GtkUi.StopTimer(ref pollTimer);
            if (dlg != 0) { LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; }
        }

        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ => { Close(); return 1; });
        dlg = LinuxNative.tl_gtk_dialog_new(parentWindow, $"Journaux · {job.Project} · {job.Id}", 820, 600, 1, onClose, 0);

        var root = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(root, 12, 12, 12, 12);

        var synthTicket = new KanbanTicket(title: job.Title, jobId: job.Id, prUrls: job.EffectivePrUrls);
        LinuxKanbanTicketDialog.BuildActivityInspectorInto(
            root,
            synthTicket,
            ActiveTarget(),
            paletteProvider,
            isClosed: () => closed,
            out var triggerRefresh,
            out pollTimer,
            explicitJobId: job.Id);

        LinuxNative.tl_gtk_window_set_child(dlg, root);
        LinuxNative.tl_gtk_window_present(dlg);
        triggerRefresh();
    }

    private async Task ShowRunQaModalAsync(string project)
    {
        nint dlg = 0;
        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ => { if (dlg != 0) LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; return 1; });
        dlg = LinuxNative.tl_gtk_dialog_new(parentWindow, $"Audit QA · {project}", 420, 230, 1, onClose, 0);

        var box = GtkUi.Box(vertical: true, spacing: 10, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(box, 16, 16, 16, 16);

        var staticChk = GtkUi.Check("Analyse statique uniquement (static_only)", false);
        var kanbanChk = GtkUi.Check("Créer des cartes Kanban pour les problèmes trouvés", true);
        var jobsChk = GtkUi.Check("Soumettre immédiatement des jobs correctifs", false);
        LinuxNative.tl_gtk_box_append(box, staticChk);
        LinuxNative.tl_gtk_box_append(box, kanbanChk);
        LinuxNative.tl_gtk_box_append(box, jobsChk);

        var btns = GtkUi.Box(vertical: false, spacing: 8);
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(btns, sp);
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Annuler", () => { LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; }));
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Lancer l’audit", () =>
        {
            var st = LinuxNative.tl_gtk_check_get_active(staticChk) != 0;
            var kb = LinuxNative.tl_gtk_check_get_active(kanbanChk) != 0;
            var jb = LinuxNative.tl_gtk_check_get_active(jobsChk) != 0;
            LinuxNative.tl_gtk_window_destroy(dlg);
            dlg = 0;
            _ = RunRpcActionAsync(() => client.RunQaAsync(ActiveTarget(), project, st, kb, jb));
        }, cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(box, btns);

        LinuxNative.tl_gtk_window_set_child(dlg, box);
        LinuxNative.tl_gtk_window_present(dlg);
        await Task.CompletedTask;
    }

    private void ShowReportBugModal()
    {
        var projects = projectNames.Count > 0 ? projectNames : ["default"];
        nint dlg = 0;
        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ => { if (dlg != 0) LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; return 1; });
        dlg = LinuxNative.tl_gtk_dialog_new(parentWindow, "Signaler un bug", 540, 480, 1, onClose, 0);

        var box = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(box, 14, 14, 16, 16);

        var projDd = GtkUi.DropDown(projects, !string.IsNullOrEmpty(selectedProjectName) ? Math.Max(0, projects.IndexOf(selectedProjectName)) : 0);
        var severities = snapshot.BugSeverities.Count > 0 ? snapshot.BugSeverities : SFOverviewSnapshot.DefaultBugSeverities;
        var categories = snapshot.BugCategories.Count > 0 ? snapshot.BugCategories : SFOverviewSnapshot.DefaultBugCategories;
        var sevDd = GtkUi.DropDown(severities, Math.Max(0, severities.ToList().IndexOf("high")));
        var catDd = GtkUi.DropDown(categories, 0);

        var titleEntry = GtkUi.Entry("", "Titre concis du bug");
        var obsEntry = GtkUi.Entry("", "Comportement observé");
        var expEntry = GtkUi.Entry("", "Comportement attendu");
        var fileEntry = GtkUi.Entry("", "Fichier concerné (optionnel)");
        var guardEntry = GtkUi.Entry("", "Garde-fou / règle préventive (optionnel)");
        var submitChk = GtkUi.Check("Soumettre et lancer un job correctif immédiatement", true);

        LinuxNative.tl_gtk_box_append(box, projDd);
        var metaRow = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(metaRow, GtkUi.Label("Sévérité:", cssClass: "tl-small tl-muted"));
        LinuxNative.tl_gtk_box_append(metaRow, sevDd);
        LinuxNative.tl_gtk_box_append(metaRow, GtkUi.Label("Catégorie:", cssClass: "tl-small tl-muted"));
        LinuxNative.tl_gtk_box_append(metaRow, catDd);
        LinuxNative.tl_gtk_box_append(box, metaRow);

        LinuxNative.tl_gtk_box_append(box, titleEntry);
        LinuxNative.tl_gtk_box_append(box, obsEntry);
        LinuxNative.tl_gtk_box_append(box, expEntry);
        LinuxNative.tl_gtk_box_append(box, fileEntry);
        LinuxNative.tl_gtk_box_append(box, guardEntry);
        LinuxNative.tl_gtk_box_append(box, submitChk);

        var btns = GtkUi.Box(vertical: false, spacing: 8);
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(btns, sp);
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Annuler", () => { LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; }));
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Signaler", () =>
        {
            var title = GtkUi.GetEntryText(titleEntry).Trim();
            if (string.IsNullOrEmpty(title)) return;
            var draft = new SFBugReportDraft
            {
                Project = projects[Math.Clamp(LinuxNative.tl_gtk_dropdown_get_selected(projDd), 0, projects.Count - 1)],
                Severity = severities[Math.Clamp(LinuxNative.tl_gtk_dropdown_get_selected(sevDd), 0, severities.Count - 1)],
                Category = categories[Math.Clamp(LinuxNative.tl_gtk_dropdown_get_selected(catDd), 0, categories.Count - 1)],
                Title = title,
                Observed = GtkUi.GetEntryText(obsEntry),
                Expected = GtkUi.GetEntryText(expEntry),
                File = GtkUi.GetEntryText(fileEntry),
                Guardrail = GtkUi.GetEntryText(guardEntry),
                SubmitJob = LinuxNative.tl_gtk_check_get_active(submitChk) != 0
            };
            LinuxNative.tl_gtk_window_destroy(dlg);
            dlg = 0;
            _ = RunRpcActionAsync(() => client.ReportBugAsync(ActiveTarget(), draft));
        }, cssClass: "tl-btn-primary"));

        LinuxNative.tl_gtk_box_append(box, btns);
        LinuxNative.tl_gtk_window_set_child(dlg, box);
        LinuxNative.tl_gtk_window_present(dlg);
    }

    private void ShowResolveBugModal(SFBugItem bug)
    {
        nint dlg = 0;
        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ => { if (dlg != 0) LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; return 1; });
        dlg = LinuxNative.tl_gtk_dialog_new(parentWindow, $"Résoudre · {bug.Title}", 460, 230, 1, onClose, 0);

        var box = GtkUi.Box(vertical: true, spacing: 10, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(box, 16, 16, 16, 16);

        string[] statuses = ["fixed", "wontfix", "duplicate"];
        var stDd = GtkUi.DropDown(statuses, 0);
        var guardEntry = GtkUi.Entry(bug.Guardrail, "Garde-fou ajouté (optionnel)");

        LinuxNative.tl_gtk_box_append(box, GtkUi.Label("Statut de résolution :", cssClass: "tl-small tl-muted"));
        LinuxNative.tl_gtk_box_append(box, stDd);
        LinuxNative.tl_gtk_box_append(box, guardEntry);

        var btns = GtkUi.Box(vertical: false, spacing: 8);
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(btns, sp);
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Annuler", () => { LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; }));
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Confirmer", () =>
        {
            var st = statuses[Math.Clamp(LinuxNative.tl_gtk_dropdown_get_selected(stDd), 0, statuses.Length - 1)];
            var gr = GtkUi.GetEntryText(guardEntry).Trim();
            LinuxNative.tl_gtk_window_destroy(dlg);
            dlg = 0;
            _ = RunRpcActionAsync(() => client.ResolveBugAsync(ActiveTarget(), bug.Id, st, gr));
        }, cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(box, btns);

        LinuxNative.tl_gtk_window_set_child(dlg, box);
        LinuxNative.tl_gtk_window_present(dlg);
    }

    private async Task ShowJsonReportModalAsync(string title, Func<Task<string>> loader)
    {
        try
        {
            var json = await loader();
            GtkUi.Dispatch(() =>
            {
                nint dlg = 0;
                var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ => { if (dlg != 0) LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; return 1; });
                dlg = LinuxNative.tl_gtk_dialog_new(parentWindow, title, 720, 520, 1, onClose, 0);

                var box = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-window");
                LinuxNative.tl_gtk_widget_set_margins(box, 14, 14, 14, 14);

                var tv = GtkUi.TextView(monospace: true, editable: false, wrap: false);
                LinuxNative.tl_gtk_textview_set_text(tv, json);
                LinuxNative.tl_gtk_box_append(box, GtkUi.Scrolled(tv));

                var btns = GtkUi.Box(vertical: false, spacing: 8);
                var sp = GtkUi.Box(false);
                LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
                LinuxNative.tl_gtk_box_append(btns, sp);
                LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Copier", () => LinuxNative.tl_gtk_clipboard_set_text(json)));
                LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Fermer", () => { LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; }, cssClass: "tl-btn-primary"));
                LinuxNative.tl_gtk_box_append(box, btns);

                LinuxNative.tl_gtk_window_set_child(dlg, box);
                LinuxNative.tl_gtk_window_present(dlg);
            });
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, title, ex.Message);
        }
    }

    private async Task RunRpcActionAsync<T>(Func<Task<T>> action)
    {
        try
        {
            await action();
            await RefreshAsync();
        }
        catch (Exception ex)
        {
            GtkUi.Dispatch(() => GtkDialogs.ShowInfo(parentWindow, "SoftwareFactory", ex.Message));
        }
    }

    private IReadOnlyList<SFProjectSummary> FilteredProjects() =>
        string.IsNullOrEmpty(selectedProjectName)
            ? snapshot.Projects
            : snapshot.Projects.Where(p => string.Equals(p.Name, selectedProjectName, StringComparison.OrdinalIgnoreCase)).ToArray();

    private IReadOnlyList<SFJobSummary> FilteredJobs() =>
        string.IsNullOrEmpty(selectedProjectName)
            ? snapshot.Jobs
            : snapshot.Jobs.Where(j => string.Equals(j.Project, selectedProjectName, StringComparison.OrdinalIgnoreCase)).ToArray();

    private IReadOnlyList<SFMergeQueueEntry> FilteredMergeQueue() =>
        string.IsNullOrEmpty(selectedProjectName)
            ? snapshot.MergeQueue
            : snapshot.MergeQueue.Where(q => string.Equals(q.Project, selectedProjectName, StringComparison.OrdinalIgnoreCase)).ToArray();

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        GtkUi.StopTimer(ref pollTimerId);
    }
}
