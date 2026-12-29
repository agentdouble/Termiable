using System.Globalization;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Cto;

/// <summary>
/// The CTO sidebar: every machine with its projects, each project in or out of the CTO's scope.
/// Mirrors <c>Sources/Termia/CTOSidebarView.swift</c>.
/// </summary>
internal sealed class CtoSidebarPanel
{
    private readonly WorkspaceState workspace;
    private readonly CtoScope scope;
    private readonly Func<IReadOnlyList<string>> getWslDistributions;
    private readonly Func<ExecutionLocation, uint> machineColor;
    private readonly Action queueSave;
    private readonly StackPanel list = new() { Margin = new Thickness(6, 8, 6, 12) };
    private readonly TextBlock noticeLabel = Ui.Label("", size: 11.5, muted: true);
    private readonly DispatcherTimer noticeTimer = new() { Interval = TimeSpan.FromSeconds(6) };

    internal FrameworkElement View { get; }

    internal CtoSidebarPanel(
        WorkspaceState workspace,
        CtoScope scope,
        Func<IReadOnlyList<string>> getWslDistributions,
        Func<ExecutionLocation, uint> machineColor,
        Action queueSave)
    {
        this.workspace = workspace;
        this.scope = scope;
        this.getWslDistributions = getWslDistributions;
        this.machineColor = machineColor;
        this.queueSave = queueSave;

        noticeLabel.TextWrapping = TextWrapping.Wrap;
        noticeLabel.Margin = new Thickness(12, 8, 12, 2);
        noticeLabel.Visibility = Visibility.Collapsed;
        noticeTimer.Tick += (_, _) => ShowNotice("");
        scope.Noticed += ShowNotice;

        var scroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Focusable = false,
            Content = list
        };
        var container = new DockPanel();
        DockPanel.SetDock(noticeLabel, Dock.Top);
        container.Children.Add(noticeLabel);
        container.Children.Add(scroll);
        View = container;
        Refresh();
    }

    internal void ShowNotice(string message)
    {
        noticeTimer.Stop();
        noticeLabel.Text = message;
        noticeLabel.Visibility = string.IsNullOrWhiteSpace(message) ? Visibility.Collapsed : Visibility.Visible;
        if (!string.IsNullOrWhiteSpace(message))
            noticeTimer.Start();
    }

    internal void Refresh()
    {
        list.Children.Clear();
        AddMachine("local", "Ce PC", Icons.Monitor, new ExecutionLocation(HostKind.Local, ""));
        foreach (var distro in getWslDistributions())
        {
            AddMachine(
                $"wsl:{distro.ToLowerInvariant()}",
                distro,
                Icons.Terminal,
                new ExecutionLocation(HostKind.Wsl, "", distro));
        }
        foreach (var connection in workspace.Connections)
        {
            AddMachine(
                $"ssh:{connection.Id:D}",
                connection.Name,
                Icons.Server,
                new ExecutionLocation(HostKind.Ssh, "", ConnectionId: connection.Id));
        }
    }

    private static bool SameMachine(ExecutionLocation machine, HostKind kind, string? distribution, Guid? connectionId) =>
        machine.Kind == kind && kind switch
        {
            HostKind.Wsl => string.Equals(machine.Distribution, distribution, StringComparison.OrdinalIgnoreCase),
            HostKind.Ssh => machine.ConnectionId == connectionId,
            _ => true
        };

    private void AddMachine(string key, string title, string icon, ExecutionLocation machine)
    {
        var projects = workspace.Projects
            .Where(project => !project.IsArchived && SameMachine(
                machine, project.Location.Kind, project.Location.Distribution, project.Location.ConnectionId))
            .ToArray();
        var folders = workspace.Cto.ExtraTargets
            .Where(target => SameMachine(machine, target.HostKind, target.Distribution, target.ConnectionId))
            .ToArray();

        var collapsedKeys = workspace.Cto.CollapsedMachineKeys;
        var collapsed = collapsedKeys.Contains(key, StringComparer.OrdinalIgnoreCase);
        var enabled = projects.Count(scope.IsEnabled) + folders.Length;
        var hasRows = projects.Length + folders.Length > 0;

        var ink = machine.Kind == HostKind.Local ? Ui.Brush(Ui.Theme.Muted) : Ui.Brush(machineColor(machine));
        list.Children.Add(BuildMachineHeader(title, icon, ink, hasRows ? collapsed : null, collapsed ? enabled : 0,
            toggle: () =>
            {
                if (collapsedKeys.RemoveAll(value => value.Equals(key, StringComparison.OrdinalIgnoreCase)) == 0)
                    collapsedKeys.Add(key);
                Refresh();
                queueSave();
            },
            add: plus =>
            {
                if (machine.Kind == HostKind.Local)
                {
                    Ui.Menu(
                        plus,
                        Ui.Item("Ajouter un dossier…", () => scope.AddFolder(), icon: Ui.StrokeIcon(Icons.Plus, 13)),
                        Ui.Item("Ajouter un dossier de projets…", () => scope.ImportProjectsFolder(), icon: Ui.StrokeIcon(Icons.Folder, 13)));
                }
                else
                {
                    scope.AddFolder(machine.ConnectionId, machine.Distribution);
                }
            }));

        if (!collapsed)
        {
            foreach (var project in projects)
                list.Children.Add(BuildProjectRow(project));
            foreach (var folder in folders)
                list.Children.Add(BuildFolderRow(folder));
        }
        list.Children.Add(new Border { Height = hasRows && !collapsed ? 8 : 2 });
    }

    /// <param name="collapsed">Null when the machine has nothing to fold.</param>
    private static FrameworkElement BuildMachineHeader(
        string title,
        string icon,
        Brush ink,
        bool? collapsed,
        int hiddenCount,
        Action toggle,
        Action<Button> add)
    {
        var row = new DockPanel { Height = 28, Background = Brushes.Transparent };

        Button plus = null!;
        plus = Ui.IconButton(Icons.Plus, () => add(plus), $"Ajouter un dossier de {title}", iconSize: 13, size: 22);
        plus.Margin = new Thickness(4, 0, 4, 0);
        DockPanel.SetDock(plus, Dock.Right);
        row.Children.Add(plus);

        if (hiddenCount > 0)
        {
            var count = Ui.Label(hiddenCount.ToString(CultureInfo.InvariantCulture), size: 11, muted: true);
            DockPanel.SetDock(count, Dock.Right);
            row.Children.Add(count);
        }

        var slot = new Border { Width = 18 };
        if (collapsed is bool folded)
        {
            var chevron = Ui.StrokeIcon(folded ? Icons.ChevronRight : Icons.ChevronDown, 11, Ui.Brush(Ui.Theme.Muted), thickness: 2);
            chevron.HorizontalAlignment = HorizontalAlignment.Left;
            slot.Child = chevron;
        }
        slot.Margin = new Thickness(6, 0, 0, 0);
        row.Children.Add(slot);

        var glyph = Ui.StrokeIcon(icon, 15, ink);
        glyph.Margin = new Thickness(0, 0, 7, 0);
        row.Children.Add(glyph);

        var name = Ui.Label(title, size: 12, bold: true);
        name.Foreground = ink;
        name.TextTrimming = TextTrimming.CharacterEllipsis;
        row.Children.Add(name);

        if (collapsed is not null)
        {
            row.Cursor = Cursors.Hand;
            row.MouseLeftButtonUp += (_, e) =>
            {
                toggle();
                e.Handled = true;
            };
        }
        return row;
    }

    private CheckBox BuildProjectRow(ProjectState project)
    {
        var enabled = scope.IsEnabled(project);
        var name = Ui.Label(project.Name, size: 12.5, muted: !enabled);
        name.TextTrimming = TextTrimming.CharacterEllipsis;
        var check = new CheckBox
        {
            IsChecked = enabled,
            Content = name,
            Height = 28,
            Padding = new Thickness(0),
            Margin = new Thickness(25, 0, 8, 0),
            ToolTip = $"{project.Location.Label(workspace.Connections)} · {project.Location.Directory}"
        };
        AutomationProperties.SetName(check, project.Name);
        check.Click += (_, _) => scope.SetEnabled(project, check.IsChecked == true);
        return check;
    }

    private DockPanel BuildFolderRow(CtoScopeTarget folder)
    {
        var row = new DockPanel
        {
            Height = 28,
            Margin = new Thickness(25, 0, 4, 0),
            Background = Brushes.Transparent,
            ToolTip = folder.DisplaySubtitle
        };
        var remove = Ui.IconButton(Icons.Close, () => scope.Remove(folder), "Retirer ce dossier", iconSize: 9, size: 22);
        DockPanel.SetDock(remove, Dock.Right);
        row.Children.Add(remove);
        var glyph = Ui.MutedIcon(Icons.Folder, 14);
        glyph.Margin = new Thickness(0, 0, 8, 0);
        row.Children.Add(glyph);
        var name = Ui.Label(folder.EffectiveLabel, size: 12.5);
        name.TextTrimming = TextTrimming.CharacterEllipsis;
        row.Children.Add(name);
        return row;
    }
}
