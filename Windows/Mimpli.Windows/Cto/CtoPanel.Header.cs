using System.Windows;
using System.Windows.Controls;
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
    private Button scopePill = null!;
    private Button settingsPill = null!;
    private Button closedWorkersButton = null!;
    private Button detailButton = null!;
    private Button moreButton = null!;

    private Border BuildHeader()
    {
        scopePill = Ui.Pill(Ui.MutedIcon(Icons.Folder, 13), scopeLabel, ShowScopeMenu, "Projets sur lesquels le CTO travaille");
        settingsPill = Ui.Pill(Ui.MutedIcon(Icons.Sliders, 13), agentLabel, ShowSettingsFlyout, "Orchestrateur, écran et workers");
        settingsPill.Margin = new Thickness(6, 0, 4, 0);
        closedWorkersButton = Ui.IconButton(Icons.History, ShowClosedWorkersDialog, "Workers terminés", iconSize: 16);
        detailButton = Ui.IconButton(Icons.Lines, ToggleReplyStyle, "Réponses détaillées");
        moreButton = Ui.IconButton(MainWindow.DotsIcon(), ShowMoreMenu, "Autres actions");

        var right = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        foreach (var button in new[] { closedWorkersButton, detailButton, settingsPill, moreButton })
            right.Children.Add(button);
        foreach (var button in new[] { scopePill, closedWorkersButton, detailButton, settingsPill, moreButton })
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
        composerHint.Text = $"Confier une tâche à CTO ({cto.AgentKind.DisplayTitle()})…";
        Ui.SetIconButtonOn(detailButton, cto.DetailedReplies);
        detailButton.ToolTip = cto.DetailedReplies ? "Réponses détaillées · activées" : "Réponses détaillées";

        var count = getTargets().Count;
        scopeLabel.Text = count switch
        {
            0 => "Choisir des projets",
            1 => "1 projet",
            _ => $"{count} projets"
        };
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
        Ui.Menu(scopePill, [.. items]);
    }

    private void ShowMoreMenu()
    {
        var briefing = Ui.Item("Faire le point", RequestBriefing);
        briefing.IsEnabled = activeTurn is null;
        Ui.Menu(
            moreButton,
            briefing,
            Ui.Item("Workers et modèles…", ShowCtoSettingsDialog),
            new Separator(),
            Ui.Item("Nouvelle conversation", ResetConversation));
    }

    private void ShowSettingsFlyout()
    {
        var cto = workspace.Cto;
        var panel = new StackPanel();

        void Section(string title, UIElement control)
        {
            var label = Ui.Label(title, size: 11.5, muted: true);
            label.Margin = new Thickness(0, panel.Children.Count == 0 ? 0 : 13, 0, 6);
            panel.Children.Add(label);
            panel.Children.Add(control);
        }

        Section("Orchestrateur", Ui.Segmented(
            [.. new[] { ChatableAgentKind.Agy, ChatableAgentKind.Claude, ChatableAgentKind.Codex }.Select(static kind => (kind.DisplayTitle(), kind))],
            cto.AgentKind,
            kind =>
            {
                cto.AgentKind = kind;
                RefreshHeaderControls();
                queueSave();
            }));

        var distros = getWslDistributions();
        if (distros.Count > 0)
        {
            var runtimes = new ComboBox { HorizontalAlignment = HorizontalAlignment.Left, MinWidth = 180 };
            runtimes.Items.Add("Windows");
            foreach (var distro in distros)
                runtimes.Items.Add(distro);
            var current = distros.FirstOrDefault(distro =>
                string.Equals(distro, cto.OrchestratorDistribution, StringComparison.OrdinalIgnoreCase));
            runtimes.SelectedItem = current ?? "Windows";
            runtimes.SelectionChanged += (_, _) =>
            {
                cto.OrchestratorDistribution = runtimes.SelectedIndex > 0 ? (string)runtimes.SelectedItem : null;
                queueSave();
            };
            Section("Exécution", runtimes);
        }

        var missing = Ui.Label("peekaboo-win est introuvable sur ce PC.", size: 11.5);
        missing.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
        missing.Margin = new Thickness(0, 7, 0, 0);
        void UpdateMissing() => missing.Visibility =
            cto.ScreenAccessMode != CtoScreenAccessMode.Off && !CtoPeekabooBridge.Inspect().IsInstalled
                ? Visibility.Visible
                : Visibility.Collapsed;
        Section("Écran", Ui.Segmented(
            [("Désactivé", CtoScreenAccessMode.Off), ("Voir", CtoScreenAccessMode.ViewOnly), ("Contrôler", CtoScreenAccessMode.Control)],
            cto.ScreenAccessMode,
            mode =>
            {
                cto.ScreenAccessMode = mode;
                UpdateMissing();
                queueSave();
            }));
        UpdateMissing();
        panel.Children.Add(missing);

        var flyout = Ui.Flyout(settingsPill, panel, width: 286);
        var workers = Ui.Button("Workers et modèles…", () =>
        {
            flyout.IsOpen = false;
            ShowCtoSettingsDialog();
        });
        workers.Margin = new Thickness(0, 15, 0, 0);
        panel.Children.Add(workers);
        flyout.IsOpen = true;
    }

    private void ShowCtoSettingsDialog()
    {
        var cto = workspace.Cto;
        var panel = new StackPanel { Margin = new Thickness(16) };
        var dialog = Ui.Dialog(owner, "Workers et modèles", panel, width: 580);

        // 1. Worker Mode (Fixed vs Dynamic Grid)
        panel.Children.Add(Ui.Label("Mode des workers CTO", size: 13.5, bold: true));
        var dynamicCheck = new CheckBox
        {
            Content = "Mode dynamique (grille Simple / Standard / Complexe)",
            IsChecked = cto.WorkerSettings.IsDynamic,
            Margin = new Thickness(0, 6, 0, 8)
        };
        dynamicCheck.SetResourceReference(Control.ForegroundProperty, Ui.KeyText);
        panel.Children.Add(dynamicCheck);

        var fixedAgentCombo = new ComboBox
        {
            ItemsSource = new[] { "Automatique (agent CTO)", "AGY", "Claude", "Codex" },
            SelectedIndex = cto.WorkerSettings.Agent switch
            {
                ChatableAgentKind.Agy => 1,
                ChatableAgentKind.Claude => 2,
                ChatableAgentKind.Codex => 3,
                _ => 0
            },
            Margin = new Thickness(0, 4, 0, 10)
        };
        panel.Children.Add(Ui.Label("Agent worker (mode fixe)", size: 11.5, muted: true));
        panel.Children.Add(fixedAgentCombo);

        // Editable 3-level grid preview/editor
        var gridStack = new StackPanel { Margin = new Thickness(0, 4, 0, 12) };
        gridStack.Children.Add(Ui.Label("Grille dynamique (agent / modèle / effort)", size: 11.5, muted: true));
        var profiles = cto.WorkerSettings.ResolveProfiles(cto.AgentKind);
        var gridEditors = new Dictionary<CtoTaskComplexity, (ComboBox Agent, TextBox Model, TextBox Effort)>();
        foreach (var profile in profiles)
        {
            var row = new Grid { Margin = new Thickness(0, 4, 0, 2) };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(82) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(90) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(90) });

            var lbl = Ui.Label(profile.Complexity.ToTitle(), size: 12, bold: true);
            lbl.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(lbl, 0);
            row.Children.Add(lbl);

            var agCombo = new ComboBox
            {
                ItemsSource = new[] { "agy", "claude", "codex" },
                SelectedItem = profile.Agent.ToWireName(),
                Margin = new Thickness(4, 0, 4, 0)
            };
            Grid.SetColumn(agCombo, 1);
            row.Children.Add(agCombo);

            var modelBox = new TextBox { Text = profile.Model ?? "", Margin = new Thickness(4, 0, 4, 0) };
            Grid.SetColumn(modelBox, 2);
            row.Children.Add(modelBox);

            var effortBox = new TextBox { Text = profile.Effort ?? "", Margin = new Thickness(4, 0, 0, 0) };
            Grid.SetColumn(effortBox, 3);
            row.Children.Add(effortBox);

            gridEditors[profile.Complexity] = (agCombo, modelBox, effortBox);
            gridStack.Children.Add(row);
        }
        panel.Children.Add(gridStack);

        // 2. Computer Use / peekaboo-win settings
        panel.Children.Add(Ui.Label("Computer Use (peekaboo-win)", size: 13.5, bold: true));
        var cuStrategyCombo = new ComboBox
        {
            ItemsSource = new[] { "Modèle rapide dédié (recommandé)", "Identique au CTO", "Personnalisé" },
            SelectedIndex = cto.ComputerUseSettings.Strategy switch
            {
                CtoComputerUseStrategy.SameAsCto => 1,
                CtoComputerUseStrategy.Custom => 2,
                _ => 0
            },
            Margin = new Thickness(0, 6, 0, 6)
        };
        panel.Children.Add(cuStrategyCombo);

        var pkStatus = CtoPeekabooBridge.Inspect();
        var pkLabel = Ui.Label(
            pkStatus.IsInstalled ? $"✓ peekaboo-win : {pkStatus.ExecutablePath}" : "⚠ peekaboo-win introuvable",
            size: 11.5,
            muted: true,
            mono: true);
        pkLabel.Margin = new Thickness(0, 2, 0, 12);
        panel.Children.Add(pkLabel);

        Ui.AcceptCancel(panel, dialog, () =>
        {
            cto.WorkerSettings.IsDynamic = dynamicCheck.IsChecked == true;
            cto.WorkerSettings.Agent = fixedAgentCombo.SelectedIndex switch
            {
                1 => ChatableAgentKind.Agy,
                2 => ChatableAgentKind.Claude,
                3 => ChatableAgentKind.Codex,
                _ => null
            };
            foreach (var (level, ed) in gridEditors)
            {
                var ag = ChatableAgentExtensions.ParseAgent(ed.Agent.SelectedItem as string);
                var m = ed.Model.Text.Trim();
                var e = ed.Effort.Text.Trim();
                if (m.Length > 0)
                {
                    cto.WorkerSettings.Grid[level.ToKey()] = new CtoWorkerProfileChoice
                    {
                        Agent = ag,
                        Model = m,
                        Effort = e.Length > 0 ? e : null
                    };
                }
            }
            cto.ComputerUseSettings.Strategy = cuStrategyCombo.SelectedIndex switch
            {
                1 => CtoComputerUseStrategy.SameAsCto,
                2 => CtoComputerUseStrategy.Custom,
                _ => CtoComputerUseStrategy.FastDefault
            };
            RefreshHeaderControls();
            queueSave();
            return true;
        }, "Enregistrer");

        dialog.ShowDialog();
    }
}
