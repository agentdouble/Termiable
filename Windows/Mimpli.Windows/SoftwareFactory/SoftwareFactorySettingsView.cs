using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Shapes;
using Termiable.Core.Execution;
using Termiable.Core.Kanban;
using Termiable.Core.SoftwareFactory;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.SoftwareFactory;

internal sealed class SoftwareFactorySettingsView
{
    private const string CustomModelSentinel = "__custom_model__";

    private readonly Window owner;
    private readonly WorkspaceState workspace;
    private readonly Func<IReadOnlyList<string>> getWslDistributions;
    private readonly bool showMachinePicker;
    private readonly SoftwareFactorySettingsStore store;

    private readonly ComboBox machineCombo = new() { MinWidth = 150, Margin = new Thickness(0, 0, 8, 0) };
    private readonly TextBlock statusBanner = new() { Margin = new Thickness(0, 0, 0, 8), TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
    private readonly TextBlock infoBanner = new() { Margin = new Thickness(0, 0, 0, 8), TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
    private readonly TextBlock binarySummaryText = new() { FontFamily = Ui.MonoFont, FontSize = 11.5, TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock liveRunningBadge = new() { FontFamily = Ui.MonoFont, FontSize = 11.5, VerticalAlignment = VerticalAlignment.Center };

    private readonly TextBlock tasksValueText = new() { FontFamily = Ui.MonoFont, FontWeight = FontWeights.SemiBold, MinWidth = 28, TextAlignment = TextAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock perProjectValueText = new() { FontFamily = Ui.MonoFont, FontWeight = FontWeights.SemiBold, MinWidth = 28, TextAlignment = TextAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock workersValueText = new() { FontFamily = Ui.MonoFont, FontWeight = FontWeights.SemiBold, MinWidth = 28, TextAlignment = TextAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock unblockersValueText = new() { FontFamily = Ui.MonoFont, FontWeight = FontWeights.SemiBold, MinWidth = 28, TextAlignment = TextAlignment.Center, VerticalAlignment = VerticalAlignment.Center };

    private readonly StackPanel rolesStack = new();
    private readonly StackPanel ideasStack = new();

    private KanbanMachineTarget activeTarget;
    private SFSettingsSnapshot? currentSnapshot;
    private IReadOnlyDictionary<SFProviderId, IReadOnlyList<SFModelOption>> discoveredModels =
        new Dictionary<SFProviderId, IReadOnlyList<SFModelOption>>();
    private string? projectFilter;
    private int editTasks = 2;
    private int editPerProject;
    private int editWorkers = 2;
    private int editUnblockers = 1;
    private bool suppressMachineCombo;
    private int loadVersion;

    internal ScrollViewer View { get; } = new()
    {
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled
    };

    private sealed record MachineChoice(KanbanMachineTarget Target, string Label)
    {
        public override string ToString() => Label;
    }

    private sealed record ProviderChoice(SFProviderId Provider)
    {
        public override string ToString() => Provider.Label();
    }

    private sealed record ModelChoice(string? Id, string Label)
    {
        public override string ToString() => Label;
    }

    internal SoftwareFactorySettingsView(
        Window owner,
        WorkspaceState workspace,
        Func<IReadOnlyList<string>> getWslDistributions,
        KanbanMachineTarget? initialTarget = null,
        bool showMachinePicker = false)
    {
        this.owner = owner;
        this.workspace = workspace;
        this.getWslDistributions = getWslDistributions;
        this.showMachinePicker = showMachinePicker;

        activeTarget = initialTarget ?? KanbanMachineTarget.FromPreferences(workspace.Preferences, workspace.Connections);
        store = new SoftwareFactorySettingsStore(target: activeTarget);

        statusBanner.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
        infoBanner.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAccent);
        binarySummaryText.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
        liveRunningBadge.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);

        BuildLayout();

        View.Loaded += (_, _) =>
        {
            if (showMachinePicker)
                PopulateMachineSelector();
            _ = ReloadAsync();
        };
    }

    internal void SetTarget(KanbanMachineTarget target, string? filterProject = null, bool reload = true)
    {
        activeTarget = target;
        projectFilter = filterProject;
        store.Target = target;
        if (showMachinePicker)
            PopulateMachineSelector();
        if (reload && View.IsLoaded)
            _ = ReloadAsync();
    }

    internal void SetProjectFilter(string? filterProject)
    {
        projectFilter = filterProject;
        if (currentSnapshot is not null)
            RenderIdeasSection(currentSnapshot);
    }

    internal void ApplyTheme()
    {
        if (currentSnapshot is not null)
        {
            RenderRolesSection(currentSnapshot);
            RenderIdeasSection(currentSnapshot);
        }
    }

    private void BuildLayout()
    {
        var outer = new StackPanel
        {
            MaxWidth = 980,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            Margin = new Thickness(18, 14, 18, 24)
        };

        // Environment & Model Discovery card
        var envStack = new StackPanel();
        var envHeader = new DockPanel { Margin = new Thickness(0, 0, 0, 8) };

        var envActions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        if (showMachinePicker)
        {
            machineCombo.SelectionChanged += (_, _) =>
            {
                if (suppressMachineCombo || machineCombo.SelectedItem is not MachineChoice selected)
                    return;
                activeTarget = selected.Target;
                store.Target = activeTarget;
                _ = ReloadAsync();
            };
            envActions.Children.Add(machineCombo);
        }
        var loadModelsBtn = Ui.Button("Charger les modèles", () => _ = DiscoverModelsAsync(), "Interroger sf settings --list-models all");
        var refreshBtn = Ui.FlatButton("⟳ Actualiser", () => _ = ReloadAsync(), "Recharger la configuration SQLite");
        envActions.Children.Add(loadModelsBtn);
        envActions.Children.Add(refreshBtn);
        DockPanel.SetDock(envActions, Dock.Right);
        envHeader.Children.Add(envActions);
        envHeader.Children.Add(Ui.Label("Environnement SoftwareFactory", size: 14, bold: true));
        envStack.Children.Add(envHeader);
        envStack.Children.Add(binarySummaryText);

        outer.Children.Add(statusBanner);
        outer.Children.Add(infoBanner);
        outer.Children.Add(Ui.Card(envStack));

        // 4 Allocation Counters card
        var allocStack = new StackPanel();
        var allocHeader = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };
        var saveAllocBtn = Ui.PrimaryButton("Enregistrer l’allocation", () => _ = SaveAllocationAsync());
        DockPanel.SetDock(saveAllocBtn, Dock.Right);
        allocHeader.Children.Add(saveAllocBtn);

        var allocTitleRow = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        allocTitleRow.Children.Add(Ui.Label("Allocation parallèle", size: 14, bold: true));
        liveRunningBadge.Margin = new Thickness(12, 0, 0, 0);
        allocTitleRow.Children.Add(liveRunningBadge);
        allocHeader.Children.Add(allocTitleRow);
        allocStack.Children.Add(allocHeader);

        var countersGrid = new UniformGrid { Columns = 2 };
        countersGrid.Children.Add(BuildStepperRow("Tâches parallèles", tasksValueText, 1, 20, () => editTasks, v => editTasks = v));
        countersGrid.Children.Add(BuildStepperRow("Max par projet (0 = illimité)", perProjectValueText, 0, 20, () => editPerProject, v => editPerProject = v));
        countersGrid.Children.Add(BuildStepperRow("Builders par tâche", workersValueText, 1, 12, () => editWorkers, v => editWorkers = v));
        countersGrid.Children.Add(BuildStepperRow("Débloqueurs parallèles", unblockersValueText, 1, 6, () => editUnblockers, v => editUnblockers = v));
        allocStack.Children.Add(countersGrid);
        outer.Children.Add(Ui.Card(allocStack));

        // 7 AI Roles × 4 Providers card
        var rolesCardStack = new StackPanel();
        rolesCardStack.Children.Add(Ui.Label("Rôles IA & fournisseurs", size: 14, bold: true));
        rolesStack.Margin = new Thickness(0, 10, 0, 0);
        rolesCardStack.Children.Add(rolesStack);
        outer.Children.Add(Ui.Card(rolesCardStack));

        // Per-project Ideator Policy card
        var ideasCardStack = new StackPanel();
        ideasCardStack.Children.Add(Ui.Label("Idéateur par projet", size: 14, bold: true));
        ideasStack.Margin = new Thickness(0, 10, 0, 0);
        ideasCardStack.Children.Add(ideasStack);
        outer.Children.Add(Ui.Card(ideasCardStack));

        View.Content = outer;
    }

    private Border BuildStepperRow(string label, TextBlock valueLabel, int min, int max, Func<int> getter, Action<int> setter)
    {
        var row = new DockPanel();
        var controls = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var minus = Ui.FlatButton("−", () =>
        {
            var next = Math.Clamp(getter() - 1, min, max);
            setter(next);
            valueLabel.Text = next.ToString(CultureInfo.InvariantCulture);
        });
        minus.MinWidth = 28;
        var plus = Ui.FlatButton("+", () =>
        {
            var next = Math.Clamp(getter() + 1, min, max);
            setter(next);
            valueLabel.Text = next.ToString(CultureInfo.InvariantCulture);
        });
        plus.MinWidth = 28;

        controls.Children.Add(minus);
        controls.Children.Add(valueLabel);
        controls.Children.Add(plus);
        DockPanel.SetDock(controls, Dock.Right);
        row.Children.Add(controls);
        row.Children.Add(Ui.Label(label, size: 12.5));

        var box = new Border
        {
            CornerRadius = new CornerRadius(6),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(10, 6, 10, 6),
            Margin = new Thickness(0, 0, 8, 8),
            Child = row
        };
        box.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        box.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        return box;
    }

    private void PopulateMachineSelector()
    {
        suppressMachineCombo = true;
        machineCombo.Items.Clear();

        var targets = new List<MachineChoice>
        {
            new(KanbanMachineTarget.Local, "Windows")
        };

        var distros = new HashSet<string>(getWslDistributions(), StringComparer.OrdinalIgnoreCase);
        foreach (var p in workspace.Projects.Where(static p => p.Location.Kind == HostKind.Wsl && !string.IsNullOrWhiteSpace(p.Location.Distribution)))
            distros.Add(p.Location.Distribution!);
        foreach (var distro in distros.OrderBy(static d => d, StringComparer.OrdinalIgnoreCase))
            targets.Add(new MachineChoice(KanbanMachineTarget.ForWsl(distro), $"{distro} (WSL)"));

        foreach (var conn in workspace.Connections)
            targets.Add(new MachineChoice(KanbanMachineTarget.ForSsh(conn), conn.Name));

        MachineChoice? selected = null;
        foreach (var item in targets)
        {
            machineCombo.Items.Add(item);
            if (TargetsMatch(item.Target, activeTarget))
                selected = item;
        }
        machineCombo.SelectedItem = selected ?? targets[0];
        suppressMachineCombo = false;
    }

    private static bool TargetsMatch(KanbanMachineTarget a, KanbanMachineTarget b) =>
        a.Kind == b.Kind &&
        a.ConnectionId == b.ConnectionId &&
        string.Equals(a.Distribution, b.Distribution, StringComparison.OrdinalIgnoreCase);

    internal async Task ReloadAsync()
    {
        var version = ++loadVersion;
        ShowError(null);
        try
        {
            var snap = await store.LoadSnapshotAsync(activeTarget);
            if (version != loadVersion)
                return;
            currentSnapshot = snap;
            RenderSnapshot(snap);
        }
        catch (Exception ex)
        {
            if (version == loadVersion)
                ShowError(ex.GetBaseException().Message);
        }
    }

    private async Task DiscoverModelsAsync()
    {
        ShowError(null);
        ShowInfo("Découverte des modèles disponibles…");
        try
        {
            discoveredModels = await store.FetchAvailableModelsAsync(activeTarget);
            var count = discoveredModels.Values.Sum(static list => list.Count);
            ShowInfo($"{count} modèle(s) chargé(s).");
            if (currentSnapshot is not null)
                RenderRolesSection(currentSnapshot);
        }
        catch (Exception ex)
        {
            ShowInfo(null);
            ShowError(ex.GetBaseException().Message);
        }
    }

    private void RenderSnapshot(SFSettingsSnapshot snap)
    {
        var binLabel = snap.SfAvailable
            ? $"sf : {snap.SfBinaryPath}"
            : "sf : introuvable (~/.local/bin/sf)";
        var dbLabel = snap.DatabasePresent ? "factory.sqlite3 présente" : "base SQLite non initialisée";
        binarySummaryText.Text = $"{activeTarget.DisplayName} · {binLabel} · {dbLabel} · {snap.SfHomePath}";

        editTasks = snap.Allocation.Tasks;
        editPerProject = snap.Allocation.TasksPerProject;
        editWorkers = snap.Allocation.Workers;
        editUnblockers = snap.Allocation.Unblockers;

        tasksValueText.Text = editTasks.ToString(CultureInfo.InvariantCulture);
        perProjectValueText.Text = editPerProject.ToString(CultureInfo.InvariantCulture);
        workersValueText.Text = editWorkers.ToString(CultureInfo.InvariantCulture);
        unblockersValueText.Text = editUnblockers.ToString(CultureInfo.InvariantCulture);
        liveRunningBadge.Text = $"En cours : {snap.Allocation.TasksRunning} tâche(s) · {snap.Allocation.UnblockersRunning} débloqueur(s)";

        RenderRolesSection(snap);
        RenderIdeasSection(snap);
    }

    private void RenderRolesSection(SFSettingsSnapshot snap)
    {
        rolesStack.Children.Clear();

        foreach (var role in SFRoleIdExtensions.AllRoles)
        {
            var capturedRole = role;
            var cfg = snap.Roles.TryGetValue(role, out var found)
                ? found
                : new SFRoleConfig(SFProviderId.Codex, "high", null);

            var rowBorder = new Border
            {
                CornerRadius = new CornerRadius(6),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(10, 8, 10, 8),
                Margin = new Thickness(0, 0, 0, 6)
            };
            rowBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
            rowBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

            var grid = new Grid();
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(175) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(180) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star), MinWidth = 170 });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(115) });

