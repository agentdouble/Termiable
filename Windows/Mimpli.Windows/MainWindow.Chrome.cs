using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Shell;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

// The window frame: one 36 px band shared by every page, drawn by the app instead of Windows.
internal sealed partial class MainWindow
{
    internal const double BandHeight = 36;
    /// <summary>Width kept free at the top right of a page for the caption buttons.</summary>
    internal const double CaptionReserve = 3 * 46;

    private readonly Grid chromeRoot = new();
    private readonly StackPanel bandTitle = new()
    {
        Orientation = Orientation.Horizontal,
        VerticalAlignment = VerticalAlignment.Center,
        Margin = new Thickness(6, 0, 0, 0)
    };
    private readonly StackPanel captionButtons = new()
    {
        Orientation = Orientation.Horizontal,
        HorizontalAlignment = HorizontalAlignment.Right,
        VerticalAlignment = VerticalAlignment.Top
    };
    private Button? maximizeButton;
    private Button? appMenuButton;

    private void InstallWindowChrome()
    {
        WindowChrome.SetWindowChrome(this, new WindowChrome
        {
            CaptionHeight = BandHeight,
            ResizeBorderThickness = new Thickness(6),
            GlassFrameThickness = new Thickness(-1),
            CornerRadius = new CornerRadius(0),
            UseAeroCaptionButtons = false
        });

        SourceInitialized += (_, _) =>
            HwndSource.FromHwnd(new WindowInteropHelper(this).Handle)?.AddHook(CaptionHook);
        StateChanged += (_, _) => UpdateWindowStateChrome();
        Activated += (_, _) => captionButtons.Opacity = 1;
        Deactivated += (_, _) => captionButtons.Opacity = 0.5;
        Ui.ThemeTitleBar(this);
    }

    private FrameworkElement BuildTopBand()
    {
        var band = new Border { BorderThickness = new Thickness(0, 0, 1, 1), Height = BandHeight };
        band.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        band.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var row = new DockPanel();
        var toggle = Ui.IconButton(Icons.Sidebar, ToggleSidebar, "Barre latérale (Ctrl+Shift+B)", iconSize: 17);
        toggle.Margin = new Thickness(9.5, 0, 9.5, 0);
        toggle.ContextMenuOpening += (_, e) =>
        {
            e.Handled = true;
            ShowAppMenu(toggle);
        };
        toggle.ContextMenu = new ContextMenu();
        WindowChrome.SetIsHitTestVisibleInChrome(toggle, true);
        DockPanel.SetDock(toggle, Dock.Left);
        row.Children.Add(toggle);

        appMenuButton = Ui.IconButton(DotsIcon(), () => ShowAppMenu(appMenuButton!), "Menu");
        appMenuButton.Margin = new Thickness(0, 0, 8, 0);
        WindowChrome.SetIsHitTestVisibleInChrome(appMenuButton, true);
        DockPanel.SetDock(appMenuButton, Dock.Right);
        row.Children.Add(appMenuButton);

        row.Children.Add(bandTitle);
        band.Child = row;
        return band;
    }

    internal static FrameworkElement DotsIcon(double size = 15) => Ui.StrokeIcon(Icons.More, size, thickness: 2.6);

    /// <summary>Names the machine whose projects the sidebar lists. The CTO spans machines, so it shows none.</summary>
    private void RenderBandTitle()
    {
        bandTitle.Children.Clear();
        if (activeView == WorkspaceViewKind.Cto || state.Preferences.HideSidebar)
            return;

        var isLocal = state.ActiveConnectionId is null && string.IsNullOrWhiteSpace(state.ActiveDistribution);
        var brush = isLocal ? Ui.Brush(Ui.Theme.Muted) : Ui.Brush(ActiveMachineAccentRgb());
        var icon = Ui.StrokeIcon(MachineIcon(state.ActiveConnectionId, state.ActiveDistribution), 15, brush);
        icon.Margin = new Thickness(0, 0, 7, 0);
        icon.VerticalAlignment = VerticalAlignment.Center;
        bandTitle.Children.Add(icon);

        var name = Ui.Label(ActiveMachineDisplayTitle(), size: 12.5, bold: true);
        name.Foreground = brush;
        name.TextTrimming = TextTrimming.CharacterEllipsis;
        name.MaxWidth = 220;
        bandTitle.Children.Add(name);
    }

