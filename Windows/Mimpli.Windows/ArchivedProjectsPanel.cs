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
    private readonly Func<ExecutionLocation, uint> machineColor;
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
        Func<ProjectState, Task> onRemove,
        Func<ExecutionLocation, uint> machineColor)
    {
        this.workspace = workspace;
        this.onRestore = onRestore;
        this.onRemove = onRemove;
        this.machineColor = machineColor;

        View.SetResourceReference(Panel.BackgroundProperty, Ui.KeyCanvas);
        countBadge.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);

        // Same top band as every other page; the space on the right belongs to the caption buttons.
        var title = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        title.Children.Add(Ui.Label("Projets archivés", size: 12.5, bold: true));
        countBadge.Margin = new Thickness(8, 0, 0, 0);
        title.Children.Add(countBadge);
        var headerBorder = new Border
        {
            Height = MainWindow.BandHeight,
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(16, 0, MainWindow.CaptionReserve, 0),
            Child = title
        };
        headerBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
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
            var empty = Ui.Label("Aucun projet archivé", size: 18, mono: true);
            empty.FontWeight = FontWeights.Medium;
            empty.HorizontalAlignment = HorizontalAlignment.Center;
            empty.Margin = new Thickness(0, 180, 0, 0);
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
            actions.Children.Add(Ui.Button("Restaurer", () => onRestore(captured)));
            actions.Children.Add(Ui.DangerButton("Retirer…", () => _ = onRemove(captured)));
            DockPanel.SetDock(actions, Dock.Right);
            row.Children.Add(actions);

            var info = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            var titleRow = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            titleRow.Children.Add(Ui.Label(captured.Name, size: 13.5, bold: true));

            var machineName = captured.Location.Label(workspace.Connections);
            var accentRgb = machineColor(captured.Location);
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
                var dateLabel = Ui.Label($"Archivé le {ts.ToLocalTime():d MMMM yyyy}", size: 11, muted: true);
                dateLabel.Margin = new Thickness(0, 2, 0, 0);
                info.Children.Add(dateLabel);
            }

            row.Children.Add(info);
            listStack.Children.Add(Ui.Card(row));
        }
    }
}
