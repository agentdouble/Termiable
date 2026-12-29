using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Cto;

/// <summary>
/// Dedicated CTO sidebar showing collapsible machine project groups (Ce PC Windows, WSL distros, SSH machines)
/// with project checkboxes and custom extra folder targets.
/// Mirrors <c>Sources/Termia/CTOSidebarView.swift</c>.
/// </summary>
internal sealed class CtoSidebarPanel
{
    private readonly Window owner;
    private readonly WorkspaceState workspace;
    private readonly Func<IReadOnlyList<string>> getWslDistributions;
    private readonly Action onScopeChanged;
    private readonly Action queueSave;

    private readonly DockPanel root = new();
    private readonly TextBlock countLabel = new()
    {
        FontFamily = Ui.MonoFont,
        FontSize = 11,
        VerticalAlignment = VerticalAlignment.Center
    };
    private readonly StackPanel listStack = new() { Margin = new Thickness(6, 4, 6, 12) };

    internal FrameworkElement View => root;

    internal CtoSidebarPanel(
        Window owner,
        WorkspaceState workspace,
        Func<IReadOnlyList<string>> getWslDistributions,
        Action onScopeChanged,
        Action queueSave)
    {
        this.owner = owner;
        this.workspace = workspace;
        this.getWslDistributions = getWslDistributions;
        this.onScopeChanged = onScopeChanged;
        this.queueSave = queueSave;

        BuildLayout();
        Refresh();
    }

    private void BuildLayout()
    {
        var header = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(10, 8, 8, 8)
        };
        header.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var headerRow = new DockPanel();
        var addBtn = Ui.FlatButton("+ Dossier", AddExtraTarget, "Ajouter un dossier local, WSL ou SSH au périmètre CTO");
        addBtn.Padding = new Thickness(7, 2, 7, 2);
        addBtn.MinHeight = 24;
        addBtn.FontSize = 11.5;
        DockPanel.SetDock(addBtn, Dock.Right);
        headerRow.Children.Add(addBtn);

        var titleStack = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        titleStack.Children.Add(Ui.Label("Périmètre CTO", size: 12.5, bold: true));
        countLabel.Margin = new Thickness(6, 0, 0, 0);
        countLabel.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
        titleStack.Children.Add(countLabel);
        headerRow.Children.Add(titleStack);

        header.Child = headerRow;
        DockPanel.SetDock(header, Dock.Top);
        root.Children.Add(header);

