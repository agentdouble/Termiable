using System.Globalization;
using System.IO;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using Microsoft.Win32;
using Mimpli.Windows.SoftwareFactory;
using Mimpli.Windows.Terminal;
using Termiable.Core.Agents;
using Termiable.Core.Control;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Terminal;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private SoftwareFactorySettingsView? settingsSfView;

    private FrameworkElement BuildInlineSettingsView(int? selectTabIndex = null)
    {
        var outer = new DockPanel();
        outer.SetResourceReference(Panel.BackgroundProperty, Ui.KeyCanvas);

        var headerBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(16, 9, 16, 9)
        };
        headerBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        headerBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var headerRow = new DockPanel();
        var doneBtn = Ui.Button("Back to Projects", () => SwitchView(WorkspaceViewKind.Projects));
        DockPanel.SetDock(doneBtn, Dock.Right);
        headerRow.Children.Add(doneBtn);
        headerRow.Children.Add(Ui.Label("Settings", size: 14, bold: true));
        headerBorder.Child = headerRow;
        DockPanel.SetDock(headerBorder, Dock.Top);
        outer.Children.Add(headerBorder);

        var tabs = new TabControl();
        tabs.Items.Add(new TabItem { Header = "Personalization", Content = BuildPersonalizationSettings() });
        tabs.Items.Add(new TabItem { Header = "Connections", Content = BuildConnectionSettings() });
        tabs.Items.Add(new TabItem { Header = "Shortcuts", Content = BuildShortcutSettings() });
        tabs.Items.Add(new TabItem { Header = "Agents", Content = BuildAgentsSettings() });

        settingsSfView = new SoftwareFactorySettingsView(
            owner: this,
            workspace: state,
            getWslDistributions: GetKnownWslDistributions,
            showMachinePicker: true);
        tabs.Items.Add(new TabItem { Header = "SoftwareFactory", Content = settingsSfView.View });

        if (selectTabIndex is int idx && idx >= 0 && idx < tabs.Items.Count)
            tabs.SelectedIndex = idx;

        outer.Children.Add(tabs);
        return outer;
    }

    private sealed record AppearanceChoice(InterfaceAppearanceMode Mode, string Label)
    {
        public override string ToString() => Label;
    }

    private FrameworkElement BuildPersonalizationSettings()
    {
        var scroll = new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        var panel = new StackPanel { MaxWidth = 680, Margin = new Thickness(20, 16, 20, 24), HorizontalAlignment = HorizontalAlignment.Left };

        // Appearance card
        var appearanceStack = new StackPanel();
        appearanceStack.Children.Add(Ui.Label("Interface Appearance", size: 14, bold: true));

        var modeChoices = new[]
        {
            new AppearanceChoice(InterfaceAppearanceMode.System, "System (Follow Windows Dark / Light)"),
            new AppearanceChoice(InterfaceAppearanceMode.Night, "Night (Mistral Obsidian)"),
            new AppearanceChoice(InterfaceAppearanceMode.Day, "Day (Mistral Ivory)")
        };
        var modeCombo = new ComboBox { ItemsSource = modeChoices, MinWidth = 320, Margin = new Thickness(0, 6, 0, 10) };
        modeCombo.SelectedItem = modeChoices.FirstOrDefault(c => c.Mode == state.Preferences.AppearanceMode) ?? modeChoices[1];
        modeCombo.SelectionChanged += (_, _) =>
        {
            if (modeCombo.SelectedItem is not AppearanceChoice chosen)
                return;
            state.Preferences.AppearanceMode = chosen.Mode;
            UpdateAppearance();
            QueueSave();
        };
        Field(appearanceStack, "Mode", modeCombo);

        var termBtnRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 4, 0, 0) };
        termBtnRow.Children.Add(Ui.Button("Terminal Palette & Preview…", () => ShowTerminalAppearanceDialog(this)));
        termBtnRow.Children.Add(Ui.Button($"Archived Worktrees ({state.Archives.Count})…", () => ShowArchivesDialog(this)));
        appearanceStack.Children.Add(termBtnRow);
        panel.Children.Add(Ui.Card(appearanceStack));

        // Terminal & Workspace card
        var termStack = new StackPanel();
        termStack.Children.Add(Ui.Label("Terminal & Projects", size: 14, bold: true));

        var font = new TextBox { Text = state.Preferences.FontSize.ToString(CultureInfo.InvariantCulture), Width = 140, HorizontalAlignment = HorizontalAlignment.Left };
        Field(termStack, "Terminal font size (9–30)", font);

        var history = new TextBox { Text = state.Preferences.History.ToString(CultureInfo.InvariantCulture), Width = 140, HorizontalAlignment = HorizontalAlignment.Left };
        Field(termStack, "Scrollback history lines (0–20000)", history);

        var root = new TextBox { Text = state.Preferences.ProjectsRoot, MinWidth = 360 };
        var rootRow = new DockPanel();
        var browse = Ui.Button("Browse…", () =>
        {
            var picker = new OpenFolderDialog
            {
                InitialDirectory = Directory.Exists(root.Text) ? root.Text : ExecutionLocation.Home.Directory
            };
            if (picker.ShowDialog(this) == true)
                root.Text = picker.FolderName;
        });
        browse.Margin = new Thickness(8, 0, 0, 0);
        DockPanel.SetDock(browse, Dock.Right);
        rootRow.Children.Add(browse);
        rootRow.Children.Add(root);
        Field(termStack, "Default local projects folder", rootRow);

        var status = Ui.Label("", size: 12);
        status.TextWrapping = TextWrapping.Wrap;
        status.Margin = new Thickness(0, 0, 0, 8);
        termStack.Children.Add(status);

        termStack.Children.Add(Ui.PrimaryButton("Apply", () =>
        {
            if (!double.TryParse(font.Text, NumberStyles.Float, CultureInfo.InvariantCulture, out var size) &&
                !double.TryParse(font.Text, NumberStyles.Float, CultureInfo.CurrentCulture, out size) ||
                size is < 9 or > 30 ||
                !int.TryParse(history.Text, NumberStyles.Integer, CultureInfo.InvariantCulture, out var count) ||
                count is < 0 or > 20000 ||
                !Path.IsPathFullyQualified(root.Text.Trim()))
            {
                status.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
                status.Text = "Enter a font size from 9 to 30, 0 to 20,000 history lines, and an absolute projects folder.";
                return;
            }

            state.Preferences.FontSize = size;
            state.Preferences.History = count;
            state.Preferences.ProjectsRoot = root.Text.Trim();
            UpdateAppearance();
            QueueSave();
            status.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAccent);
            status.Text = "Preferences saved.";
        }));

        panel.Children.Add(Ui.Card(termStack));
        scroll.Content = panel;
        return scroll;
    }

    private void ShowTerminalAppearanceDialog(Window owner)
    {
        using var engine = new TerminalEngine(72, 7, 0);
        engine.Feed("Termiable  \u001b[1mBold\u001b[0m  \u001b[3mItalic\u001b[0m  \u001b[4:3mCurly\u001b[0m\r\n\u001b[31mRed\u001b[0m  \u001b[32mGreen\u001b[0m  \u001b[34mBlue\u001b[0m  \u001b[38;2;255;130;4mMistral\u001b[0m\r\n╭──────────────╮\r\n│ $ agy        │\r\n╰──────────────╯"u8);

        var preview = new TerminalCanvas(engine) { Height = 126, Focusable = false, IsHitTestVisible = false, Margin = new Thickness(0, 6, 0, 12) };
        var panel = new StackPanel { Margin = new Thickness(16) };
        var dialog = Ui.Dialog(owner, "Terminal Palette", panel, width: 520);

        var selection = new ComboBox { ItemsSource = TerminalPalette.Names, SelectedItem = state.Preferences.TerminalTheme };
        if (selection.SelectedIndex < 0)
            selection.SelectedIndex = 0;
        Field(panel, "Palette", selection);

        var custom = state.Preferences.CustomColors ?? TerminalPalette.Create("Termiable", state.Preferences.EffectiveDark, null).Colors;
        var customPanel = new StackPanel();
        var background = ColorField(customPanel, "Background (#RRGGBB)", custom.Background);
        var text = ColorField(customPanel, "Text (#RRGGBB)", custom.Text);
        var highlight = ColorField(customPanel, "Selection (#RRGGBB)", custom.Selection);
        panel.Children.Add(customPanel);
        panel.Children.Add(preview);

        TerminalColors? ChosenColors() =>
            ParseColor(background.Text, out var bg) &&
            ParseColor(text.Text, out var fg) &&
            ParseColor(highlight.Text, out var selected)
                ? new TerminalColors(bg, fg, selected)
                : null;

        void Refresh()
        {
            var selected = (string)selection.SelectedItem;
            customPanel.Visibility = selected == "Custom" ? Visibility.Visible : Visibility.Collapsed;
            preview.SetAppearance(TerminalPalette.Create(selected, state.Preferences.EffectiveDark, ChosenColors()), state.Preferences.FontSize);
        }

        selection.SelectionChanged += (_, _) => Refresh();
        background.TextChanged += (_, _) => Refresh();
        text.TextChanged += (_, _) => Refresh();
        highlight.TextChanged += (_, _) => Refresh();
        Refresh();

        Ui.AcceptCancel(panel, dialog, () => selection.SelectedItem as string != "Custom" || ChosenColors() is not null, "Apply");
        if (dialog.ShowDialog() != true)
            return;

        state.Preferences.TerminalTheme = (string)selection.SelectedItem;
        state.Preferences.CustomColors = ChosenColors();
        UpdateAppearance();
        QueueSave();
    }

    private static TextBox ColorField(Panel panel, string label, uint color)
    {
        var entry = new TextBox { Text = $"#{color:X6}", MaxLength = 7, FontFamily = Ui.MonoFont };
        Field(panel, label, entry);
        return entry;
    }

    private static bool ParseColor(string value, out uint color)
    {
        color = 0;
        var hex = value.Trim().TrimStart('#');
        return hex.Length == 6 && uint.TryParse(hex, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out color);
    }

    private FrameworkElement BuildConnectionSettings()
    {
        var panel = new StackPanel { MaxWidth = 680, Margin = new Thickness(20, 16, 20, 24), HorizontalAlignment = HorizontalAlignment.Left };
        var cardStack = new StackPanel();
        cardStack.Children.Add(Ui.Label("SSH Remote Machines", size: 14, bold: true));

        var list = new ListBox { Height = 220, Margin = new Thickness(0, 10, 0, 10) };
        var errorText = Ui.Label("", size: 12);
        errorText.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);

        void Reload()
        {
            list.ItemsSource = state.Connections
                .Select(static c => new ConnectionListItem(c, $"{c.Name} · {(c.User.Length > 0 ? c.User + "@" : "")}{c.Host}:{c.Port} · {c.ProjectsRoot}"))
                .ToArray();
        }
        Reload();
        cardStack.Children.Add(list);
        cardStack.Children.Add(errorText);

        var actions = new StackPanel { Orientation = Orientation.Horizontal };
        actions.Children.Add(Ui.PrimaryButton("Add SSH…", () =>
        {
            errorText.Text = "";
            if (EditConnection(this, null) is not { } connection)
                return;
            state.Connections.Add(connection);
            Reload();
            RenderRail();
            kanbanPanel?.RefreshMachinesAndReload();
            softwareFactoryPanel?.RefreshMachinesAndReload();
            QueueSave();
        }));
        actions.Children.Add(Ui.Button("Edit…", () =>
        {
            errorText.Text = "";
            if (list.SelectedItem is not ConnectionListItem item || EditConnection(this, item.Connection) is not { } next)
                return;
            var idx = state.Connections.IndexOf(item.Connection);
            if (idx >= 0)
                state.Connections[idx] = next;
            SshSessions.InvalidatePrepared(item.Connection);
            Reload();
            RenderRail();
            RenderSidebar();
            kanbanPanel?.RefreshMachinesAndReload();
            softwareFactoryPanel?.RefreshMachinesAndReload();
            QueueSave();
        }));
        actions.Children.Add(Ui.DangerButton("Remove", () =>
        {
            errorText.Text = "";
            if (list.SelectedItem is not ConnectionListItem item)
                return;
            var selected = item.Connection;
            if (state.Projects.Any(project => project.Location.ConnectionId == selected.Id) ||
                state.Sessions.Any(session => session.Location.ConnectionId == selected.Id) ||
                state.Archives.Any(archive => archive.Worktree.Root.ConnectionId == selected.Id))
            {
                errorText.Text = "This SSH connection is still referenced by a project, terminal, or archived worktree.";
                return;
            }
            state.Connections.Remove(selected);
            if (state.ActiveConnectionId == selected.Id)
                state.ActiveConnectionId = null;
            Reload();
            RenderRail();
            RenderSidebar();
            kanbanPanel?.RefreshMachinesAndReload();
            softwareFactoryPanel?.RefreshMachinesAndReload();
            QueueSave();
        }));
        cardStack.Children.Add(actions);

        panel.Children.Add(Ui.Card(cardStack));
        return new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Content = panel };
    }

    private sealed record ConnectionListItem(SshConnection Connection, string Display)
    {
        public override string ToString() => Display;
    }

    private static SshConnection? EditConnection(Window owner, SshConnection? original)
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var dialog = Ui.Dialog(owner, original is null ? "Add SSH Connection" : "Edit SSH Connection", panel, width: 480);

        var name = Input("Display name", original?.Name);
        var host = Input("Host or OpenSSH alias", original?.Host);
        var user = Input("User (optional if defined in ~/.ssh/config)", original?.User);
        var port = Input("Port", (original?.Port ?? 22).ToString(CultureInfo.InvariantCulture));
        var identity = Input("Private key file (optional)", original?.IdentityFile);
        var root = Input("Remote projects folder", original?.ProjectsRoot ?? "~/Projects");

        var status = Ui.Label("", size: 12);
        status.TextWrapping = TextWrapping.Wrap;
        status.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
        panel.Children.Add(status);

        SshConnection? result = null;
        Ui.AcceptCancel(panel, dialog, () =>
        {
            try
            {
                if (name.Text.Trim().Length == 0 || !int.TryParse(port.Text, NumberStyles.Integer, CultureInfo.InvariantCulture, out var number))
                    throw new InvalidOperationException("Enter a name and a valid SSH port.");
                var directory = root.Text.Trim();
                if (directory != "~" && !directory.StartsWith("~/", StringComparison.Ordinal) && !directory.StartsWith('/'))
                    throw new InvalidOperationException("Enter an absolute remote path or a path starting with ~/.");
                var edited = new SshConnection(
                    original?.Id ?? Guid.NewGuid(),
                    name.Text.Trim(),
                    host.Text.Trim(),
                    user.Text.Trim(),
                    number,
                    identity.Text.Trim(),
                    directory);
                _ = edited.Arguments(false);
                result = edited;
                return true;
            }
            catch (Exception error)
            {
                status.Text = error.Message;
                return false;
            }
        }, "Save");

        return dialog.ShowDialog() == true ? result : null;

        TextBox Input(string label, string? initial)
        {
            var box = new TextBox { Text = initial ?? "" };
            Field(panel, label, box);
            return box;
        }
    }

    private void ShowArchivesDialog(Window owner)
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var list = new ListBox { Height = 230 };
        var message = Ui.Label("", size: 12, muted: true);
        message.TextWrapping = TextWrapping.Wrap;
        message.Margin = new Thickness(0, 6, 0, 8);

        panel.Children.Add(list);
        panel.Children.Add(message);
        var dialog = Ui.Dialog(owner, "Archived Worktrees", panel, 640);

        list.SelectionChanged += async (_, _) =>
        {
            var current = list.SelectedItem as ArchiveItem;
            message.Text = "";
            if (current is null)
                return;
            try
            {
                var bytes = await WorktreeService.Size(current.Archive);
                if (ReferenceEquals(list.SelectedItem, current))
                    message.Text = $"{bytes / 1048576.0:N1} MiB · Branch {current.Archive.Worktree.Branch}";
            }
            catch (Exception error)
            {
                if (ReferenceEquals(list.SelectedItem, current))
                    message.Text = error.GetBaseException().Message;
            }
        };

        void Refresh() =>
            list.ItemsSource = state.Archives.Select(static archive => new ArchiveItem(
                archive,
                $"{archive.ProjectName} · {archive.Destination.Directory}{(archive.Moved ? "" : " · Move pending")}")).ToArray();

        Refresh();

        var buttons = new StackPanel { Orientation = Orientation.Horizontal };
        buttons.Children.Add(Ui.Button("Open Local Folder", () =>
        {
            var path = Path.Combine(store.DirectoryPath, "Archives");
            Directory.CreateDirectory(path);
            OpenUrl(path);
        }));
        buttons.Children.Add(Ui.Button("Retry Pending Moves", async () =>
        {
            foreach (var archive in state.Archives.Where(static archive => !archive.Moved).ToArray())
            {
                try
                {
                    var updated = await WorktreeService.Move(archive);
                    var index = state.Archives.IndexOf(archive);
                    if (index >= 0)
                        state.Archives[index] = updated;
                }
                catch (Exception error)
                {
                    message.Text = error.GetBaseException().Message;
                }
            }
            Refresh();
            QueueSave();
        }));
        buttons.Children.Add(Ui.DangerButton("Empty Archives…", async () =>
        {
            if (!Ui.Confirm(dialog, "Empty Archives", "Delete files in archived worktrees? Git branches are preserved.", "Empty", destructive: true))
                return;
            foreach (var archive in state.Archives.Where(static archive => archive.Moved).ToArray())
            {
                try
                {
                    await WorktreeService.Remove(archive);
                    state.Archives.Remove(archive);
                }
                catch (Exception error)
                {
                    message.Text = error.GetBaseException().Message;
                }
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

    private FrameworkElement BuildShortcutSettings()
    {
        var panel = new StackPanel { MaxWidth = 680, Margin = new Thickness(20, 16, 20, 24), HorizontalAlignment = HorizontalAlignment.Left };
        var cardStack = new StackPanel();
        cardStack.Children.Add(Ui.Label("Keyboard Shortcuts", size: 14, bold: true));
        var sub = Ui.Label("Focus a field and press a Ctrl shortcut to rebind, or Backspace/Delete to reset.", size: 12, muted: true);
        sub.Margin = new Thickness(0, 4, 0, 12);
        cardStack.Children.Add(sub);

        foreach (var shortcut in Shortcuts)
        {
            var captured = shortcut;
            var activeGesture = ShortcutFor(captured.Name);
            var keyBox = new TextBox
            {
                Text = activeGesture.GetDisplayStringForCulture(CultureInfo.InvariantCulture),
                IsReadOnly = true,
                FontFamily = Ui.MonoFont,
                Width = 220
            };
            keyBox.PreviewKeyDown += (_, e) =>
            {
                var keyCode = e.Key == Key.System ? e.SystemKey : e.Key;
                if (keyCode is Key.LeftCtrl or Key.RightCtrl or Key.LeftShift or Key.RightShift or Key.LeftAlt or Key.RightAlt)
                    return;
                if (keyCode is Key.Delete or Key.Back)
                {
                    state.Preferences.Shortcuts.Remove(captured.Name);
                    keyBox.Text = ShortcutFor(captured.Name).GetDisplayStringForCulture(CultureInfo.InvariantCulture);
                    QueueSave();
                    e.Handled = true;
                    return;
                }
                if (!Keyboard.Modifiers.HasFlag(ModifierKeys.Control) || keyCode is < Key.D0 or > Key.Z)
                    return;
                var gesture = new KeyGesture(keyCode, Keyboard.Modifiers);
                if (Shortcuts.Any(other =>
                        other.Name != captured.Name &&
                        ShortcutFor(other.Name).Key == gesture.Key &&
                        ShortcutFor(other.Name).Modifiers == gesture.Modifiers))
                {
                    return;
                }
                state.Preferences.Shortcuts[captured.Name] = $"{gesture.Modifiers}:{gesture.Key}";
                keyBox.Text = gesture.GetDisplayStringForCulture(CultureInfo.InvariantCulture);
                QueueSave();
                e.Handled = true;
            };

            var row = new DockPanel { Margin = new Thickness(0, 0, 0, 6) };
            DockPanel.SetDock(keyBox, Dock.Right);
            row.Children.Add(keyBox);
            row.Children.Add(Ui.Label(captured.Name, size: 12.5));
            cardStack.Children.Add(row);
        }

        panel.Children.Add(Ui.Card(cardStack));
        return new ScrollViewer { Content = panel, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    }

    private FrameworkElement BuildAgentsSettings()
    {
        var panel = new StackPanel { MaxWidth = 680, Margin = new Thickness(20, 16, 20, 24), HorizontalAlignment = HorizontalAlignment.Left };

        // 1. Agent Browser
        var browserStack = new StackPanel();
        browserStack.Children.Add(Ui.Label("Integrated Agent Browser", size: 14, bold: true));
        var browserCheck = new CheckBox
        {
            Content = "Expose WebView2 Agent Browser MCP tools (mimpli_browser) to terminal agents",
            IsChecked = state.Preferences.AgentBrowser,
            Margin = new Thickness(0, 8, 0, 4)
        };
        browserCheck.Click += (_, _) =>
        {
            state.Preferences.AgentBrowser = browserCheck.IsChecked == true;
            if (!state.Preferences.AgentBrowser)
            {
                browserTokens.Clear();
                BrowserAgentLaunch.CleanupStale(store.DirectoryPath, activePaneIds: null);
            }
            QueueSave();
        };
        browserStack.Children.Add(browserCheck);
        panel.Children.Add(Ui.Card(browserStack));

        // 2. Password for Agents
        var pfaStack = new StackPanel();
        pfaStack.Children.Add(Ui.Label("Password for Agents Companion", size: 14, bold: true));
        var pfaStatus = Ui.Label(
            PasswordBrokerClient.IsAvailable() ? "Companion pipe detected." : "Companion pipe not currently active.",
            size: 12,
            muted: true,
            mono: true);
        pfaStatus.Margin = new Thickness(0, 6, 0, 8);
        pfaStack.Children.Add(pfaStatus);

        var pfaBtn = Ui.Button("Check / Connect Companion", async () =>
        {
            try
            {
                var reply = await PasswordBrokerClient.SendAsync("state");
                var paired = reply.TryGetProperty("paired", out var pEl) && pEl.ValueKind == JsonValueKind.True;
                pfaStatus.Text = paired ? "Connected & paired (protocol v1)." : "Companion reachable — click 🔑 in a Chrome tab to pair.";
            }
            catch (Exception ex)
            {
                pfaStatus.Text = ex.GetBaseException().Message;
            }
        });
        pfaBtn.HorizontalAlignment = HorizontalAlignment.Left;
        pfaStack.Children.Add(pfaBtn);
        panel.Children.Add(Ui.Card(pfaStack));

        // 3. Bundled Skill Installation
        var skillsStack = new StackPanel();
        skillsStack.Children.Add(Ui.Label("Bundled CLI Skill (Codex & Claude Code)", size: 14, bold: true));
        var skillsSummary = Ui.Label("", size: 12, muted: true, mono: true);
        skillsSummary.TextWrapping = TextWrapping.Wrap;
        skillsSummary.Margin = new Thickness(0, 6, 0, 8);

        void RefreshSkillsStatusText()
        {
            if (skillInstaller is null || !File.Exists(skillInstaller.SkillsStatusPath))
            {
                skillsSummary.Text = "Bundled mimpli skill is enrolled automatically for primary profiles.";
                return;
            }
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllBytes(skillInstaller.SkillsStatusPath));
                if (doc.RootElement.TryGetProperty("skills", out var arr) && arr.ValueKind == JsonValueKind.Array)
                {
                    var lines = arr.EnumerateArray()
                        .Select(static item =>
                            $"{(item.TryGetProperty("host", out var h) ? h.GetString() : "Local")} · " +
                            $"{(item.TryGetProperty("agent", out var a) ? a.GetString() : "")} → " +
                            $"{(item.TryGetProperty("state", out var s) ? s.GetString() : "")} " +
                            $"({(item.TryGetProperty("path", out var p) ? p.GetString() : "")})")
                        .ToArray();
                    skillsSummary.Text = lines.Length > 0 ? string.Join("\n", lines) : "No skills recorded yet.";
                }
            }
            catch (Exception ex)
            {
                skillsSummary.Text = ex.GetBaseException().Message;
            }
        }
        RefreshSkillsStatusText();
        skillsStack.Children.Add(skillsSummary);

        var enrollBtn = Ui.Button("Verify / Reinstall Skill", async () =>
        {
            if (skillInstaller is null)
                return;
            await skillInstaller.EnrollAsync(ExecutionLocation.Home, force: true);
            foreach (var distro in GetKnownWslDistributions())
                await skillInstaller.EnrollAsync(new ExecutionLocation(HostKind.Wsl, "~", distro), force: true);
            RefreshSkillsStatusText();
        });
        enrollBtn.HorizontalAlignment = HorizontalAlignment.Left;
        skillsStack.Children.Add(enrollBtn);
        panel.Children.Add(Ui.Card(skillsStack));

        return new ScrollViewer { Content = panel, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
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
        .. Enumerable.Range(0, 9).Select(static index => new Shortcut("Agent " + (index + 1), Key.D1 + index, ModifierKeys.Control))
    ];

    private KeyGesture ShortcutFor(string name)
    {
        var initial = Shortcuts.First(shortcut => shortcut.Name == name);
        if (state.Preferences.Shortcuts.TryGetValue(name, out var custom))
        {
            var values = custom.Split(':', 2);
            if (values.Length == 2 &&
                Enum.TryParse<ModifierKeys>(values[0], out var modifiers) &&
                Enum.TryParse<Key>(values[1], out var key) &&
                modifiers.HasFlag(ModifierKeys.Control) &&
                key is >= Key.D0 and <= Key.Z)
            {
                return new KeyGesture(key, modifiers);
            }
        }
        return new KeyGesture(initial.Key, initial.Modifiers);
    }

    private static void Field(Panel panel, string label, FrameworkElement control)
    {
        panel.Children.Add(Ui.Label(label, size: 12, muted: true));
        control.MinHeight = 28;
        control.Margin = new Thickness(0, 4, 0, 10);
        panel.Children.Add(control);
    }
}
