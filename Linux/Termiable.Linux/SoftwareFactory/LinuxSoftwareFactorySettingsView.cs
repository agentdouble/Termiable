using System.Globalization;
using Termiable.Core.Kanban;
using Termiable.Core.SoftwareFactory;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.SoftwareFactory;

/// <summary>
/// SoftwareFactory configuration view shared between Sub-tab 5 (Réglages) of SoftwareFactory Hub
/// and Tab 5 (SoftwareFactory) of Termiable Settings:
/// - 7 AI Roles × 4 Providers (codex, claude, agy, agy2) × Model &amp; Effort
/// - 4 Parallel Allocation Counters
/// - Per-project Ideator policy &amp; Run Now
/// </summary>
internal sealed class LinuxSoftwareFactorySettingsView
{
    private readonly SoftwareFactorySettingsStore store;
    private readonly nint parentWindow;
    private readonly nint headerStatusLabel;
    private readonly nint rolesContainer;
    private readonly nint allocationContainer;
    private readonly nint ideatorContainer;

    private SFSettingsSnapshot? snapshot;
    private IReadOnlyDictionary<SFProviderId, IReadOnlyList<SFModelOption>> modelsByProvider =
        new Dictionary<SFProviderId, IReadOnlyList<SFModelOption>>();
    private bool loadingModels;

    public nint RootWidget { get; }

