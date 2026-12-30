using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using Termiable.Core.Agents;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

// The 48 px rail: the CTO, then every machine, then usage and settings at the bottom.
internal sealed partial class MainWindow
{
    internal uint MachineColor(Guid? connectionId, string? distribution) => MachineColors.For(
        Ui.Theme,
        connectionId,
        distribution,
        state.Connections.Select(static connection => connection.Id).ToArray(),
        GetKnownWslDistributions());

    internal uint MachineColor(ExecutionLocation location) => MachineColor(
        location.Kind == HostKind.Ssh ? location.ConnectionId : null,
        location.Kind == HostKind.Wsl ? location.Distribution : null);

    private uint ActiveMachineAccentRgb() => MachineColor(state.ActiveConnectionId, state.ActiveDistribution);

    private void RenderRail()
    {
        railTopStack.Children.Clear();
        railBottomStack.Children.Clear();
        RenderBandTitle();

        var running = ctoWorkerManager?.RunningCount ?? 0;
        railTopStack.Children.Add(BuildNavRailButton(
            Icons.Cto,
            iconSize: 19,
            running > 0 ? $"CTO · {running} worker{(running > 1 ? "s" : "")} en cours" : "CTO",
            isActive: activeView == WorkspaceViewKind.Cto,
            onClick: () => SwitchView(WorkspaceViewKind.Cto)));
        railTopStack.Children.Add(BuildRailDivider());

        var onProjects = activeView == WorkspaceViewKind.Projects;
        railTopStack.Children.Add(BuildMachineRailButton(
            "Ce PC",
            connectionId: null,
            distribution: null,
            isActive: onProjects && state.ActiveConnectionId is null && string.IsNullOrWhiteSpace(state.ActiveDistribution)));

        var wslInfo = GetDiscoveredWslInfo()
            .GroupBy(static info => info.Name, StringComparer.OrdinalIgnoreCase)
            .ToDictionary(static group => group.Key, static group => group.First(), StringComparer.OrdinalIgnoreCase);
        foreach (var distro in GetKnownWslDistributions())
        {
            railTopStack.Children.Add(BuildMachineRailButton(
                wslInfo.TryGetValue(distro, out var info) ? $"{distro} · WSL {info.Version}" : $"{distro} · WSL",
                connectionId: null,
                distribution: distro,
                isActive: onProjects && state.ActiveConnectionId is null &&
                          string.Equals(state.ActiveDistribution, distro, StringComparison.OrdinalIgnoreCase)));
        }

        foreach (var connection in state.Connections)
        {
            railTopStack.Children.Add(BuildMachineRailButton(
                $"{connection.Name} · {(connection.User.Length > 0 ? connection.User + "@" : "")}{connection.Host}",
                connection.Id,
                distribution: null,
                isActive: onProjects && state.ActiveConnectionId == connection.Id));
        }

        foreach (var agent in SessionAgentKindExtensions.UsageProviders)
        {
            if (!usageMeters.TryGetValue(agent, out var meter))
                continue;
            Detach(meter.Host);
            railBottomStack.Children.Add(meter.Host);
        }
        railBottomStack.Children.Add(BuildRailDivider());
        railBottomStack.Children.Add(BuildNavRailButton(
            Icons.Gear,
            iconSize: 18,
            "Réglages",
            isActive: activeView is WorkspaceViewKind.Settings or WorkspaceViewKind.ArchivedProjects,
            onClick: () => SwitchView(WorkspaceViewKind.Settings)));
    }

    private FrameworkElement BuildMachineRailButton(string tooltip, Guid? connectionId, string? distribution, bool isActive)
    {
        void Select() => SelectMachine(connectionId, distribution);

        var menu = new ContextMenu();
        menu.Items.Add(Ui.Item("Nouveau terminal…", () =>
        {
            Select();
            _ = ChooseTerminal(null, connectionId, distribution);
        }));
        menu.Items.Add(new Separator());
        menu.Items.Add(Ui.Item("Nouveau projet…", () =>
        {
            Select();
            _ = AddProject(null, create: true, connectionId, distribution);
        }));
        menu.Items.Add(Ui.Item("Ouvrir un dossier…", () =>
        {
            Select();
            _ = AddProject(null, create: false, connectionId, distribution);
        }));
        menu.Items.Add(Ui.Item("Nouvel espace…", () =>
        {
            Select();
            NewSpaceForMachine(connectionId, distribution);
        }));

        var icon = MachineIcon(connectionId, distribution);
        if (connectionId is null && string.IsNullOrWhiteSpace(distribution))
            return BuildNavRailButton(icon, iconSize: 19, tooltip, isActive, Select, menu);

        // A remote machine wears its colour: a light wash at rest, the plain colour when open.
        var accent = MachineColor(connectionId, distribution);
        var night = Ui.Theme.IsNight;
        var ink = Ui.Brush(isActive ? (night ? 0x0D0F14u : 0xFFFFFFu) : accent);
        var name = connectionId is Guid id
            ? state.Connections.FirstOrDefault(connection => connection.Id == id)?.Name
            : distribution;

        var content = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var glyph = Ui.StrokeIcon(icon, 11, ink, thickness: 2.2);
        glyph.HorizontalAlignment = HorizontalAlignment.Center;
        content.Children.Add(glyph);
        content.Children.Add(new TextBlock
        {
            Text = WorkspaceTheme.Monogram(name),
            FontFamily = Ui.MonoFont,
            FontSize = 10.5,
            LineHeight = 12,
            LineStackingStrategy = LineStackingStrategy.BlockLineHeight,
            FontWeight = FontWeights.Bold,
            Foreground = ink,
            HorizontalAlignment = HorizontalAlignment.Center
        });

        Border Tile(double fill, double line) => new()
        {
            Background = Ui.Brush(accent, fill),
            BorderBrush = Ui.Brush(accent, line)
        };
        var rest = isActive ? Tile(1, 0) : Tile(night ? 0.14 : 0.11, night ? 0.36 : 0.32);
        var hover = isActive ? rest : Tile(night ? 0.22 : 0.18, night ? 0.5 : 0.45);
        return WrapRailSlot(content, rest, hover, accent, isActive, tooltip, Select, menu);
    }