    private static string MachineIcon(Guid? connectionId, string? distribution) =>
        connectionId.HasValue ? Icons.Server
        : string.IsNullOrWhiteSpace(distribution) ? Icons.Monitor
        : Icons.Terminal;

    private StackPanel BuildCaptionButtons()
    {
        Button Caption(string glyph, string name, string style, Action click)
        {
            var button = new Button
            {
                Content = Ui.StrokeIcon(glyph, 11, thickness: 2.1),
                Style = Ui.ShellStyle(style),
                ToolTip = name
            };
            AutomationProperties.SetName(button, name);
            WindowChrome.SetIsHitTestVisibleInChrome(button, true);
            button.Click += (_, _) => click();
            captionButtons.Children.Add(button);
            return button;
        }

        Caption(Icons.Minimize, "Réduire", "CaptionButton", () => SystemCommands.MinimizeWindow(this));
        maximizeButton = Caption(Icons.Maximize, "Agrandir", "CaptionButton", ToggleMaximized);
        Caption(Icons.CaptionClose, "Fermer", "CaptionButton.Close", Close);
        return captionButtons;
    }

    private void ToggleMaximized()
    {
        if (WindowState == WindowState.Maximized)
            SystemCommands.RestoreWindow(this);
        else
            SystemCommands.MaximizeWindow(this);
    }

    private void UpdateWindowStateChrome()
    {
        var maximized = WindowState == WindowState.Maximized;
        chromeRoot.Margin = maximized ? MaximizedInset() : new Thickness(0);
        if (maximizeButton is null)
            return;
        maximizeButton.Content = Ui.StrokeIcon(maximized ? Icons.Restore : Icons.Maximize, 11, thickness: 2.1);
        var name = maximized ? "Restaurer" : "Agrandir";
        maximizeButton.ToolTip = name;
        AutomationProperties.SetName(maximizeButton, name);
    }

    // Windows pushes the frame of a maximized window past the screen edges.
    private Thickness MaximizedInset()
    {
        var dpi = VisualTreeHelper.GetDpi(this);
        var pixels = (uint)Math.Round(dpi.PixelsPerInchX);
        var padded = GetSystemMetricsForDpi(SmCxPaddedBorder, pixels);
        var x = (GetSystemMetricsForDpi(SmCxSizeFrame, pixels) + padded) / dpi.DpiScaleX;
        var y = (GetSystemMetricsForDpi(SmCySizeFrame, pixels) + padded) / dpi.DpiScaleY;
        return new Thickness(x, y, x, y);
    }

    /// <summary>
    /// Reports the maximize button as such, so Windows 11 offers its snap layouts on hover.
    /// The button then stops receiving client mouse events, hence the hover and click handling here.
    /// </summary>
    private nint CaptionHook(nint window, int message, nint wParam, nint lParam, ref bool handled)
    {
        switch (message)
        {
            case WmNcHitTest:
                var over = IsOverMaximizeButton(lParam);
                SetMaximizeHover(over);
                if (over)
                {
                    handled = true;
                    return HtMaxButton;
                }
                break;
            case WmNcMouseLeave:
                SetMaximizeHover(false);
                break;
            case WmNcLeftButtonDown when wParam == HtMaxButton:
                handled = true;
                break;
            case WmNcLeftButtonUp when wParam == HtMaxButton:
                SetMaximizeHover(false);
                ToggleMaximized();
                handled = true;
                break;
        }
        return 0;
    }

    private bool IsOverMaximizeButton(nint lParam)
    {
        if (maximizeButton is not { IsVisible: true } button || PresentationSource.FromVisual(button) is null)
            return false;
        var point = button.PointFromScreen(new Point((short)(lParam & 0xFFFF), (short)((lParam >> 16) & 0xFFFF)));
        return point.X >= 0 && point.Y >= 0 && point.X < button.ActualWidth && point.Y < button.ActualHeight;
    }