            var titleStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            titleStack.Children.Add(Ui.Label(role.Label(), size: 13, bold: true));
            titleStack.Children.Add(Ui.Label(role.ToWireValue(), size: 11, muted: true, mono: true));
            Grid.SetColumn(titleStack, 0);
            grid.Children.Add(titleStack);

            var providerCombo = new ComboBox { Margin = new Thickness(6, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center };
            var modelCombo = new ComboBox { Margin = new Thickness(0, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center };
            var effortCombo = new ComboBox { VerticalAlignment = VerticalAlignment.Center };

            var suppressRow = true;

            foreach (var p in SFProviderIdExtensions.AllProviders)
            {
                var choice = new ProviderChoice(p);
                providerCombo.Items.Add(choice);
                if (p == cfg.Provider)
                    providerCombo.SelectedItem = choice;
            }
            if (providerCombo.SelectedIndex < 0)
                providerCombo.SelectedIndex = 0;

            string? currentModelId = cfg.Model;

            void PopulateModelsAndEfforts(SFProviderId provider, string? activeModel, string activeEffort)
            {
                suppressRow = true;
                modelCombo.Items.Clear();
                var defaultItem = new ModelChoice(null, "Modèle par défaut");
                modelCombo.Items.Add(defaultItem);

                ModelChoice? matchedModel = activeModel is null ? defaultItem : null;
                if (discoveredModels.TryGetValue(provider, out var providerModels))
                {
                    foreach (var opt in providerModels)
                    {
                        var item = new ModelChoice(opt.Id, opt.Label);
                        modelCombo.Items.Add(item);
                        if (!string.IsNullOrWhiteSpace(activeModel) &&
                            string.Equals(opt.Id, activeModel, StringComparison.Ordinal))
                        {
                            matchedModel = item;
                        }
                    }
                }

                if (!string.IsNullOrWhiteSpace(activeModel) && matchedModel is null)
                {
                    matchedModel = new ModelChoice(activeModel, activeModel);
                    modelCombo.Items.Add(matchedModel);
                }

                modelCombo.Items.Add(new ModelChoice(CustomModelSentinel, "Saisir un modèle…"));
                modelCombo.SelectedItem = matchedModel ?? defaultItem;

                effortCombo.Items.Clear();
                var normalizedEffort = SoftwareFactorySettingsStore.NormalizeEffort(activeEffort, provider);
                foreach (var eff in provider.SupportedEfforts())
                {
                    effortCombo.Items.Add(eff);
                    if (string.Equals(eff, normalizedEffort, StringComparison.Ordinal))
                        effortCombo.SelectedItem = eff;
                }
                if (effortCombo.SelectedIndex < 0 && effortCombo.Items.Count > 0)
                    effortCombo.SelectedIndex = 0;

                suppressRow = false;
            }

            PopulateModelsAndEfforts(cfg.Provider, currentModelId, cfg.Effort);

            async Task PersistRowAsync()
            {
                if (providerCombo.SelectedItem is not ProviderChoice provChoice)
                    return;
                var effort = effortCombo.SelectedItem as string ?? "high";
                var nextCfg = new SFRoleConfig(provChoice.Provider, effort, currentModelId);
                ShowError(null);
                try
                {
                    await store.SaveRoleAsync(capturedRole, nextCfg, activeTarget);
                    ShowInfo($"Rôle {capturedRole.Label()} mis à jour ({provChoice.Provider.ShortLabel()} · {effort}).");
                    await ReloadAsync();
                }
                catch (Exception ex)
                {
                    ShowError(ex.GetBaseException().Message);
                }
            }

            providerCombo.SelectionChanged += (_, _) =>
            {
                if (suppressRow || providerCombo.SelectedItem is not ProviderChoice provChoice)
                    return;
                currentModelId = null;
                var curEffort = effortCombo.SelectedItem as string ?? "high";
                PopulateModelsAndEfforts(provChoice.Provider, null, curEffort);
                _ = PersistRowAsync();
            };

            modelCombo.SelectionChanged += (_, _) =>
            {
                if (suppressRow || modelCombo.SelectedItem is not ModelChoice modelChoice)
                    return;
                if (modelChoice.Id == CustomModelSentinel)
                {
                    var entered = Ui.Ask(owner, $"Modèle — {capturedRole.Label()}", "Identifiant du modèle", currentModelId ?? "");
                    var prov = (providerCombo.SelectedItem as ProviderChoice)?.Provider ?? cfg.Provider;
                    if (!string.IsNullOrWhiteSpace(entered))
                    {
                        currentModelId = entered.Trim();
                        PopulateModelsAndEfforts(prov, currentModelId, effortCombo.SelectedItem as string ?? "high");
                        _ = PersistRowAsync();
                    }
                    else
                    {
                        PopulateModelsAndEfforts(prov, currentModelId, effortCombo.SelectedItem as string ?? "high");
                    }
                    return;
                }

                currentModelId = modelChoice.Id;
                _ = PersistRowAsync();
            };

            effortCombo.SelectionChanged += (_, _) =>
            {
                if (suppressRow)
                    return;
                _ = PersistRowAsync();
            };

            Grid.SetColumn(providerCombo, 1);
            Grid.SetColumn(modelCombo, 2);
            Grid.SetColumn(effortCombo, 3);
            grid.Children.Add(providerCombo);
            grid.Children.Add(modelCombo);
            grid.Children.Add(effortCombo);

            rowBorder.Child = grid;
            rolesStack.Children.Add(rowBorder);
        }
    }

