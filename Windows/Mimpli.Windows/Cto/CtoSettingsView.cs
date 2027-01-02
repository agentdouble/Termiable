using System.Globalization;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Choice = Mimpli.Windows.ChoiceBox.Choice;

namespace Mimpli.Windows.Cto;

/// <summary>
/// Every technical setting of CTO in one place: orchestrator, workers, Kanban mode, then screen access. Each choice applies at once.
/// Mirrors <c>CTOSettingsPopover.swift</c>, <c>CTOWorkerSettingsSection.swift</c> and <c>CTOScreenAccessSection.swift</c>.
/// </summary>
internal sealed class CtoSettingsView
{
    internal const double Width = 456;

    private const string FastScreen = "auto";
    private const string SameScreen = "same";

    private readonly CtoState cto;
    private readonly CtoAgentCatalog catalog;
    private readonly IReadOnlyList<string> distributions;
    private readonly Action<bool> changed;
    private readonly StackPanel panel = new();

    private readonly ChoiceBox agentBox = new("Agent de l’orchestrateur");
    private readonly ChoiceBox model = new("Modèle de l’orchestrateur");
    private readonly ChoiceBox effort = new("Effort de l’orchestrateur");
    private readonly ChoiceBox autoCompact = new("Compaction automatique");
    private readonly FrameworkElement effortRow;
    private readonly TextBlock agentNotice = Notice();

    private readonly ChoiceBox workerAgent = new("Agent des workers");
    private readonly FrameworkElement workerAgentRow;
    private readonly ChoiceBox workerModel = new("Modèle des workers");
    private readonly ChoiceBox workerEffort = new("Effort des workers");
    private readonly FrameworkElement workerModelRow;
    private readonly FrameworkElement workerEffortRow;
    private readonly TextBlock workerNotice = Notice();
    private readonly LevelRow[] levels;
    private readonly Button resetLevels;

    private readonly ChoiceBox screenAgent = new("Agent pour le contrôle d’écran");
    private readonly ChoiceBox screenModel = new("Modèle pour le contrôle d’écran");
    private readonly ChoiceBox screenEffort = new("Effort pour le contrôle d’écran");
    private readonly FrameworkElement screenAgentRow;
    private readonly FrameworkElement screenModelRow;
    private readonly FrameworkElement screenEffortRow;
    private readonly TextBlock screenNotice = Notice();