    public LinuxSoftwareFactorySettingsView(
        nint parentWindow,
        KanbanMachineTarget? initialTarget = null)
    {
        this.parentWindow = parentWindow;
        store = new SoftwareFactorySettingsStore(target: initialTarget ?? KanbanMachineTarget.Local);

        var inner = GtkUi.Box(vertical: true, spacing: 14);
        LinuxNative.tl_gtk_widget_set_margins(inner, 14, 18, 16, 16);

        var topRow = GtkUi.Box(vertical: false, spacing: 8);
        headerStatusLabel = GtkUi.Label("SoftwareFactory · Chargement…", cssClass: "tl-muted tl-small", ellipsize: true);
        LinuxNative.tl_gtk_widget_set_expand(headerStatusLabel, 1, 0);
        LinuxNative.tl_gtk_box_append(topRow, headerStatusLabel);
        LinuxNative.tl_gtk_box_append(topRow, GtkUi.Button("🔍 Découvrir les modèles", () => _ = DiscoverModelsAsync(), cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(topRow, GtkUi.Button("↻ Rafraîchir", () => _ = ReloadAsync(), cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(inner, topRow);

        LinuxNative.tl_gtk_box_append(inner, GtkUi.Label("RÔLES IA (7 RÔLES × 4 FOURNISSEURS)", cssClass: "tl-section-title"));
        rolesContainer = GtkUi.Box(vertical: true, spacing: 8);
        LinuxNative.tl_gtk_box_append(inner, rolesContainer);

        LinuxNative.tl_gtk_box_append(inner, GtkUi.Label("ALLOCATION & PARALLÉLISME", cssClass: "tl-section-title"));
        allocationContainer = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-card");
        LinuxNative.tl_gtk_box_append(inner, allocationContainer);

        LinuxNative.tl_gtk_box_append(inner, GtkUi.Label("GÉNÉRATEUR D’IDÉES PAR PROJET", cssClass: "tl-section-title"));
        ideatorContainer = GtkUi.Box(vertical: true, spacing: 8);
        LinuxNative.tl_gtk_box_append(inner, ideatorContainer);

        RootWidget = GtkUi.Scrolled(inner);
    }

    public void SetTarget(KanbanMachineTarget target)
    {
        store.Target = target;
        _ = ReloadAsync();
    }

    public async Task ReloadAsync()
    {
        try
        {
            var snap = await store.LoadSnapshotAsync();
            GtkUi.Dispatch(() =>
            {
                snapshot = snap;
                Render();
            });
        }
        catch (Exception ex)
        {
            GtkUi.Dispatch(() =>
            {
                LinuxNative.tl_gtk_label_set_text(headerStatusLabel, $"Erreur SoftwareFactory ({store.Target.DisplayName}) : {ex.Message}");
            });
        }
    }

    private async Task DiscoverModelsAsync()
    {
        if (loadingModels) return;
        loadingModels = true;
        LinuxNative.tl_gtk_label_set_text(headerStatusLabel, "Découverte des modèles disponibles via `sf settings --list-models all`…");
        try
        {
            var discovered = await store.FetchAvailableModelsAsync();
            GtkUi.Dispatch(() =>
            {
                modelsByProvider = discovered;
                loadingModels = false;
                Render();
            });
        }
        catch (Exception ex)
        {
            GtkUi.Dispatch(() =>
            {
                loadingModels = false;
                LinuxNative.tl_gtk_label_set_text(headerStatusLabel, $"Découverte modèles indisponible : {ex.Message}");
            });
        }
    }

    private void Render()
    {
        if (snapshot is not { } snap) return;

        var statusText = snap.SfAvailable
            ? $"✓ sf actif sur {store.Target.DisplayName} ({snap.SfBinaryPath}) · Base: {snap.SfHomePath}"
            : $"⚠ Binaire `sf` introuvable sur {store.Target.DisplayName} (attendu dans ~/.local/bin/sf)";
        LinuxNative.tl_gtk_label_set_text(headerStatusLabel, statusText);

        RenderRoles(snap);
        RenderAllocation(snap.Allocation, snap.SfAvailable);
        RenderIdeatorProjects(snap.Projects, snap.SfAvailable);
    }

    private void RenderRoles(SFSettingsSnapshot snap)
    {
        LinuxNative.tl_gtk_box_clear(rolesContainer);
        var providers = SFProviderIdExtensions.AllProviders;

        foreach (var role in SFRoleIdExtensions.AllRoles)
        {
            var currentCfg = snap.Roles.TryGetValue(role, out var cfg)
                ? cfg
                : new SFRoleConfig(SFProviderId.Codex, "high", null);

            var card = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card");
            var roleLbl = GtkUi.Label(role.Label(), cssClass: "tl-bold");
            LinuxNative.tl_gtk_widget_set_size_request(roleLbl, 150, -1);
            LinuxNative.tl_gtk_box_append(card, roleLbl);

            var selectedProvider = currentCfg.Provider;
            var selectedEffort = currentCfg.Effort;
            var selectedModel = currentCfg.Model ?? "";

            var provIdx = Math.Max(0, providers.ToList().IndexOf(selectedProvider));
            nint effortDd = 0;
            nint modelDd = 0;
            var modelEntry = GtkUi.Entry(selectedModel, "Modèle par défaut (vide = auto)");
            LinuxNative.tl_gtk_widget_set_expand(modelEntry, 1, 0);
            var suppressRow = false;

            List<SFModelOption> CurrentModelOptions() =>
                modelsByProvider.TryGetValue(selectedProvider, out var list) ? [.. list] : [];

            void PopulateDependentControls()
            {
                suppressRow = true;
                try
                {
                    var efforts = selectedProvider.SupportedEfforts();
                    var effIdx = Math.Max(0, efforts.ToList().IndexOf(SoftwareFactorySettingsStore.NormalizeEffort(selectedEffort, selectedProvider)));
                    selectedEffort = efforts[effIdx];
                    GtkUi.SetDropDownItems(effortDd, efforts.ToArray(), effIdx);

                    var opts = CurrentModelOptions();
                    if (opts.Count > 0)
                    {
                        var labels = new List<string> { "Modèle par défaut" };
                        labels.AddRange(opts.Select(o => o.Label));
                        var mIdx = string.IsNullOrEmpty(selectedModel)
                            ? 0
                            : Math.Max(0, opts.FindIndex(o => o.Id == selectedModel) + 1);
                        GtkUi.SetDropDownItems(modelDd, labels, mIdx);
                        LinuxNative.tl_gtk_widget_set_visible(modelDd, 1);
                        LinuxNative.tl_gtk_widget_set_visible(modelEntry, 0);
                    }
                    else
                    {
                        LinuxNative.tl_gtk_widget_set_visible(modelDd, 0);
                        LinuxNative.tl_gtk_widget_set_visible(modelEntry, 1);
                    }
                }
                finally
                {
                    suppressRow = false;
                }
            }

            var provDd = GtkUi.DropDown(providers.Select(p => p.ShortLabel()).ToArray(), provIdx, idx =>
            {
                if (suppressRow || idx < 0 || idx >= providers.Count) return;
                selectedProvider = providers[idx];
                selectedModel = "";
                LinuxNative.tl_gtk_entry_set_text(modelEntry, "");
                PopulateDependentControls();
            });

            effortDd = GtkUi.DropDown(selectedProvider.SupportedEfforts().ToArray(), 0, idx =>
            {
                if (suppressRow) return;
                var efforts = selectedProvider.SupportedEfforts();
                if (idx >= 0 && idx < efforts.Count)
                    selectedEffort = efforts[idx];
            });

            modelDd = GtkUi.DropDown(["Modèle par défaut"], 0, idx =>
            {
                if (suppressRow) return;
                var opts = CurrentModelOptions();
                selectedModel = idx > 0 && idx - 1 < opts.Count ? opts[idx - 1].Id : "";
                LinuxNative.tl_gtk_entry_set_text(modelEntry, selectedModel);
            });
            LinuxNative.tl_gtk_widget_set_expand(modelDd, 1, 0);

            PopulateDependentControls();

            var capturedRole = role;
            var saveBtn = GtkUi.Button("Enregistrer", () =>
            {
                var finalModel = CurrentModelOptions().Count > 0 ? selectedModel : GtkUi.GetEntryText(modelEntry).Trim();
                var nextConfig = new SFRoleConfig(selectedProvider, selectedEffort, string.IsNullOrWhiteSpace(finalModel) ? null : finalModel);
                _ = SaveRoleInteractiveAsync(capturedRole, nextConfig);
            }, cssClass: "tl-btn-flat");
            LinuxNative.tl_gtk_widget_set_sensitive(saveBtn, snap.SfAvailable ? 1 : 0);

            LinuxNative.tl_gtk_box_append(card, provDd);
            LinuxNative.tl_gtk_box_append(card, modelDd);
            LinuxNative.tl_gtk_box_append(card, modelEntry);
            LinuxNative.tl_gtk_box_append(card, effortDd);
            LinuxNative.tl_gtk_box_append(card, saveBtn);
            LinuxNative.tl_gtk_box_append(rolesContainer, card);
        }
    }

    private async Task SaveRoleInteractiveAsync(SFRoleId role, SFRoleConfig config)
    {
        try
        {
            await store.SaveRoleAsync(role, config);
            await ReloadAsync();
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Erreur SoftwareFactory", ex.Message);
        }
    }

    private void RenderAllocation(SFAllocation alloc, bool sfAvailable)
    {
        LinuxNative.tl_gtk_box_clear(allocationContainer);

        var tasksVal = alloc.Tasks;
        var perProjVal = alloc.TasksPerProject;
        var workersVal = alloc.Workers;
        var unblockVal = alloc.Unblockers;

        LinuxNative.tl_gtk_box_append(allocationContainer,
            BuildStepperRow($"Tâches parallèles globales ({alloc.TasksRunning} en cours)", tasksVal, 1, 20, v => tasksVal = v));
        LinuxNative.tl_gtk_box_append(allocationContainer,
            BuildStepperRow("Limite par projet (0 = sans limite)", perProjVal, 0, 20, v => perProjVal = v));
        LinuxNative.tl_gtk_box_append(allocationContainer,
            BuildStepperRow("Builders parallèles par tâche", workersVal, 1, 12, v => workersVal = v));
        LinuxNative.tl_gtk_box_append(allocationContainer,
            BuildStepperRow($"Débloqueurs parallèles ({alloc.UnblockersRunning} en cours)", unblockVal, 1, 6, v => unblockVal = v));

        var btnRow = GtkUi.Box(vertical: false, spacing: 8);
        var spacer = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(spacer, 1, 0);
        LinuxNative.tl_gtk_box_append(btnRow, spacer);

        var saveAllocBtn = GtkUi.Button("Appliquer l’allocation", () =>
        {
            var next = new SFAllocation(tasksVal, perProjVal, workersVal, unblockVal, alloc.TasksRunning, alloc.UnblockersRunning);
            _ = Task.Run(async () =>
            {
                try
                {
                    await store.SaveAllocationAsync(next);
                    await ReloadAsync();
                }
                catch (Exception ex)
                {
                    GtkUi.Dispatch(() => GtkDialogs.ShowInfo(parentWindow, "Erreur Allocation", ex.Message));
                }
            });
        }, cssClass: "tl-btn-primary");
        LinuxNative.tl_gtk_widget_set_sensitive(saveAllocBtn, sfAvailable ? 1 : 0);
        LinuxNative.tl_gtk_box_append(btnRow, saveAllocBtn);
        LinuxNative.tl_gtk_box_append(allocationContainer, btnRow);
    }

    private static nint BuildStepperRow(string title, int initial, int min, int max, Action<int> onChanged)
    {
        var row = GtkUi.Box(vertical: false, spacing: 8);
        var lbl = GtkUi.Label(title);
        LinuxNative.tl_gtk_widget_set_expand(lbl, 1, 0);

        var val = initial;
        var valLbl = GtkUi.Label(val.ToString(CultureInfo.InvariantCulture), cssClass: "tl-pill tl-mono", xalign: 0.5f);
        LinuxNative.tl_gtk_widget_set_size_request(valLbl, 40, -1);

        var minusBtn = GtkUi.Button("−", () =>
        {
            val = Math.Clamp(val - 1, min, max);
            LinuxNative.tl_gtk_label_set_text(valLbl, val.ToString(CultureInfo.InvariantCulture));
            onChanged(val);
        }, cssClass: "tl-btn-flat");

        var plusBtn = GtkUi.Button("+", () =>
        {
            val = Math.Clamp(val + 1, min, max);
            LinuxNative.tl_gtk_label_set_text(valLbl, val.ToString(CultureInfo.InvariantCulture));
            onChanged(val);
        }, cssClass: "tl-btn-flat");

        LinuxNative.tl_gtk_box_append(row, lbl);
        LinuxNative.tl_gtk_box_append(row, minusBtn);
        LinuxNative.tl_gtk_box_append(row, valLbl);
        LinuxNative.tl_gtk_box_append(row, plusBtn);
        return row;
    }

    private void RenderIdeatorProjects(IReadOnlyList<SFProjectIdeasPolicy> projects, bool sfAvailable)
    {
        LinuxNative.tl_gtk_box_clear(ideatorContainer);
        if (projects.Count == 0)
        {
            LinuxNative.tl_gtk_box_append(ideatorContainer,
                GtkUi.Label("Aucun projet enregistré dans SoftwareFactory sur cette machine.", cssClass: "tl-muted tl-small"));
            return;
        }

        foreach (var proj in projects)
        {
            var card = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-card");
            var top = GtkUi.Box(vertical: false, spacing: 8);

            var enabled = proj.Enabled;
            var maxIdeas = proj.MaxIdeas;

            var chk = GtkUi.Check($"{proj.Project}  ({proj.RepoPath})", enabled, active => enabled = active);
            LinuxNative.tl_gtk_widget_set_expand(chk, 1, 0);
            LinuxNative.tl_gtk_box_append(top, chk);

            var maxLbl = GtkUi.Label($"Max: {maxIdeas}", cssClass: "tl-pill tl-mono");
            LinuxNative.tl_gtk_box_append(top, GtkUi.Button("−", () =>
            {
                maxIdeas = Math.Clamp(maxIdeas - 1, 1, 20);
                LinuxNative.tl_gtk_label_set_text(maxLbl, $"Max: {maxIdeas}");
            }, cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(top, maxLbl);
            LinuxNative.tl_gtk_box_append(top, GtkUi.Button("+", () =>
            {
                maxIdeas = Math.Clamp(maxIdeas + 1, 1, 20);
                LinuxNative.tl_gtk_label_set_text(maxLbl, $"Max: {maxIdeas}");
            }, cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(card, top);

            var guidanceEntry = GtkUi.Entry(proj.Guidance, "Consignes / orientations pour l’agent Idées…");
            LinuxNative.tl_gtk_widget_set_expand(guidanceEntry, 1, 0);

            var actions = GtkUi.Box(vertical: false, spacing: 8);
            LinuxNative.tl_gtk_box_append(actions, guidanceEntry);

            var capturedName = proj.Project;
            var capturedRepo = proj.RepoPath;
            var saveBtn = GtkUi.Button("Enregistrer", () =>
            {
                var updated = new SFProjectIdeasPolicy(capturedName, capturedRepo, enabled, maxIdeas, GtkUi.GetEntryText(guidanceEntry));
                _ = Task.Run(async () =>
                {
                    try
                    {
                        await store.SaveIdeasPolicyAsync(updated);
                        await ReloadAsync();
                    }
                    catch (Exception ex)
                    {
                        GtkUi.Dispatch(() => GtkDialogs.ShowInfo(parentWindow, "Erreur Idées", ex.Message));
                    }
                });
            });
            var runNowBtn = GtkUi.Button("💡 Générer maintenant", () =>
            {
                _ = Task.Run(async () =>
                {
                    try
                    {
                        var summary = await store.RunIdeasNowAsync(capturedName);
                        GtkUi.Dispatch(() => GtkDialogs.ShowInfo(parentWindow, $"Idées · {capturedName}", summary));
                    }
                    catch (Exception ex)
                    {
                        GtkUi.Dispatch(() => GtkDialogs.ShowInfo(parentWindow, "Erreur Génération d’idées", ex.Message));
                    }
                });
            }, cssClass: "tl-btn-primary");

            LinuxNative.tl_gtk_widget_set_sensitive(saveBtn, sfAvailable ? 1 : 0);
            LinuxNative.tl_gtk_widget_set_sensitive(runNowBtn, sfAvailable ? 1 : 0);
            LinuxNative.tl_gtk_box_append(actions, saveBtn);
            LinuxNative.tl_gtk_box_append(actions, runNowBtn);
            LinuxNative.tl_gtk_box_append(card, actions);

            LinuxNative.tl_gtk_box_append(ideatorContainer, card);
        }
    }
}