    private void RenderIdeasSection(SFSettingsSnapshot snap)
    {
        ideasStack.Children.Clear();

        var policies = string.IsNullOrWhiteSpace(projectFilter)
            ? snap.Projects
            : snap.Projects.Where(p => string.Equals(p.Project, projectFilter, StringComparison.OrdinalIgnoreCase)).ToList();

        if (policies.Count == 0)
        {
            ideasStack.Children.Add(Ui.Label("Aucun projet enregistré dans SoftwareFactory sur cette machine.", muted: true));
            return;
        }

        foreach (var policy in policies)
        {
            var captured = policy;
            var box = new Border
            {
                CornerRadius = new CornerRadius(6),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(12, 10, 12, 10),
                Margin = new Thickness(0, 0, 0, 8)
            };
            box.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
            box.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

            var stack = new StackPanel();
            var topRow = new DockPanel { Margin = new Thickness(0, 0, 0, 8) };

            var enabledCheck = new CheckBox
            {
                Content = "Activer l’idéateur",
                IsChecked = captured.Enabled,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(0, 0, 12, 0)
            };

            var maxCombo = new ComboBox { Width = 74, Margin = new Thickness(6, 0, 12, 0), VerticalAlignment = VerticalAlignment.Center };
            for (var n = 1; n <= 20; n++)
            {
                maxCombo.Items.Add(n);
                if (n == Math.Clamp(captured.MaxIdeas, 1, 20))
                    maxCombo.SelectedItem = n;
            }

            var guidanceBox = new TextBox
            {
                Text = captured.Guidance,
                AcceptsReturn = false,
                Margin = new Thickness(0, 4, 0, 0)
            };

            var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            actions.Children.Add(enabledCheck);
            actions.Children.Add(Ui.Label("Max :", size: 12, muted: true));
            actions.Children.Add(maxCombo);

            var saveBtn = Ui.Button("Enregistrer", async () =>
            {
                ShowError(null);
                try
                {
                    var maxVal = maxCombo.SelectedItem is int m ? m : 4;
                    var updated = new SFProjectIdeasPolicy(
                        Project: captured.Project,
                        RepoPath: captured.RepoPath,
                        Enabled: enabledCheck.IsChecked == true,
                        MaxIdeas: maxVal,
                        Guidance: guidanceBox.Text.Trim());
                    await store.SaveIdeasPolicyAsync(updated, activeTarget);
                    ShowInfo($"Politique d’idées enregistrée pour {captured.Project}.");
                    await ReloadAsync();
                }
                catch (Exception ex)
                {
                    ShowError(ex.GetBaseException().Message);
                }
            });

            var runNowBtn = Ui.PrimaryButton("Lancer maintenant", async () =>
            {
                ShowError(null);
                ShowInfo($"Génération d’idées en cours pour {captured.Project}…");
                try
                {
                    var summary = await store.RunIdeasNowAsync(captured.Project, activeTarget);
                    ShowInfo($"{captured.Project} : {summary}");
                }
                catch (Exception ex)
                {
                    ShowInfo(null);
                    ShowError(ex.GetBaseException().Message);
                }
            });

            actions.Children.Add(saveBtn);
            actions.Children.Add(runNowBtn);
            DockPanel.SetDock(actions, Dock.Right);
            topRow.Children.Add(actions);

            var projInfo = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            projInfo.Children.Add(Ui.Label(captured.Project, size: 13.5, bold: true));
            if (!string.IsNullOrWhiteSpace(captured.RepoPath))
                projInfo.Children.Add(Ui.Label(captured.RepoPath, size: 11, muted: true, mono: true));
            topRow.Children.Add(projInfo);
            stack.Children.Add(topRow);

            stack.Children.Add(Ui.Label("Consignes d’orientation (optionnel)", size: 11.5, muted: true));
            stack.Children.Add(guidanceBox);

            box.Child = stack;
            ideasStack.Children.Add(box);
        }
    }

    private async Task SaveAllocationAsync()
    {
        ShowError(null);
        try
        {
            var next = new SFAllocation(
                Tasks: editTasks,
                TasksPerProject: editPerProject,
                Workers: editWorkers,
                Unblockers: editUnblockers);
            await store.SaveAllocationAsync(next, activeTarget);
            ShowInfo("Allocation parallèle enregistrée.");
            await ReloadAsync();
        }
        catch (Exception ex)
        {
            ShowError(ex.GetBaseException().Message);
        }
    }

    private void ShowError(string? message)
    {
        statusBanner.Text = message ?? "";
        statusBanner.Visibility = string.IsNullOrWhiteSpace(message) ? Visibility.Collapsed : Visibility.Visible;
    }

    private void ShowInfo(string? message)
    {
        infoBanner.Text = message ?? "";
        infoBanner.Visibility = string.IsNullOrWhiteSpace(message) ? Visibility.Collapsed : Visibility.Visible;
    }
}
