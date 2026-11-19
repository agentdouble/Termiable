using System.Globalization;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using Microsoft.Win32;
using Mimpli.Windows.Terminal;
using Mimpli.Windows.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private void Settings()
    {
        var tabs = new TabControl();
        var dialog = Ui.Dialog(this, "Settings", tabs, 620);
        tabs.Items.Add(new TabItem { Header = "Personalization", Content = PersonalizationSettings(dialog) });
        tabs.Items.Add(new TabItem { Header = "Connections", Content = ConnectionSettings(dialog) });
        tabs.Items.Add(new TabItem { Header = "Shortcuts", Content = ShortcutSettings() });
        var agents = new StackPanel { Margin = new Thickness(16) };
        var browser = new CheckBox { Content = "Agent Browser", IsChecked = state.Preferences.AgentBrowser };
        browser.Click += (_, _) =>
        {
            state.Preferences.AgentBrowser = browser.IsChecked == true;
            if (!state.Preferences.AgentBrowser) browserTokens.Clear();
            QueueSave();
        };
        agents.Children.Add(browser);
        tabs.Items.Add(new TabItem { Header = "Agents", Content = agents });
        dialog.ShowDialog();
    }

    private FrameworkElement PersonalizationSettings(Window dialog)
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var theme = new ComboBox { ItemsSource = new[] { "Day", "Night" }, SelectedIndex = state.Preferences.Dark ? 1 : 0 };
        Field(panel, "Appearance", theme);
        var font = new TextBox { Text = state.Preferences.FontSize.ToString(CultureInfo.CurrentCulture) };
        Field(panel, "Terminal font size", font);
        var history = new TextBox { Text = state.Preferences.History.ToString(CultureInfo.CurrentCulture) };
        Field(panel, "History lines", history);
        var root = new TextBox { Text = state.Preferences.ProjectsRoot };
        var rootRow = new DockPanel();
        var browse = Ui.Button("Browse…", () =>
        {
            var picker = new OpenFolderDialog { InitialDirectory = Directory.Exists(root.Text) ? root.Text : ExecutionLocation.Home.Directory };
            if (picker.ShowDialog(dialog) == true) root.Text = picker.FolderName;
        });
        DockPanel.SetDock(browse, Dock.Right);
        rootRow.Children.Add(browse);
        rootRow.Children.Add(root);
        Field(panel, "Projects folder", rootRow);
        var status = new TextBlock { TextWrapping = TextWrapping.Wrap };
        panel.Children.Add(status);
        panel.Children.Add(Ui.Button("Apply", () =>
        {
            if (!double.TryParse(font.Text, out var size) || size is < 9 or > 30 ||
                !int.TryParse(history.Text, out var count) || count is < 0 or > 20000 ||
                !Path.IsPathFullyQualified(root.Text.Trim()))
            {
                status.Text = "Choose a font size from 9 to 30, 0 to 20,000 history lines and an absolute projects folder.";
                return;
            }
            state.Preferences.Dark = theme.SelectedIndex == 1;
            state.Preferences.FontSize = size;
            state.Preferences.History = count;
            state.Preferences.ProjectsRoot = root.Text.Trim();
            UpdateAppearance();
            RenderSidebar();
            if (active is not null) RenderSession();
            QueueSave();
            status.Text = "";
        }));
        panel.Children.Add(Ui.Button("Terminal appearance…", () => TerminalAppearance(dialog)));
        panel.Children.Add(Ui.Button($"Archived worktrees ({state.Archives.Count})", () => Archives(dialog)));
        return panel;
    }

    private void TerminalAppearance(Window owner)
    {
        using var engine = new TerminalEngine(70, 7, 0);
        engine.Feed("Mimpli  \u001b[1mBold\u001b[0m  \u001b[2mDim\u001b[0m\r\n\u001b[31mRed\u001b[0m  \u001b[32mGreen\u001b[0m  \u001b[34mBlue\u001b[0m  \u001b[38;2;190;138;218mRGB\u001b[0m\r\n$ "u8);
        var preview = new TerminalCanvas(engine) { Height = 114, Focusable = false, IsHitTestVisible = false };
        var panel = new StackPanel { Margin = new Thickness(16) };
        var dialog = Ui.Dialog(owner, "Terminal appearance", panel);
        var selection = new ComboBox { ItemsSource = TerminalPalette.Names, SelectedItem = state.Preferences.TerminalTheme };
        if (selection.SelectedIndex < 0) selection.SelectedIndex = 0;
        Field(panel, "Theme", selection);
        var custom = state.Preferences.CustomColors ?? TerminalPalette.Create("Mimpli", state.Preferences.Dark, null).Colors;
        var customPanel = new StackPanel();
        var background = ColorField(customPanel, "Background", custom.Background);
        var text = ColorField(customPanel, "Text", custom.Text);
        var highlight = ColorField(customPanel, "Selection", custom.Selection);
        panel.Children.Add(customPanel);
        panel.Children.Add(preview);
        TerminalColors? ChosenColors() => ParseColor(background.Text, out var bg) &&
            ParseColor(text.Text, out var fg) && ParseColor(highlight.Text, out var selected) ? new(bg, fg, selected) : null;
        void Refresh()
        {
            var selected = (string)selection.SelectedItem;
            customPanel.Visibility = selected == "Custom" ? Visibility.Visible : Visibility.Collapsed;
            preview.SetAppearance(TerminalPalette.Create(selected, state.Preferences.Dark, ChosenColors()), state.Preferences.FontSize);
        }
        selection.SelectionChanged += (_, _) => Refresh();
        background.TextChanged += (_, _) => Refresh();
        text.TextChanged += (_, _) => Refresh();
        highlight.TextChanged += (_, _) => Refresh();
        Refresh();
        Ui.AcceptCancel(panel, dialog, () => selection.SelectedItem as string != "Custom" || ChosenColors() is not null, "Apply");
        if (dialog.ShowDialog() != true) return;
        state.Preferences.TerminalTheme = (string)selection.SelectedItem;
        state.Preferences.CustomColors = ChosenColors();
        UpdateAppearance();
        QueueSave();
    }

    private static TextBox ColorField(Panel panel, string label, uint color)
    {
        var entry = new TextBox { Text = $"#{color:X6}", MaxLength = 7 };
        Field(panel, label, entry);
        return entry;
    }

    private static bool ParseColor(string value, out uint color)
    {
        color = 0;
        var hex = value.TrimStart('#');
        return hex.Length == 6 && uint.TryParse(hex, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out color);
    }

    private FrameworkElement ConnectionSettings(Window owner)
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var list = new ListBox { Height = 200, DisplayMemberPath = nameof(SshConnection.Name) };
        void Reload() => list.ItemsSource = state.Connections.ToArray();
        Reload();
        panel.Children.Add(list);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 8, 0, 0) };
        actions.Children.Add(Ui.Button("Add SSH…", () =>
        {
            if (EditConnection(owner, null) is not { } connection) return;
            state.Connections.Add(connection);
            Reload();
            QueueSave();
        }));
        actions.Children.Add(Ui.Button("Edit…", () =>
        {
            if (list.SelectedItem is not SshConnection current || EditConnection(owner, current) is not { } next) return;
            state.Connections[state.Connections.IndexOf(current)] = next;
            Reload();
            RenderSidebar();
            QueueSave();
        }));
        actions.Children.Add(Ui.Button("Remove", () =>
        {
            if (list.SelectedItem is not SshConnection selected) return;
            if (state.Projects.Any(project => project.Location.ConnectionId == selected.Id) ||
                state.Sessions.Any(session => session.Location.ConnectionId == selected.Id) ||
                state.Archives.Any(archive => archive.Worktree.Root.ConnectionId == selected.Id))
            {
                MessageBox.Show(owner, "This connection is used by a project, terminal or archived worktree.");
                return;
            }
            state.Connections.Remove(selected);
            Reload();
            QueueSave();
        }));
        panel.Children.Add(actions);
        return panel;
    }

    private static SshConnection? EditConnection(Window owner, SshConnection? original)
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var dialog = Ui.Dialog(owner, original is null ? "Add SSH connection" : "Edit SSH connection", panel);
        var name = Input("Name", original?.Name);
        var host = Input("Host or OpenSSH alias", original?.Host);
        var user = Input("User", original?.User);
        var port = Input("Port", (original?.Port ?? 22).ToString(CultureInfo.InvariantCulture));
        var identity = Input("Private key file", original?.IdentityFile);
        var root = Input("Projects folder", original?.ProjectsRoot ?? "~/Projects");
        var status = new TextBlock { TextWrapping = TextWrapping.Wrap };
        panel.Children.Add(status);
        SshConnection? result = null;
        Ui.AcceptCancel(panel, dialog, () =>
        {
            try
            {
                if (name.Text.Trim().Length == 0 || !int.TryParse(port.Text, out var number))
                    throw new InvalidOperationException("Enter a name and a valid SSH port.");
                var directory = root.Text.Trim();
                if (directory != "~" && !directory.StartsWith("~/") && !directory.StartsWith('/'))
                    throw new InvalidOperationException("Enter an absolute remote path or a path starting with ~/.");
                var edited = new SshConnection(original?.Id ?? Guid.NewGuid(), name.Text.Trim(), host.Text.Trim(), user.Text.Trim(),
                    number, identity.Text.Trim(), directory);
                edited.Arguments(false);
                result = edited;
                return true;
            }
            catch (Exception error) { status.Text = error.Message; return false; }
        }, "Save");
        return dialog.ShowDialog() == true ? result : null;

        TextBox Input(string label, string? initial)
        {
            var box = new TextBox { Text = initial ?? "" };
            Field(panel, label, box);
            return box;
        }
    }

    private void Archives(Window owner)
    {
        var panel = new StackPanel { Margin = new Thickness(14) };
        var list = new ListBox { Height = 220 };
        var message = new TextBlock { TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 6, 0, 6) };
        panel.Children.Add(list);
        panel.Children.Add(message);
        var dialog = Ui.Dialog(owner, "Archived worktrees", panel, 640);
        list.SelectionChanged += async (_, _) =>
        {
            var current = list.SelectedItem as ArchiveItem;
            message.Text = "";
            if (current is null) return;
            try
            {
                var bytes = await WorktreeService.Size(current.Archive);
                if (ReferenceEquals(list.SelectedItem, current)) message.Text = $"{bytes / 1048576.0:N1} MiB";
            }
            catch (Exception error) { if (ReferenceEquals(list.SelectedItem, current)) message.Text = error.GetBaseException().Message; }
        };
        void Refresh() => list.ItemsSource = state.Archives.Select(archive => new ArchiveItem(archive,
            $"{archive.ProjectName} · {archive.Destination.Directory}{(archive.Moved ? "" : " · Move pending")}")).ToArray();
        Refresh();
        var buttons = new StackPanel { Orientation = Orientation.Horizontal };
        buttons.Children.Add(Ui.Button("Open local folder", () =>
        {
            var path = Path.Combine(store.DirectoryPath, "Archives");
            Directory.CreateDirectory(path);
            OpenUrl(path);
        }));
        buttons.Children.Add(Ui.Button("Retry pending moves", async () =>
        {
            foreach (var archive in state.Archives.Where(archive => !archive.Moved).ToArray())
            {
                try
                {
                    var updated = await WorktreeService.Move(archive);
                    var index = state.Archives.IndexOf(archive);
                    if (index >= 0) state.Archives[index] = updated;
                }
                catch (Exception error) { message.Text = error.GetBaseException().Message; }
            }
            Refresh();
            QueueSave();
        }));
        buttons.Children.Add(Ui.Button("Empty archives…", async () =>
        {
            if (MessageBox.Show(dialog, "Delete the files in the archived worktrees? Git branches are kept.",
                    dialog.Title, MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes) return;
            foreach (var archive in state.Archives.Where(archive => archive.Moved).ToArray())
            {
                try { await WorktreeService.Remove(archive); state.Archives.Remove(archive); }
                catch (Exception error) { message.Text = error.GetBaseException().Message; }
            }
            Refresh();
            QueueSave();
        }));
        panel.Children.Add(buttons);
        dialog.ShowDialog();
    }

    private sealed record ArchiveItem(ArchivedWorktree Archive, string Text)
    {
        public override string ToString() => Text;
    }

    private FrameworkElement ShortcutSettings()
    {
        var panel = new StackPanel { Margin = new Thickness(14) };
        foreach (var shortcut in Shortcuts)
        {
            var active = ShortcutFor(shortcut.Name);
            var key = new TextBox { Text = active.GetDisplayStringForCulture(CultureInfo.InvariantCulture), IsReadOnly = true };
            key.PreviewKeyDown += (_, e) =>
            {
                var keyCode = e.Key == Key.System ? e.SystemKey : e.Key;
                if (keyCode is Key.LeftCtrl or Key.RightCtrl or Key.LeftShift or Key.RightShift or Key.LeftAlt or Key.RightAlt)
                    return;
                if (keyCode is Key.Delete or Key.Back)
                {
                    state.Preferences.Shortcuts.Remove(shortcut.Name);
                    key.Text = ShortcutFor(shortcut.Name).GetDisplayStringForCulture(CultureInfo.InvariantCulture);
                    QueueSave();
                    e.Handled = true;
                    return;
                }
                if (!Keyboard.Modifiers.HasFlag(ModifierKeys.Control) || keyCode is < Key.D0 or > Key.Z) return;
                var gesture = new KeyGesture(keyCode, Keyboard.Modifiers);
                if (Shortcuts.Any(other => other.Name != shortcut.Name && ShortcutFor(other.Name).Key == gesture.Key &&
                                           ShortcutFor(other.Name).Modifiers == gesture.Modifiers)) return;
                state.Preferences.Shortcuts[shortcut.Name] = $"{gesture.Modifiers}:{gesture.Key}";
                key.Text = gesture.GetDisplayStringForCulture(CultureInfo.InvariantCulture);
                QueueSave();
                e.Handled = true;
            };
            Field(panel, shortcut.Name, key);
        }
        return new ScrollViewer { Content = panel, MaxHeight = 560, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    }

    private sealed record Shortcut(string Name, Key Key, ModifierKeys Modifiers);

    private static readonly Shortcut[] Shortcuts =
    [
        new("New terminal", Key.N, ModifierKeys.Control | ModifierKeys.Shift),
        new("New window", Key.N, ModifierKeys.Control | ModifierKeys.Alt),
        new("New tab", Key.T, ModifierKeys.Control | ModifierKeys.Shift),
        new("Split right", Key.D, ModifierKeys.Control | ModifierKeys.Shift),
        new("Split down", Key.D, ModifierKeys.Control | ModifierKeys.Alt),
        new("Close pane", Key.K, ModifierKeys.Control | ModifierKeys.Shift),
        new("Close tab", Key.W, ModifierKeys.Control | ModifierKeys.Shift),
        new("Sidebar", Key.B, ModifierKeys.Control | ModifierKeys.Shift),
        .. Enumerable.Range(0, 9).Select(index => new Shortcut("Agent " + (index + 1), Key.D1 + index, ModifierKeys.Control | ModifierKeys.Alt))
    ];

    private KeyGesture ShortcutFor(string name)
    {
        var initial = Shortcuts.First(shortcut => shortcut.Name == name);
        if (state.Preferences.Shortcuts.TryGetValue(name, out var custom))
        {
            var values = custom.Split(':', 2);
            if (values.Length == 2 && Enum.TryParse<ModifierKeys>(values[0], out var modifiers) &&
                Enum.TryParse<Key>(values[1], out var key) && modifiers.HasFlag(ModifierKeys.Control) &&
                key is >= Key.D0 and <= Key.Z)
                return new KeyGesture(key, modifiers);
        }
        return new KeyGesture(initial.Key, initial.Modifiers);
    }

    private static void Field(Panel panel, string label, FrameworkElement control)
    {
        panel.Children.Add(new TextBlock { Text = label });
        control.MinHeight = 27;
        control.Margin = new Thickness(0, 3, 0, 10);
        panel.Children.Add(control);
    }
}