    private static FrameworkElement BuildNavRailButton(
        string icon,
        double iconSize,
        string tooltip,
        bool isActive,
        Action onClick,
        ContextMenu? menu = null)
    {
        var glyph = Ui.StrokeIcon(icon, iconSize, Ui.Brush(isActive ? Ui.Theme.Accent : Ui.Theme.Muted));
        var clear = new Border { Background = Brushes.Transparent, BorderBrush = Brushes.Transparent };
        var current = new Border { Background = Ui.Brush(Ui.Theme.Canvas), BorderBrush = Ui.Brush(Ui.Theme.Border) };
        var hovered = new Border
        {
            Background = Ui.Brush(Ui.Theme.Text, Ui.Theme.IsNight ? 0.075 : 0.055),
            BorderBrush = Brushes.Transparent
        };
        return WrapRailSlot(
            glyph,
            isActive ? current : clear,
            isActive ? current : hovered,
            Ui.Theme.Spark,
            isActive,
            tooltip,
            onClick,
            menu);
    }

    /// <param name="rest">Carries the background and border of the tile at rest.</param>
    /// <param name="hover">Same, under the pointer.</param>
    private static FrameworkElement WrapRailSlot(
        FrameworkElement content,
        Border rest,
        Border hover,
        uint markRgb,
        bool isActive,
        string tooltip,
        Action onClick,
        ContextMenu? menu)
    {
        content.HorizontalAlignment = HorizontalAlignment.Center;
        content.VerticalAlignment = VerticalAlignment.Center;
        var tile = new Border
        {
            Width = 34,
            Height = 34,
            CornerRadius = new CornerRadius(6),
            // A plain fill takes no border: one in the same colour leaves a seam in the corners.
            BorderThickness = new Thickness(rest.BorderBrush is SolidColorBrush { Color.A: 0 } ? 0 : 1),
            Background = rest.Background,
            BorderBrush = rest.BorderBrush,
            HorizontalAlignment = HorizontalAlignment.Center,
            Child = content
        };
        var mark = new Border
        {
            Width = 2.5,
            Height = 16,
            CornerRadius = new CornerRadius(0, 1.25, 1.25, 0),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center,
            Background = Ui.Brush(markRgb),
            Visibility = isActive ? Visibility.Visible : Visibility.Collapsed
        };

        var face = new Grid { Width = 47, Background = Brushes.Transparent };
        face.Children.Add(mark);
        face.Children.Add(tile);

        var button = new Button
        {
            Content = face,
            Height = 40,
            Padding = new Thickness(0),
            Cursor = Cursors.Hand,
            ToolTip = tooltip,
            ContextMenu = menu,
            Template = BareTemplate,
            FocusVisualStyle = Ui.ShellStyle("FocusVisual")
        };
        ToolTipService.SetPlacement(button, System.Windows.Controls.Primitives.PlacementMode.Right);
        AutomationProperties.SetName(button, tooltip);
        AutomationProperties.SetItemStatus(button, isActive ? Ui.SelectedTabStatus : "");
        button.Click += (_, _) => onClick();
        button.MouseEnter += (_, _) =>
        {
            tile.Background = hover.Background;
            tile.BorderBrush = hover.BorderBrush;
        };
        button.MouseLeave += (_, _) =>
        {
            tile.Background = rest.Background;
            tile.BorderBrush = rest.BorderBrush;
        };
        return button;
    }

    /// <summary>A real button, for the keyboard and screen readers, that draws nothing of its own.</summary>
    private static readonly ControlTemplate BareTemplate = new(typeof(Button))
    {
        VisualTree = new FrameworkElementFactory(typeof(ContentPresenter))
    };

    private static Border BuildRailDivider()
    {
        var line = new Border { Height = 1, Width = 24, Margin = new Thickness(0, 6, 0, 6) };
        line.SetResourceReference(Border.BackgroundProperty, Ui.KeyBorder);
        return line;
    }
}