    /// <param name="changed">Called after each choice; <c>true</c> when CTO now runs elsewhere.</param>
    internal CtoSettingsView(CtoState cto, CtoAgentCatalog catalog, IReadOnlyList<string> distributions, Action<bool> changed)
    {
        this.cto = cto;
        this.catalog = catalog;
        this.distributions = distributions;
        this.changed = changed;

        Title("Orchestrateur");
        Row("Agent", agentBox);
        Row("Modèle", model);
        effortRow = Row("Effort", effort);
        Row("Compaction auto", autoCompact);
        panel.Children.Add(agentNotice);
        AddRuntime("Exécution de l’orchestrateur", cto.OrchestratorDistribution,
            value => Commit(() => cto.OrchestratorDistribution = value, elsewhere: true));
        agentBox.Chosen += value => Commit(() => cto.AgentKind = ChatableAgentExtensions.ParseAgent(value));
        model.Chosen += value => ChooseModel(value, id => cto.ChooseModel(cto.AgentKind, id, Snapshot(cto.AgentKind)));
        effort.Chosen += value => Commit(() => cto.SetEffortOverride(cto.AgentKind, value));
        autoCompact.Chosen += value => Commit(() =>
            cto.AutoCompactThresholdTokens = int.TryParse(value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var tokens)
                ? CtoContextCompaction.NormalizedThreshold(tokens)
                : CtoContextCompaction.DefaultThresholdTokens);

        var workers = cto.WorkerSettings;
        Title("Agents workers");
        var dynamic = new CheckBox { IsChecked = workers.IsDynamic, HorizontalAlignment = HorizontalAlignment.Left };
        AutomationProperties.SetName(dynamic, "Mode dynamique");
        dynamic.ToolTip = "CTO choisit l’agent, le modèle et l’effort selon la complexité de la tâche";
        dynamic.Checked += (_, _) => Commit(() => workers.SetDynamic(true));
        dynamic.Unchecked += (_, _) => Commit(() => workers.SetDynamic(false));
        Row("Mode dynamique", dynamic);
        workerAgentRow = Row("Agent", workerAgent);
        workerAgent.Chosen += value => Commit(() => workers.Agent = ChatableAgentExtensions.TryParseAgent(value));
        workerModelRow = Row("Modèle", workerModel);
        workerEffortRow = Row("Effort", workerEffort);
        panel.Children.Add(workerNotice);
        workerModel.Chosen += value => ChooseModel(value, id =>
        {
            if (workers.Agent is { } agent) workers.ChooseModel(agent, id, Snapshot(agent));
        });
        workerEffort.Chosen += value => Commit(() =>
        {
            if (workers.Agent is { } agent) workers.SetEffort(agent, value);
        });
        levels = [.. CtoTaskComplexityExtensions.All.Select(level => new LevelRow(level))];
        foreach (var row in levels)
        {
            row.Chosen += (agent, chosenModel, chosenEffort) => ChooseModel(chosenModel, id =>
                workers.SetProfile(row.Level, agent, id, chosenEffort, cto.AgentKind, catalog.Snapshots));
            row.AgentChosen += agent => Commit(() => GiveLevel(row.Level, agent));
            panel.Children.Add(row.View);
        }
        resetLevels = Ui.Button("Rétablir les valeurs par défaut", () => Commit(() => workers.ResetGrid(cto.AgentKind)));
        resetLevels.HorizontalAlignment = HorizontalAlignment.Right;
        resetLevels.Margin = new Thickness(0, 8, 0, 0);
        panel.Children.Add(resetLevels);
        AddRuntime("Exécution des workers", workers.Distribution, value => Commit(() => workers.Distribution = value));

        Title("Kanban");
        var kanban = new CheckBox { IsChecked = cto.KanbanMode, HorizontalAlignment = HorizontalAlignment.Left };
        AutomationProperties.SetName(kanban, "Mode Kanban (Factory Studio)");
        kanban.ToolTip = "CTO crée des tickets dans Factory Studio au lieu de lancer des workers";
        kanban.Checked += (_, _) => Commit(() => cto.SetKanbanMode(true));
        kanban.Unchecked += (_, _) => Commit(() => cto.SetKanbanMode(false));
        Row("Factory Studio", kanban);

        Title("Écran");
        Row("Accès", Ui.Segmented(
            [("Désactivé", CtoScreenAccessMode.Off), ("Voir", CtoScreenAccessMode.ViewOnly), ("Contrôler", CtoScreenAccessMode.Control)],
            cto.ScreenAccessMode,
            mode => Commit(() => cto.ScreenAccessMode = mode)));
        screenAgentRow = Row("Agent", screenAgent);
        screenModelRow = Row("Modèle", screenModel);
        screenEffortRow = Row("Effort", screenEffort);
        panel.Children.Add(screenNotice);
        screenAgent.Chosen += value => Commit(() => ChooseScreenAgent(value));
        screenModel.Chosen += value => ChooseModel(value, id =>
        {
            if (cto.ComputerUseSettings.Agent is { } agent) cto.ComputerUseSettings.SetModel(agent, id, Snapshot(agent));
        });
        screenEffort.Chosen += value => Commit(() =>
        {
            if (cto.ComputerUseSettings.Agent is { } agent) cto.ComputerUseSettings.SetEffort(agent, value);
        });

        View = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            MaxHeight = Math.Max(360, SystemParameters.WorkArea.Height - 140),
            Focusable = false,
            Content = panel
        };
        Refresh();
    }

    internal FrameworkElement View { get; }

    /// <summary>Follows the choices and the lists, which can arrive while the settings are open.</summary>
    internal void Refresh()
    {
        ShowOrchestrator();
        ShowWorkers();
        ShowScreen();
    }

    private void ShowOrchestrator()
    {
        var agent = cto.AgentKind;
        var snapshot = Snapshot(agent);
        agentBox.Show([.. CtoChoices.Agents(catalog.Snapshots, agent)], agent.ToWireName());
        var usable = CtoAgentChoices.Validate(agent, cto.GetModelOverride(agent), cto.GetEffortOverride(agent), catalog.Snapshots);
        ShowModelAndEffort(model, effort, effortRow, agent, snapshot, usable);
        var currentCompact = CtoContextCompaction.NormalizedThreshold(cto.AutoCompactThresholdTokens);
        autoCompact.Show(
            CtoChoices.AutoCompactThresholds(currentCompact),
            currentCompact.ToString(CultureInfo.InvariantCulture));
        Tell(agentNotice, Unavailable(agent) ?? usable.Notice);
    }

    private void ShowWorkers()
    {
        var workers = cto.WorkerSettings;
        var agent = workers.IsDynamic ? null : workers.Agent;
        Show(workerAgentRow, !workers.IsDynamic);
        workerAgent.Show(
            [new Choice("Au choix de CTO", null), .. CtoChoices.Agents(catalog.Snapshots, workers.Agent)], workers.Agent?.ToWireName());
        Show(workerModelRow, agent is not null);
        Show(workerEffortRow, agent is not null);
        Tell(workerNotice, null);
        if (agent is { } fixedAgent)
        {
            var usable = CtoAgentChoices.Validate(fixedAgent, workers.GetModel(fixedAgent), workers.GetEffort(fixedAgent), catalog.Snapshots);
            ShowModelAndEffort(workerModel, workerEffort, workerEffortRow, fixedAgent, Snapshot(fixedAgent), usable);
            Tell(workerNotice, Unavailable(fixedAgent) ?? usable.Notice);
        }

        var profiles = workers.IsDynamic ? workers.ResolveProfiles(cto.AgentKind, catalog.Snapshots) : [];
        foreach (var row in levels)
        {
            var profile = profiles.FirstOrDefault(profile => profile.Complexity == row.Level);
            Show(row.View, profile is not null);
            if (profile is not null) row.Show(profile, catalog.Snapshots);
        }
        Show(resetLevels, workers is { IsDynamic: true, HasCustomGrid: true });
    }

    private void ShowScreen()
    {
        var settings = cto.ComputerUseSettings;
        var active = cto.ScreenAccessMode != CtoScreenAccessMode.Off;
        var custom = active && settings.Strategy == CtoComputerUseStrategy.Custom ? settings.Agent : null;
        Show(screenAgentRow, active);
        Show(screenModelRow, custom is not null);
        Show(screenEffortRow, false);
        screenAgent.Show(
            [new Choice("Auto (rapide)", FastScreen), new Choice("Même que CTO", SameScreen), .. CtoChoices.Agents(catalog.Snapshots, custom)],
            settings.Strategy switch
            {
                CtoComputerUseStrategy.SameAsCto => SameScreen,
                CtoComputerUseStrategy.Custom when settings.Agent is { } chosen => chosen.ToWireName(),
                _ => FastScreen
            });
        if (custom is { } agent)
        {
            var snapshot = Snapshot(agent);
            screenModel.Show(CtoChoices.ScreenModels(agent, snapshot, settings.GetModel(agent)), settings.GetModel(agent));
            var effective = settings.EffectiveModel(agent, snapshot);
            Show(screenEffortRow, CtoAgentChoices.Efforts(agent, effective, snapshot).Count > 1);
            screenEffort.Show(CtoChoices.ScreenEfforts(agent, effective, snapshot), settings.GetEffort(agent));
        }
        Tell(screenNotice, active && !CtoPeekabooBridge.Inspect().IsInstalled ? "peekaboo-win est introuvable sur ce PC." : null);
    }

    /// <summary>The effort has a menu only when the model leaves a choice: AGY's carry theirs in their name.</summary>
    private static void ShowModelAndEffort(
        ChoiceBox model, ChoiceBox effort, FrameworkElement effortRow,
        ChatableAgentKind agent, ChatableAgentConfigSnapshot? snapshot, CtoWorkerLaunch usable)
    {
        var models = CtoChoices.Models(snapshot, usable.Model);
        model.Show(models, models.Any(choice => choice.Value == usable.Model) ? usable.Model : null);
        Show(effortRow, CtoAgentChoices.Efforts(agent, usable.Model, snapshot).Count > 1);
        effort.Show(CtoChoices.Efforts(agent, usable.Model, snapshot), usable.Effort);
    }

    /// <summary>Another agent for a level comes with its own model and effort for that level.</summary>
    private void GiveLevel(CtoTaskComplexity level, ChatableAgentKind agent)
    {
        var profile = CtoWorkerSettings.DefaultProfile(agent, level, catalog.Snapshots);
        var standard = CtoWorkerSettings.Preferred(agent, level);
        cto.WorkerSettings.SetProfile(
            level, agent, profile.Model ?? standard.Model, profile.Effort ?? standard.Effort, cto.AgentKind, catalog.Snapshots);
    }

    private void ChooseScreenAgent(string? value)
    {
        var settings = cto.ComputerUseSettings;
        (settings.Strategy, settings.Agent) = value switch
        {
            null or FastScreen => (CtoComputerUseStrategy.FastDefault, null),
            SameScreen => (CtoComputerUseStrategy.SameAsCto, null),
            _ => (CtoComputerUseStrategy.Custom, (ChatableAgentKind?)ChatableAgentExtensions.ParseAgent(value))
        };
    }

    private void AddRuntime(string name, string? selected, Action<string?> chosen)
    {
        if (distributions.Count == 0 && selected is null) return;
        var runtime = new ChoiceBox(name) { ToolTip = "Automatique : Windows, ou WSL quand l’agent n’est installé que là" };
        runtime.Show(CtoChoices.Runtimes(distributions, selected), selected);
        runtime.Chosen += chosen;
        Row("Exécution", runtime);
    }

    private void ChooseModel(string? value, Action<string?> apply)
    {
        if (CtoChoices.TryModel(System.Windows.Application.Current?.MainWindow, value, out var chosen))
            Commit(() => apply(chosen));
        else
            Refresh();
    }

    private void Commit(Action change, bool elsewhere = false)
    {
        change();
        changed(elsewhere);
        Refresh();
    }

    private ChatableAgentConfigSnapshot? Snapshot(ChatableAgentKind agent) => catalog.Snapshots.GetValueOrDefault(agent);

    private string? Unavailable(ChatableAgentKind agent) =>
        CtoAgentChoices.IsAvailable(agent, catalog.Snapshots) ? null : $"{agent.DisplayTitle()} n’est pas installé ou pas connecté.";

    private void Title(string text)
    {
        if (panel.Children.Count > 0)
        {
            var line = new Border { Height = 1, Margin = new Thickness(0, 14, 0, 13) };
            line.SetResourceReference(Border.BackgroundProperty, Ui.KeyBorder);
            panel.Children.Add(line);
        }
        var title = Ui.Label(text, size: 13, bold: true);
        title.Margin = new Thickness(0, 0, 0, 2);
        panel.Children.Add(title);
    }

    private Grid Row(string title, FrameworkElement control)
    {
        var row = LabelledRow(title, control);
        panel.Children.Add(row);
        return row;
    }

    private static Grid LabelledRow(string title, FrameworkElement control)
    {
        var row = new Grid { Margin = new Thickness(0, 8, 0, 0), MinHeight = 28 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(108) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var label = Ui.Label(title, size: 12, muted: true);
        label.VerticalAlignment = VerticalAlignment.Center;
        control.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(control, 1);
        row.Children.Add(label);
        row.Children.Add(control);
        return row;
    }

    private static TextBlock Notice()
    {
        var notice = Ui.Label("", size: 11.5);
        notice.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
        notice.TextWrapping = TextWrapping.Wrap;
        notice.Margin = new Thickness(108, 5, 0, 0);
        notice.Visibility = Visibility.Collapsed;
        return notice;
    }

    private static void Tell(TextBlock notice, string? text)
    {
        notice.Text = text ?? "";
        Show(notice, text is not null);
    }

    private static void Show(UIElement element, bool visible) =>
        element.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;

    /// <summary>One complexity level of the grid: its agent, that agent's model, and an effort when the model leaves a choice.</summary>
    private sealed class LevelRow
    {
        private readonly ChoiceBox agent;
        private readonly ChoiceBox model;
        private readonly ChoiceBox effort;
        private readonly TextBlock notice = Notice();
        private CtoWorkerProfile? shown;

        internal event Action<ChatableAgentKind>? AgentChosen;
        internal event Action<ChatableAgentKind, string?, string?>? Chosen;

        internal LevelRow(CtoTaskComplexity level)
        {
            Level = level;
            agent = new ChoiceBox($"Agent, niveau {level.ToTitle()}") { Width = 94 };
            model = new ChoiceBox($"Modèle, niveau {level.ToTitle()}") { Margin = new Thickness(6, 0, 0, 0) };
            effort = new ChoiceBox($"Effort, niveau {level.ToTitle()}") { Width = 86, Margin = new Thickness(6, 0, 0, 0) };
            agent.Chosen += value => AgentChosen?.Invoke(ChatableAgentExtensions.ParseAgent(value));
            model.Chosen += value =>
            {
                if (shown is not null) Chosen?.Invoke(shown.Agent, value, shown.Effort);
            };
            effort.Chosen += value =>
            {
                if (shown is not null) Chosen?.Invoke(shown.Agent, shown.Model, value);
            };

            var controls = new DockPanel();
            DockPanel.SetDock(agent, Dock.Left);
            DockPanel.SetDock(effort, Dock.Right);
            controls.Children.Add(agent);
            controls.Children.Add(effort);
            controls.Children.Add(model);
            View = new StackPanel { Children = { LabelledRow(level.ToTitle(), controls), notice } };
        }

        internal CtoTaskComplexity Level { get; }
        internal StackPanel View { get; }

        internal void Show(CtoWorkerProfile profile, IReadOnlyDictionary<ChatableAgentKind, ChatableAgentConfigSnapshot> snapshots)
        {
            shown = profile;
            var snapshot = snapshots.GetValueOrDefault(profile.Agent);
            agent.Show(
                [.. CtoAgentChoices.Selectable(snapshots, profile.Agent).Select(CtoChoices.Agent)],
                profile.Agent.ToWireName());
            model.Show(CtoChoices.LevelModels(profile.Agent, snapshot, profile.Model), profile.Model);
            var efforts = CtoChoices.LevelEfforts(profile, snapshot);
            CtoSettingsView.Show(effort, efforts.Count > 1);
            // An effort is recorded with a model, unless the agent always keeps its default one.
            effort.IsEnabled = profile.Model is not null || CtoWorkerSettings.Preferred(profile.Agent, Level).Model is null;
            effort.Show(efforts, profile.Effort);
            Tell(notice, profile.Notice);
        }
    }
}
