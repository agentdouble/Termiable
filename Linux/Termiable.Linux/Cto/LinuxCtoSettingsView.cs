using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Cto;

/// <summary>
/// CTO technical settings panel (used both inside CTO Settings dialog and inside Main Settings → CTO):
/// Orchestrator agent/model/effort, Workers fixed/auto/dynamic 4-level grid (Simple/Standard/Complexe/Maximal),
/// Kanban mode, and Screen access (Off/ViewOnly/Control) + Computer Use fast model strategy.
/// Mirrors <c>Windows/Mimpli.Windows/Cto/CtoSettingsView.cs</c> and <c>CTOSettingsPopover.swift</c>.
/// </summary>
internal sealed class LinuxCtoSettingsView
{
    private const string FastScreen = "auto";
    private const string SameScreen = "same";

    private readonly CtoState cto;
    private readonly CtoAgentCatalog catalog;
    private readonly Action onChanged;

    public nint RootWidget { get; }

    public LinuxCtoSettingsView(CtoState cto, CtoAgentCatalog catalog, Action onChanged)
    {
        this.cto = cto;
        this.catalog = catalog;
        this.onChanged = onChanged;

        RootWidget = GtkUi.Box(vertical: true, spacing: 10);
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 0);
        Refresh();
    }

    public void Refresh()
    {
        LinuxNative.tl_gtk_box_clear(RootWidget);
        BuildOrchestratorSection();
        LinuxNative.tl_gtk_box_append(RootWidget, GtkUi.Divider());
        BuildWorkersSection();
        LinuxNative.tl_gtk_box_append(RootWidget, GtkUi.Divider());
        LinuxNative.tl_gtk_box_append(RootWidget, GtkUi.Label("KANBAN", cssClass: "tl-section-title"));
        LinuxNative.tl_gtk_box_append(RootWidget, GtkUi.Check("Mode Kanban (Factory Studio)", cto.KanbanMode, enabled =>
            Commit(() => cto.SetKanbanMode(enabled))));
        LinuxNative.tl_gtk_box_append(RootWidget, GtkUi.Divider());
        BuildScreenSection();
    }

    private void Commit(Action change)
    {
        change();
        onChanged();
        Refresh();
    }

    /// <summary>Applies the picked model, asking for its identifier first when the pick is the custom one.</summary>
    private async void PickModel(string? value, Action<string?> apply)
    {
        if (value != ClaudeModelCatalog.CustomModelValue)
        {
            Commit(() => apply(value));
            return;
        }
        var typed = ClaudeModelCatalog.Identifier(await GtkDialogs.PromptTextAsync(0, "Autre modèle", "Identifiant du modèle"));
        // The dialog answers off the GTK thread.
        GtkUi.Dispatch(() =>
        {
            if (typed is null) Refresh();
            else Commit(() => apply(typed));
        });
    }

    private void BuildOrchestratorSection()
    {
        LinuxNative.tl_gtk_box_append(RootWidget, GtkUi.Label("ORCHESTRATEUR", cssClass: "tl-section-title"));

        var snaps = catalog.Snapshots;
        var agent = cto.AgentKind;
        var snapshot = snaps.GetValueOrDefault(agent);
        var usable = CtoAgentChoices.Validate(agent, cto.GetModelOverride(agent), cto.GetEffortOverride(agent), snaps);

        var selectableAgents = CtoAgentChoices.Selectable(snaps, agent);
        var agentLabels = selectableAgents.Select(a => CtoAgentChoices.Title(a, snaps)).ToArray();
        var agentIdx = Math.Max(0, selectableAgents.ToList().IndexOf(agent));
        var agentDrop = GtkUi.DropDown(agentLabels, agentIdx, idx =>
        {
            if (idx >= 0 && idx < selectableAgents.Count)
                Commit(() => cto.AgentKind = selectableAgents[idx]);
        });
        AppendLabeledRow("Agent", agentDrop);

        var (modelLabels, modelValues, modelIdx) = BuildModelChoices(snapshot, usable.Model);
        var modelDrop = GtkUi.DropDown(modelLabels, modelIdx, idx =>
        {
            if (idx >= 0 && idx < modelValues.Count)
                PickModel(modelValues[idx], model => cto.ChooseModel(cto.AgentKind, model, snapshot));
        });
        AppendLabeledRow("Modèle", modelDrop);

        var efforts = CtoAgentChoices.Efforts(agent, usable.Model, snapshot);
        if (efforts.Count > 1)
        {
            var (effortLabels, effortValues, effortIdx) = BuildEffortChoices(efforts, usable.Effort);
            var effortDrop = GtkUi.DropDown(effortLabels, effortIdx, idx =>
            {
                if (idx >= 0 && idx < effortValues.Count)
                    Commit(() => cto.SetEffortOverride(cto.AgentKind, effortValues[idx]));
            });
            AppendLabeledRow("Effort", effortDrop);
        }

        var currentCompact = CtoContextCompaction.NormalizedThreshold(cto.AutoCompactThresholdTokens);
        var compactValues = CtoContextCompaction.PresetThresholds.ToList();
        if (!compactValues.Contains(currentCompact))
        {
            compactValues.Add(currentCompact);
            compactValues.Sort();
        }
        var compactLabels = compactValues.Select(CtoContextCompaction.ThresholdLabel).ToArray();
        var compactIdx = Math.Max(0, compactValues.IndexOf(currentCompact));
        var compactDrop = GtkUi.DropDown(compactLabels, compactIdx, idx =>
        {
            if (idx >= 0 && idx < compactValues.Count)
                Commit(() => cto.AutoCompactThresholdTokens = compactValues[idx]);
        });
        AppendLabeledRow("Compaction auto", compactDrop);

        var notice = (!CtoAgentChoices.IsAvailable(agent, snaps) ? $"{agent.DisplayTitle()} n’est pas installé ou pas connecté." : null)
            ?? usable.Notice;
        if (!string.IsNullOrWhiteSpace(notice))
            LinuxNative.tl_gtk_box_append(RootWidget, GtkUi.Label(notice, cssClass: "tl-attention tl-small", wrap: true));
    }

    private void BuildWorkersSection()
    {
        var workers = cto.WorkerSettings;
        var snaps = catalog.Snapshots;

        LinuxNative.tl_gtk_box_append(RootWidget, GtkUi.Label("AGENTS WORKERS", cssClass: "tl-section-title"));

        var dynamicCheck = GtkUi.Check("Mode dynamique (grille par complexité)", workers.IsDynamic, enabled =>
            Commit(() => workers.SetDynamic(enabled)));
        LinuxNative.tl_gtk_box_append(RootWidget, dynamicCheck);

        if (!workers.IsDynamic)
        {
            var selectable = CtoAgentChoices.Selectable(snaps, workers.Agent);
            var labels = new List<string> { "Au choix de CTO" };
            var values = new List<ChatableAgentKind?> { null };
            foreach (var a in selectable)
            {
                labels.Add(CtoAgentChoices.Title(a, snaps));
                values.Add(a);
            }
            var selectedIdx = Math.Max(0, values.FindIndex(v => v == workers.Agent));
            var workerAgentDrop = GtkUi.DropDown(labels, selectedIdx, idx =>
            {
                if (idx >= 0 && idx < values.Count)
                    Commit(() => workers.Agent = values[idx]);
            });
            AppendLabeledRow("Agent", workerAgentDrop);

            if (workers.Agent is { } fixedAgent)
            {
                var snap = snaps.GetValueOrDefault(fixedAgent);
                var usable = CtoAgentChoices.Validate(fixedAgent, workers.GetModel(fixedAgent), workers.GetEffort(fixedAgent), snaps);
                var (mLabels, mValues, mIdx) = BuildModelChoices(snap, usable.Model);
                var mDrop = GtkUi.DropDown(mLabels, mIdx, idx =>
                {
                    if (idx >= 0 && idx < mValues.Count)
                        PickModel(mValues[idx], model => workers.ChooseModel(fixedAgent, model, snap));
                });
                AppendLabeledRow("Modèle", mDrop);

                var efforts = CtoAgentChoices.Efforts(fixedAgent, usable.Model, snap);
                if (efforts.Count > 1)
                {
                    var (eLabels, eValues, eIdx) = BuildEffortChoices(efforts, usable.Effort);
                    var eDrop = GtkUi.DropDown(eLabels, eIdx, idx =>
                    {
                        if (idx >= 0 && idx < eValues.Count)
                            Commit(() => workers.SetEffort(fixedAgent, eValues[idx]));
                    });
                    AppendLabeledRow("Effort", eDrop);
                }

                var notice = (!CtoAgentChoices.IsAvailable(fixedAgent, snaps) ? $"{fixedAgent.DisplayTitle()} n’est pas installé ou pas connecté." : null)
                    ?? usable.Notice;
                if (!string.IsNullOrWhiteSpace(notice))
                    LinuxNative.tl_gtk_box_append(RootWidget, GtkUi.Label(notice, cssClass: "tl-attention tl-small", wrap: true));
            }
        }
        else
        {
            var profiles = workers.ResolveProfiles(cto.AgentKind, snaps);
            foreach (var profile in profiles)
            {
                var captured = profile;
                var snap = snaps.GetValueOrDefault(profile.Agent);
                var row = GtkUi.Box(vertical: false, spacing: 6);

                var levelLbl = GtkUi.Label(profile.Complexity.ToTitle(), cssClass: "tl-small tl-muted");
                LinuxNative.tl_gtk_widget_set_size_request(levelLbl, 84, -1);
                LinuxNative.tl_gtk_box_append(row, levelLbl);

                var agents = CtoAgentChoices.Selectable(snaps, profile.Agent);
                var aLabels = agents.Select(static a => a.DisplayTitle()).ToArray();
                var aIdx = Math.Max(0, agents.ToList().IndexOf(profile.Agent));
                var aDrop = GtkUi.DropDown(aLabels, aIdx, idx =>
                {
                    if (idx < 0 || idx >= agents.Count) return;
                    var chosenAgent = agents[idx];
                    var defProfile = CtoWorkerSettings.DefaultProfile(chosenAgent, captured.Complexity, snaps);
                    var pref = CtoWorkerSettings.Preferred(chosenAgent, captured.Complexity);
                    Commit(() => workers.SetProfile(
                        captured.Complexity, chosenAgent, defProfile.Model ?? pref.Model, defProfile.Effort ?? pref.Effort, cto.AgentKind, snaps));
                });
                LinuxNative.tl_gtk_box_append(row, aDrop);

                var (mLabels, mValues, mIdx) = BuildModelChoices(snap, profile.Model);
                var mDrop = GtkUi.DropDown(mLabels, mIdx, idx =>
                {
                    if (idx >= 0 && idx < mValues.Count)
                        PickModel(mValues[idx], model => workers.SetProfile(captured.Complexity, captured.Agent, model, captured.Effort, cto.AgentKind, snaps));
                });
                LinuxNative.tl_gtk_widget_set_expand(mDrop, 1, 0);
                LinuxNative.tl_gtk_box_append(row, mDrop);

                var efforts = CtoAgentChoices.Efforts(profile.Agent, profile.Model, snap);
                if (efforts.Count > 1)
                {
                    var (eLabels, eValues, eIdx) = BuildEffortChoices(efforts, profile.Effort);
                    var eDrop = GtkUi.DropDown(eLabels, eIdx, idx =>
                    {
                        if (idx >= 0 && idx < eValues.Count)
                            Commit(() => workers.SetProfile(captured.Complexity, captured.Agent, captured.Model, eValues[idx], cto.AgentKind, snaps));
                    });
                    LinuxNative.tl_gtk_box_append(row, eDrop);
                }

                LinuxNative.tl_gtk_box_append(RootWidget, row);
                if (!string.IsNullOrWhiteSpace(profile.Notice))
                    LinuxNative.tl_gtk_box_append(RootWidget, GtkUi.Label(profile.Notice, cssClass: "tl-attention tl-small", wrap: true));
            }

            if (workers.HasCustomGrid)
            {
                var resetRow = GtkUi.Box(vertical: false, spacing: 6);
                var sp = GtkUi.Box(false);
                LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
                LinuxNative.tl_gtk_box_append(resetRow, sp);
                LinuxNative.tl_gtk_box_append(resetRow, GtkUi.Button("Rétablir par défaut",
                    () => Commit(() => workers.ResetGrid(cto.AgentKind)), cssClass: "tl-btn-flat tl-small"));
                LinuxNative.tl_gtk_box_append(RootWidget, resetRow);
            }
        }
    }

    private void BuildScreenSection()
    {
        LinuxNative.tl_gtk_box_append(RootWidget, GtkUi.Label("ACCÈS ÉCRAN", cssClass: "tl-section-title"));

        var segRow = GtkUi.Box(vertical: false, spacing: 6);
        foreach (var (label, mode) in new[]
        {
            ("Désactivé", CtoScreenAccessMode.Off),
            ("Voir", CtoScreenAccessMode.ViewOnly),
            ("Contrôler", CtoScreenAccessMode.Control)
        })
        {
            var captured = mode;
            var active = cto.ScreenAccessMode == mode;
            LinuxNative.tl_gtk_box_append(segRow, GtkUi.Button(label,
                () => Commit(() => cto.ScreenAccessMode = captured),
                cssClass: active ? "tl-btn-selected" : ""));
        }
        AppendLabeledRow("Accès", segRow);

        if (cto.ScreenAccessMode != CtoScreenAccessMode.Off)
        {
            var cu = cto.ComputerUseSettings;
            var snaps = catalog.Snapshots;
            var customAgent = cu.Strategy == CtoComputerUseStrategy.Custom ? cu.Agent : null;

            var labels = new List<string> { "Auto (rapide)", "Même que CTO" };
            var values = new List<string> { FastScreen, SameScreen };
            foreach (var a in CtoAgentChoices.Selectable(snaps, customAgent))
            {
                labels.Add(CtoAgentChoices.Title(a, snaps));
                values.Add(a.ToWireName());
            }

            var currentKey = cu.Strategy switch
            {
                CtoComputerUseStrategy.SameAsCto => SameScreen,
                CtoComputerUseStrategy.Custom when cu.Agent is { } chosen => chosen.ToWireName(),
                _ => FastScreen
            };
            var selectedIdx = Math.Max(0, values.FindIndex(v => v == currentKey));
            var cuAgentDrop = GtkUi.DropDown(labels, selectedIdx, idx =>
            {
                if (idx < 0 || idx >= values.Count) return;
                Commit(() =>
                {
                    (cu.Strategy, cu.Agent) = values[idx] switch
                    {
                        FastScreen => (CtoComputerUseStrategy.FastDefault, null),
                        SameScreen => (CtoComputerUseStrategy.SameAsCto, null),
                        var raw => (CtoComputerUseStrategy.Custom, (ChatableAgentKind?)ChatableAgentExtensions.ParseAgent(raw))
                    };
                });
            });
            AppendLabeledRow("Agent écran", cuAgentDrop);

            if (customAgent is { } agent)
            {
                var snap = snaps.GetValueOrDefault(agent);
                var (mLabels, mValues, mIdx) = BuildModelChoices(snap, cu.GetModel(agent), defaultLabel: "Rapide par défaut");
                var mDrop = GtkUi.DropDown(mLabels, mIdx, idx =>
                {
                    if (idx >= 0 && idx < mValues.Count)
                        PickModel(mValues[idx], model => cu.SetModel(agent, model, snap));
                });
                AppendLabeledRow("Modèle écran", mDrop);

                var effectiveModel = cu.EffectiveModel(agent, snap);
                var efforts = CtoAgentChoices.Efforts(agent, effectiveModel, snap);
                if (efforts.Count > 1)
                {
                    var (eLabels, eValues, eIdx) = BuildEffortChoices(efforts, cu.GetEffort(agent), defaultLabel: "Rapide par défaut");
                    var eDrop = GtkUi.DropDown(eLabels, eIdx, idx =>
                    {
                        if (idx >= 0 && idx < eValues.Count)
                            Commit(() => cu.SetEffort(agent, eValues[idx]));
                    });
                    AppendLabeledRow("Effort écran", eDrop);
                }
            }

            var status = CtoPeekabooBridge.Inspect();
            if (!status.IsInstalled)
                LinuxNative.tl_gtk_box_append(RootWidget, GtkUi.Label(status.DiagnosticMessage(cto.ScreenAccessMode) ?? "peekaboo introuvable sur PATH.", cssClass: "tl-attention tl-small", wrap: true));
        }
    }

    private void AppendLabeledRow(string label, nint control)
    {
        var row = GtkUi.Box(vertical: false, spacing: 8);
        var lbl = GtkUi.Label(label, cssClass: "tl-small tl-muted");
        LinuxNative.tl_gtk_widget_set_size_request(lbl, 112, -1);
        LinuxNative.tl_gtk_widget_set_expand(control, 1, 0);
        LinuxNative.tl_gtk_box_append(row, lbl);
        LinuxNative.tl_gtk_box_append(row, control);
        LinuxNative.tl_gtk_box_append(RootWidget, row);
    }

    private static (List<string> Labels, List<string?> Values, int SelectedIndex) BuildModelChoices(
        ChatableAgentConfigSnapshot? snapshot,
        string? currentModel,
        string defaultLabel = "Par défaut")
    {
        var labels = new List<string>
        {
            string.IsNullOrWhiteSpace(snapshot?.ConfiguredModel)
                ? defaultLabel
                : $"{defaultLabel} ({snapshot.ConfiguredModel})"
        };
        var values = new List<string?> { null };

        if (snapshot is not null)
        {
            foreach (var opt in snapshot.AvailableModels)
            {
                labels.Add(opt.Label);
                values.Add(opt.Id);
            }
        }

        var selectedIdx = 0;
        if (!string.IsNullOrWhiteSpace(currentModel))
        {
            selectedIdx = values.FindIndex(v => string.Equals(v, currentModel, StringComparison.OrdinalIgnoreCase));
            if (selectedIdx < 0)
            {
                labels.Insert(1, currentModel);
                values.Insert(1, currentModel);
                selectedIdx = 1;
            }
        }
        // Only Claude runs models it does not list: the other agents' lists are read from their CLI.
        if (snapshot?.Agent == ChatableAgentKind.Claude)
        {
            labels.Add(ClaudeModelCatalog.CustomModelTitle);
            values.Add(ClaudeModelCatalog.CustomModelValue);
        }
        return (labels, values, selectedIdx);
    }

    private static (List<string> Labels, List<string?> Values, int SelectedIndex) BuildEffortChoices(
        IReadOnlyList<string> efforts,
        string? currentEffort,
        string defaultLabel = "Par défaut")
    {
        var labels = new List<string> { defaultLabel };
        var values = new List<string?> { null };
        foreach (var e in efforts)
        {
            labels.Add(ChatableAgentConfig.FormatEffortLabel(e));
            values.Add(e);
        }
        var selectedIdx = string.IsNullOrWhiteSpace(currentEffort)
            ? 0
            : Math.Max(0, values.FindIndex(v => string.Equals(v, currentEffort, StringComparison.OrdinalIgnoreCase)));
        return (labels, values, selectedIdx);
    }

    public static void ShowModalDialog(
        nint parentWindow,
        CtoState cto,
        CtoAgentCatalog catalog,
        Action onChanged,
        Action? onClosed = null)
    {
        nint dlg = 0;
        void Close()
        {
            if (dlg != 0)
            {
                LinuxNative.tl_gtk_window_destroy(dlg);
                dlg = 0;
                onClosed?.Invoke();
            }
        }

        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ => { Close(); return 1; });
        dlg = LinuxNative.tl_gtk_dialog_new(parentWindow, "Réglages CTO", 540, 520, 1, onClose, 0);

        var root = GtkUi.Box(vertical: true, spacing: 10, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(root, 16, 16, 16, 16);

        var settingsView = new LinuxCtoSettingsView(cto, catalog, onChanged);
        Action catalogCb = () => GtkUi.Dispatch(() => { if (dlg != 0) settingsView.Refresh(); });
        catalog.Changed += catalogCb;
        onClosed += () => catalog.Changed -= catalogCb;

        LinuxNative.tl_gtk_box_append(root, GtkUi.Scrolled(settingsView.RootWidget));

        var footer = GtkUi.Box(vertical: false, spacing: 8);
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(footer, sp);
        LinuxNative.tl_gtk_box_append(footer, GtkUi.Button("Fermer", Close, cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(root, footer);

        LinuxNative.tl_gtk_window_set_child(dlg, root);
        LinuxNative.tl_gtk_window_present(dlg);
    }
}
