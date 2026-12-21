using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

internal sealed class ArchivedProjectsPanel
{
    private readonly WorkspaceState workspace;
    private readonly Action<ProjectState> onRestore;
    private readonly Func<ProjectState, Task> onRemove;
    private readonly StackPanel listStack = new()
    {
        MaxWidth = 860,
        HorizontalAlignment = HorizontalAlignment.Stretch,
        Margin = new Thickness(22, 18, 22, 24)
    };
    private readonly TextBlock countBadge = new()
    {
        FontFamily = Ui.MonoFont,
        FontSize = 12,
        VerticalAlignment = VerticalAlignment.Center
    };

    internal DockPanel View { get; } = new();

    internal ArchivedProjectsPanel(
        WorkspaceState workspace,
        Action<ProjectState> onRestore,
        Func<ProjectState, Task> onRemove)
    {
        this.workspace = workspace;
        this.onRestore = onRestore;
        this.onRemove = onRemove;

        View.SetResourceReference(Panel.BackgroundProperty, Ui.KeyCanvas);
        countBadge.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);

        var headerBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(16, 9, 16, 9)
        };
        headerBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        headerBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var headerRow = new DockPanel();
        DockPanel.SetDock(countBadge, Dock.Right);
        headerRow.Children.Add(countBadge);
        headerRow.Children.Add(Ui.Label("Archived Projects", size: 14, bold: true));
        headerBorder.Child = headerRow;

        DockPanel.SetDock(headerBorder, Dock.Top);
        View.Children.Add(headerBorder);

        var scroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Content = listStack
        };
        View.Children.Add(scroll);

        Refresh();
    }

    internal void ApplyTheme() => Refresh();

    internal void Refresh()
    {
        listStack.Children.Clear();

        var archived = workspace.Projects
            .Where(static p => p.IsArchived)
            .OrderByDescending(static p => p.ArchivedAt ?? DateTimeOffset.MinValue)
            .ThenBy(static p => p.Name, StringComparer.OrdinalIgnoreCase)
            .ToList();

        countBadge.Text = archived.Count.ToString(CultureInfo.InvariantCulture);

        if (archived.Count == 0)
        {
            var empty = new StackPanel
            {
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 64, 0, 0)
            };
            var title = Ui.Label("No archived projects", size: 15, bold: true);
            title.HorizontalAlignment = HorizontalAlignment.Center;
            empty.Children.Add(title);
            var hint = Ui.Label("Archived projects stay hidden from the active sidebar and Kanban filters until restored.", size: 12.5, muted: true);
            hint.Margin = new Thickness(0, 6, 0, 0);
            hint.HorizontalAlignment = HorizontalAlignment.Center;
            empty.Children.Add(hint);
            listStack.Children.Add(empty);
            return;
        }

        foreach (var project in archived)
        {
            var captured = project;
            var row = new DockPanel();

            var actions = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                VerticalAlignment = VerticalAlignment.Center
            };
            actions.Children.Add(Ui.PrimaryButton("Restore", () => onRestore(captured), "Restore project to the active sidebar"));
            actions.Children.Add(Ui.DangerButton("Remove…", () => _ = onRemove(captured), "Remove project from Termiable"));
            DockPanel.SetDock(actions, Dock.Right);
            row.Children.Add(actions);

            var info = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            var titleRow = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            titleRow.Children.Add(Ui.Label(captured.Name, size: 13.5, bold: true));

            var machineName = captured.Location.Label(workspace.Connections);
            var accentRgb = ResolveMachineColor(captured.Location);
            var machineBadge = new Border
            {
                CornerRadius = new CornerRadius(4),
                BorderThickness = new Thickness(1),
                BorderBrush = Ui.Brush(accentRgb, 0.45),
                Background = Ui.Brush(accentRgb, 0.14),
                Padding = new Thickness(6, 1, 6, 1),
                Margin = new Thickness(8, 0, 0, 0),
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = machineName,
                    FontFamily = Ui.MonoFont,
                    FontSize = 11,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = Ui.Brush(accentRgb)
                }
            };
            titleRow.Children.Add(machineBadge);
            info.Children.Add(titleRow);

            var pathLabel = Ui.Label(captured.Location.Directory, size: 11.5, muted: true, mono: true);
            pathLabel.Margin = new Thickness(0, 3, 0, 0);
            info.Children.Add(pathLabel);

            if (captured.ArchivedAt is { } ts)
            {
                var dateLabel = Ui.Label($"Archived {ts.ToLocalTime():yyyy-MM-dd HH:mm}", size: 11, muted: true);
                dateLabel.Margin = new Thickness(0, 2, 0, 0);
                info.Children.Add(dateLabel);
            }

            row.Children.Add(info);
            listStack.Children.Add(Ui.Card(row));
        }
    }

    private uint ResolveMachineColor(ExecutionLocation location)
    {
        var isNight = Ui.Theme.IsNight;
        if (location.Kind == HostKind.Ssh && location.ConnectionId is Guid connId)
            return WorkspaceTheme.AccentForMachine(connId).Color(isNight);
        if (location.Kind == HostKind.Wsl && !string.IsNullOrWhiteSpace(location.Distribution))
        {
            var hash = Math.Abs(StringComparer.OrdinalIgnoreCase.GetHashCode(location.Distribution));
            return WorkspaceTheme.AccentForMachine(1 + (hash % 5)).Color(isNight);
        }
        return WorkspaceTheme.AccentForMachine(0).Color(isNight);
    }
}