    private void SetMaximizeHover(bool hover)
    {
        if (maximizeButton is null)
            return;
        if (hover)
            maximizeButton.SetResourceReference(BackgroundProperty, Ui.KeySelected);
        else
            maximizeButton.ClearValue(BackgroundProperty);
    }

    // -------------------------------------------------------------------------
    // Application menu
    // -------------------------------------------------------------------------

    private void ShowAppMenu(FrameworkElement target)
    {
        string Gesture(string shortcut) =>
            ShortcutFor(shortcut).GetDisplayStringForCulture(System.Globalization.CultureInfo.InvariantCulture);

        MenuItem Submenu(string title, params object[] items)
        {
            var menu = new MenuItem { Header = title };
            foreach (var item in items)
                menu.Items.Add(item);
            return menu;
        }

        MenuItem Appearance(string title, InterfaceAppearanceMode mode) => Ui.Item(title, () =>
        {
            state.Preferences.AppearanceMode = mode;
            UpdateAppearance();
            QueueSave();
        }, isChecked: state.Preferences.AppearanceMode == mode);

        var chatable = Ui.Item("Nouveau Chatable", () =>
        {
            if (active is not { } session)
                return;
            SwitchView(WorkspaceViewKind.Projects);
            OpenChatable(session, null);
        });
        chatable.IsEnabled = active is not null;

        var terminal = Submenu(
            "Terminal",
            Ui.Item("Nouvel onglet", AddTerminalTab, Gesture("New tab")),
            Ui.Item("Diviser à droite", () => Split(false), Gesture("Split right")),
            Ui.Item("Diviser en bas", () => Split(true), Gesture("Split down")),
            new Separator(),
            Ui.Item("Copier", () => ActivePane()?.Copy(), "Ctrl+Shift+C"),
            Ui.Item("Coller", () => ActivePane()?.Paste(), "Ctrl+Shift+V"),
            Ui.Item("Redémarrer le panneau", RestartPane),
            new Separator(),
            Ui.Item("Fermer le panneau", () => _ = ClosePane(), Gesture("Close pane")),
            Ui.Item("Fermer l’onglet", () => _ = CloseTab(), Gesture("Close tab")));
        terminal.IsEnabled = active is not null;

        Ui.Menu(
            target,
            Ui.Item("Nouveau terminal", NewHomeTerminal, Gesture("Quick terminal")),
            Ui.Item("Nouvelle session dans le projet", NewTerminal, Gesture("New terminal")),
            chatable,
            Ui.Item("Nouvelle fenêtre", OpenStandalone, Gesture("New window")),
            new Separator(),
            Ui.Item("Nouveau projet…", () => _ = AddProject(null, create: true)),
            Ui.Item("Ouvrir un dossier…", () => _ = AddProject(null, create: false)),
            Ui.Item("Nouvel espace…", () => NewSpaceForMachine(state.ActiveConnectionId, state.ActiveDistribution)),
            new Separator(),
            terminal,
            Submenu(
                "Apparence",
                Appearance("Système", InterfaceAppearanceMode.System),
                Appearance("Clair", InterfaceAppearanceMode.Day),
                Appearance("Sombre", InterfaceAppearanceMode.Night)),
            Ui.Item("Barre latérale", ToggleSidebar, Gesture("Sidebar"), isChecked: !state.Preferences.HideSidebar),
            new Separator(),
            Ui.Item("Projets archivés", () => SwitchView(WorkspaceViewKind.ArchivedProjects)),
            Ui.Item("Réglages", () => SwitchView(WorkspaceViewKind.Settings)),
            new Separator(),
            Ui.Item("Quitter", Close));
    }

    private const int WmNcHitTest = 0x0084;
    private const int WmNcLeftButtonDown = 0x00A1;
    private const int WmNcLeftButtonUp = 0x00A2;
    private const int WmNcMouseLeave = 0x02A2;
    private const int HtMaxButton = 9;
    private const int SmCxSizeFrame = 32;
    private const int SmCySizeFrame = 33;
    private const int SmCxPaddedBorder = 92;

    [DllImport("user32.dll")]
    private static extern int GetSystemMetricsForDpi(int index, uint dpi);
}
