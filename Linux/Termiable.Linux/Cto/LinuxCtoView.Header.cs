using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Cto;

internal sealed partial class LinuxCtoView
{
    private nint scopeBtn;
    private nint closedWorkersBtn;
    private nint detailBtn;
    private nint agentBtn;
    private nint kanbanBtn;
    private nint historyBtn;
    private nint settingsBtn;
    private nint moreBtn;

    private nint BuildHeader()
    {
        var bar = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-toolbar");

        scopeBtn = GtkUi.Button("Choisir des projets", ShowScopeMenu, "Projets autorisés pour CTO", "tl-btn-flat tl-small");
        LinuxNative.tl_gtk_box_append(bar, scopeBtn);

        var spacer = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(spacer, 1, 0);
        LinuxNative.tl_gtk_box_append(bar, spacer);

        closedWorkersBtn = GtkUi.Button("✓ 0", ShowClosedWorkersDialog, "Workers terminés", "tl-btn-flat tl-small");
        LinuxNative.tl_gtk_widget_set_visible(closedWorkersBtn, 0);
        detailBtn = GtkUi.Button("Court", ToggleDetailedReplies, "Basculer réponses courtes / détaillées", "tl-btn-flat tl-small");
        agentBtn = GtkUi.Button("AGY", ShowAgentMenu, "Choisir l’agent CTO", "tl-pill tl-bold");
        kanbanBtn = GtkUi.Button("Kanban", ShowCtoSettingsDialog, "Mode Kanban : tickets dans Factory Studio", "tl-btn-selected tl-small");
        LinuxNative.tl_gtk_widget_set_visible(kanbanBtn, 0);
        historyBtn = GtkUi.Button("🕘", ShowHistoryMenu, "Historique des conversations CTO", "tl-btn-flat tl-small");
        settingsBtn = GtkUi.Button("⚙", ShowCtoSettingsDialog, "Réglages CTO (orchestrateur, workers, écran)", "tl-btn-flat tl-small");
        moreBtn = GtkUi.Button("⋯", ShowMoreMenu, "Autres actions CTO", "tl-btn-flat tl-small");

        LinuxNative.tl_gtk_box_append(bar, closedWorkersBtn);
        LinuxNative.tl_gtk_box_append(bar, detailBtn);
        LinuxNative.tl_gtk_box_append(bar, BuildContextGauge());
        LinuxNative.tl_gtk_box_append(bar, agentBtn);
        LinuxNative.tl_gtk_box_append(bar, kanbanBtn);
        LinuxNative.tl_gtk_box_append(bar, historyBtn);
        LinuxNative.tl_gtk_box_append(bar, settingsBtn);
        LinuxNative.tl_gtk_box_append(bar, moreBtn);
        return bar;
    }

    private void RefreshHeaderControls()
    {
        var cto = workspace.Cto;
        var count = CtoProjectControl.CountEnabledTargets(workspace);
        var scopeText = count switch
        {
            0 => "📁 Choisir des projets",
            1 => "📁 1 projet",
            _ => $"📁 {count} projets"
        };
        LinuxNative.tl_gtk_button_set_label(scopeBtn, scopeText);
        LinuxNative.tl_gtk_button_set_label(agentBtn, $"{cto.AgentKind.DisplayTitle()} ▾");
        LinuxNative.tl_gtk_widget_set_visible(kanbanBtn, cto.KanbanMode ? 1 : 0);
        LinuxNative.tl_gtk_button_set_label(detailBtn, cto.DetailedReplies ? "Détaillé" : "Court");
        if (cto.DetailedReplies)
            LinuxNative.tl_gtk_widget_add_css_class(detailBtn, "tl-btn-selected");
        else
            LinuxNative.tl_gtk_widget_remove_css_class(detailBtn, "tl-btn-selected");
        RefreshContextGauge();
    }

    private void ToggleDetailedReplies()
    {
        workspace.Cto.DetailedReplies = !workspace.Cto.DetailedReplies;
        RefreshHeaderControls();
        queueSave();
    }

    private void ShowScopeMenu()
    {
        var items = new List<(string Label, Action? Handler, bool Enabled)>();
        var activeProjects = workspace.Projects.Where(static p => !p.IsArchived).ToArray();
        foreach (var proj in activeProjects)
        {
            var captured = proj;
            var enabled = scope.IsEnabled(proj);
            var machine = proj.Location.Kind == HostKind.Ssh
                ? $" — {CtoProjectControl.MachineLabelFor(workspace, proj.Location)}"
                : "";
            items.Add(($"{(enabled ? "✓ " : "   ")}{proj.Name}{machine}", () => scope.Toggle(captured), true));
        }

        if (workspace.Cto.ExtraTargets.Count > 0)
        {
            if (items.Count > 0) items.Add(("---", null, false));
            foreach (var extra in workspace.Cto.ExtraTargets.ToArray())
            {
                var captured = extra;
                items.Add(($"✓ {extra.EffectiveLabel}", () => scope.RemoveExtraTarget(captured), true));
            }
        }

        if (items.Count > 0) items.Add(("---", null, false));
        items.Add(("Nouveau projet vierge…", () => _ = scope.CreateBlankProjectAsync(), true));
        items.Add(("Ajouter un dossier existant…", () => _ = scope.AddExistingFolderAsync(), true));
        items.Add(("Importer un dossier de projets…", () => _ = scope.ImportProjectsFolderAsync(), true));
        GtkUi.ShowMenu(scopeBtn, items);
    }

    private void ShowAgentMenu()
    {
        RefreshCatalog();
        var current = workspace.Cto.AgentKind;
        var snaps = workerManager.Catalog.Snapshots;
        var items = new List<(string Label, Action? Handler, bool Enabled)>();
        foreach (var agent in CtoAgentChoices.Selectable(snaps, current))
        {
            var captured = agent;
            var prefix = agent == current ? "● " : "   ";
            items.Add(($"{prefix}{CtoAgentChoices.Title(agent, snaps)}", () => ChooseAgent(captured), true));
        }
        GtkUi.ShowMenu(agentBtn, items);
    }

    private void ChooseAgent(ChatableAgentKind agent)
    {
        workspace.Cto.AgentKind = agent;
        RefreshHeaderControls();
        queueSave();
    }

    private void ShowCtoSettingsDialog()
    {
        RefreshCatalog();
        LinuxCtoSettingsView.ShowModalDialog(
            mainWindow.WindowHandle,
            workspace.Cto,
            workerManager.Catalog,
            onChanged: () =>
            {
                RefreshHeaderControls();
                queueSave();
            });
    }

    private void ShowMoreMenu()
    {
        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            ("Faire le point", RequestBriefing, activeTurn is null),
            ("---", null, false),
            ("Nouvelle conversation (/new)", ResetConversation, true),
            ("Historique des conversations (/history)", ShowHistoryMenu, true),
            ("Reprendre dans un terminal (/terminal)", () => RunImmediateCommand(ChatableSlashActionKind.OpenTerminal), true)
        };
        GtkUi.ShowMenu(moreBtn, items);
    }

    private void RefreshCatalog() =>
        _ = workerManager.Catalog.RefreshAsync(workspace.Cto.OrchestratorLocation, workspace.Connections);

    private void OnCatalogChanged() => GtkUi.Dispatch(() =>
    {
        if (!disposed) RefreshHeaderControls();
    });
}