        var scroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Content = listStack
        };
        root.Children.Add(scroll);
    }

    internal void Refresh()
    {
        listStack.Children.Clear();
        var cto = workspace.Cto;
        var enabledSet = cto.EnabledProjectIds.ToHashSet();
        var activeProjects = workspace.Projects.Where(static p => !p.IsArchived).ToArray();
        var totalEnabled = activeProjects.Count(p => enabledSet.Contains(p.Id)) + cto.ExtraTargets.Count;
        countLabel.Text = totalEnabled > 0 ? $"({totalEnabled})" : "(0)";

        var isNight = Ui.Theme.IsNight;

        // 1. Local Windows projects
        var localProjects = activeProjects.Where(static p => p.Location.Kind == HostKind.Local).ToArray();
        AddMachineGroup(
            machineKey: "local",
            title: "Ce PC (Windows)",
            accentRgb: WorkspaceTheme.AccentForMachine(0).Color(isNight),
            projects: localProjects,
            enabledSet: enabledSet);

        // 2. WSL distributions
        var distros = getWslDistributions();
        for (var i = 0; i < distros.Count; i++)
        {
            var distro = distros[i];
            var wslProjects = activeProjects
                .Where(p => p.Location.Kind == HostKind.Wsl &&
                            string.Equals(p.Location.Distribution, distro, StringComparison.OrdinalIgnoreCase))
                .ToArray();
            if (wslProjects.Length == 0)
                continue;

            AddMachineGroup(
                machineKey: $"wsl:{distro.ToLowerInvariant()}",
                title: $"{distro} (WSL)",
                accentRgb: WorkspaceTheme.AccentForMachine(1 + i).Color(isNight),
                projects: wslProjects,
                enabledSet: enabledSet);
        }

        // 3. SSH machines
        foreach (var conn in workspace.Connections)
        {
            var sshProjects = activeProjects
                .Where(p => p.Location.Kind == HostKind.Ssh && p.Location.ConnectionId == conn.Id)
                .ToArray();
            if (sshProjects.Length == 0)
                continue;

            AddMachineGroup(
                machineKey: $"ssh:{conn.Id:D}",
                title: conn.Name,
                accentRgb: WorkspaceTheme.AccentForMachine(conn.Id).Color(isNight),
                projects: sshProjects,
                enabledSet: enabledSet);
        }

        // 4. Extra custom targets
        if (cto.ExtraTargets.Count > 0)
        {
            var extraHeader = Ui.Label("DOSSIERS SUPPLÉMENTAIRES", size: 10.5, muted: true, bold: true, mono: true);
            extraHeader.Margin = new Thickness(4, 10, 4, 4);
            listStack.Children.Add(extraHeader);

            foreach (var target in cto.ExtraTargets.ToArray())
            {
                var captured = target;
                var row = new DockPanel { Margin = new Thickness(2, 2, 2, 2) };
                var removeBtn = Ui.FlatButton("×", () =>
                {
                    cto.ExtraTargets.Remove(captured);
                    Refresh();
                    onScopeChanged();
                    queueSave();
                }, "Retirer ce dossier du périmètre CTO");
                removeBtn.Padding = new Thickness(5, 0, 5, 0);
                removeBtn.MinHeight = 20;
                DockPanel.SetDock(removeBtn, Dock.Right);
                row.Children.Add(removeBtn);

                var labelStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
                var nameTxt = Ui.Label(captured.EffectiveLabel, size: 12);
                nameTxt.TextTrimming = TextTrimming.CharacterEllipsis;
                labelStack.Children.Add(nameTxt);
                var subTxt = Ui.Label(captured.DisplaySubtitle, size: 10.5, muted: true);
                subTxt.TextTrimming = TextTrimming.CharacterEllipsis;
                labelStack.Children.Add(subTxt);
                row.Children.Add(labelStack);

                listStack.Children.Add(row);
            }
        }

        if (activeProjects.Length == 0 && cto.ExtraTargets.Count == 0)
        {
            var hint = Ui.Label("Ajoutez un projet dans la barre latérale ou cliquez « + Dossier » pour donner un périmètre au CTO.", size: 11.5, muted: true);
            hint.TextWrapping = TextWrapping.Wrap;
            hint.Margin = new Thickness(6, 12, 6, 6);
            listStack.Children.Add(hint);
        }
    }

    private void AddMachineGroup(
        string machineKey,
        string title,
        uint accentRgb,
        ProjectState[] projects,
        HashSet<Guid> enabledSet)
    {
        if (projects.Length == 0)
            return;

        var cto = workspace.Cto;
        var isCollapsed = cto.CollapsedMachineKeys.Contains(machineKey, StringComparer.OrdinalIgnoreCase);
        var activeInGroup = projects.Count(p => enabledSet.Contains(p.Id));

        var groupHeader = new DockPanel
        {
            Margin = new Thickness(2, 6, 2, 3),
            Cursor = Cursors.Hand,
            Background = Brushes.Transparent
        };

        if (activeInGroup > 0)
        {
            var badge = new Border
            {
                CornerRadius = new CornerRadius(7),
                Padding = new Thickness(5, 0, 5, 0),
                Background = Ui.Brush(accentRgb, 0.2),
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = activeInGroup.ToString(CultureInfo.InvariantCulture),
                    FontFamily = Ui.MonoFont,
                    FontSize = 10.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = Ui.Brush(accentRgb)
                }
            };
            DockPanel.SetDock(badge, Dock.Right);
            groupHeader.Children.Add(badge);
        }

        var left = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        left.Children.Add(Ui.Label(isCollapsed ? "▸ " : "▾ ", size: 10.5, muted: true, mono: true));
        left.Children.Add(new Ellipse
        {
            Width = 7,
            Height = 7,
            Fill = Ui.Brush(accentRgb),
            Margin = new Thickness(0, 0, 6, 0),
            VerticalAlignment = VerticalAlignment.Center
        });
        var titleBlock = Ui.Label(title.ToUpperInvariant(), size: 10.5, muted: true, bold: true, mono: true);
        titleBlock.TextTrimming = TextTrimming.CharacterEllipsis;
        left.Children.Add(titleBlock);
        groupHeader.Children.Add(left);

        groupHeader.MouseLeftButtonUp += (_, e) =>
        {
            var idx = cto.CollapsedMachineKeys.FindIndex(k => k.Equals(machineKey, StringComparison.OrdinalIgnoreCase));
            if (idx >= 0) cto.CollapsedMachineKeys.RemoveAt(idx);
            else cto.CollapsedMachineKeys.Add(machineKey);
            Refresh();
            queueSave();
            e.Handled = true;
        };

        listStack.Children.Add(groupHeader);

        if (isCollapsed)
            return;

        foreach (var project in projects)
        {
            var captured = project;
            var check = new CheckBox
            {
                IsChecked = enabledSet.Contains(captured.Id),
                Content = new TextBlock
                {
                    Text = captured.Name,
                    FontSize = 12,
                    TextTrimming = TextTrimming.CharacterEllipsis
                },
                ToolTip = $"{captured.Location.Label(workspace.Connections)} · {captured.Location.Directory}",
                Margin = new Thickness(12, 2, 4, 2)
            };
            check.SetResourceReference(Control.ForegroundProperty, Ui.KeyText);
            check.Click += (_, _) =>
            {
                if (check.IsChecked == true)
                {
                    if (!cto.EnabledProjectIds.Contains(captured.Id))
                        cto.EnabledProjectIds.Add(captured.Id);
                }
                else
                {
                    cto.EnabledProjectIds.Remove(captured.Id);
                }
                Refresh();
                onScopeChanged();
                queueSave();
            };
            listStack.Children.Add(check);
        }
    }

    private void AddExtraTarget()
    {
        if (new LocationDialog(owner, workspace, create: false, terminal: false).Show() is not { } location)
            return;

        var cto = workspace.Cto;
        if (cto.ExtraTargets.Any(t =>
                t.HostKind == location.Kind &&
                string.Equals(t.Distribution, location.Distribution, StringComparison.OrdinalIgnoreCase) &&
                t.ConnectionId == location.ConnectionId &&
                string.Equals(t.Directory, location.Directory, StringComparison.OrdinalIgnoreCase)))
        {
            return;
        }

        var machineName = location.Kind == HostKind.Ssh
            ? workspace.Connections.FirstOrDefault(c => c.Id == location.ConnectionId)?.Name
            : null;
        cto.ExtraTargets.Add(new CtoScopeTarget
        {
            HostKind = location.Kind,
            Directory = location.Directory,
            Distribution = location.Distribution,
            ConnectionId = location.ConnectionId,
            MachineName = machineName
        });
        Refresh();
        onScopeChanged();
        queueSave();
    }
}
