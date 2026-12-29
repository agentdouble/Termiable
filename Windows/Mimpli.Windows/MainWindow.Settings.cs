using System.Globalization;
using System.IO;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using Microsoft.Win32;
using Mimpli.Windows.Terminal;
using Termiable.Core.Agents;
using Termiable.Core.Control;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Terminal;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private sealed record SettingsSectionItem(
        string Title,
        string Keywords,
        Func<FrameworkElement> Builder);

    private FrameworkElement BuildInlineSettingsView(int? selectTabIndex = null)
    {
        var outer = new DockPanel();
        outer.SetResourceReference(Panel.BackgroundProperty, Ui.KeyCanvas);

        var headerBorder = new Border
        {
            Height = BandHeight,
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(16, 0, CaptionReserve, 0),
            Child = Ui.Label("Réglages", size: 12.5, bold: true)
        };
        headerBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        DockPanel.SetDock(headerBorder, Dock.Top);
        outer.Children.Add(headerBorder);

        SettingsSectionItem[] sections =
        [
            new("Apparence et terminal", "apparence theme clair sombre nuit jour mistral palette police historique shell powershell pwsh cmd wsl projets archives", BuildPersonalizationSettings),
            new("Connexions SSH", "ssh machine distant windows linux macos openssh cle hote port tester supprimer", BuildConnectionSettings),
            new("Raccourcis clavier", "raccourci shortcut clavier ctrl terminal onglet pane sidebar agent", BuildShortcutSettings),
            new("Dictée à CTO", "dictee vocale micro microphone parler voix cto raccourci global hotkey maintenir", BuildDictationSettings),
            new("Agents et CTO", "agent browser webview2 password skill codex claude agy cto peekaboo ecran", BuildAgentsSettings)
        ];

        var split = new Grid();
        split.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(210) });
        split.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var navBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 1, 0),
            Padding = new Thickness(10, 12, 10, 12)
        };
        navBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var navDock = new DockPanel();
        var searchBox = new TextBox { MinHeight = 28 };
        System.Windows.Automation.AutomationProperties.SetName(searchBox, "Rechercher dans les réglages");
        var searchField = new Grid { Margin = new Thickness(0, 0, 0, 10) };
        searchField.Children.Add(searchBox);
        var searchHint = Ui.Placeholder(searchBox, "Rechercher");
        searchHint.Margin = new Thickness(11, 0, 0, 0);
        searchHint.VerticalAlignment = VerticalAlignment.Center;
        searchField.Children.Add(searchHint);
        DockPanel.SetDock(searchField, Dock.Top);
        navDock.Children.Add(searchField);

        var navList = new StackPanel();
        var contentHost = new ContentControl();
        var selectedIdx = selectTabIndex is int s && s >= 0 && s < sections.Length ? s : 0;

        void RenderNav()
        {
            navList.Children.Clear();
            var query = searchBox.Text.Trim();
            var visible = sections
                .Select((sec, i) => (Section: sec, Index: i))
                .Where(pair => string.IsNullOrEmpty(query) ||
                               pair.Section.Title.Contains(query, StringComparison.OrdinalIgnoreCase) ||
                               pair.Section.Keywords.Contains(query, StringComparison.OrdinalIgnoreCase))
                .ToArray();

            if (visible.Length > 0 && visible.All(p => p.Index != selectedIdx))
                selectedIdx = visible[0].Index;

            foreach (var (sec, idx) in visible)
            {
                var captured = idx;
                var btn = Ui.FlatButton(sec.Title, () => SelectSection(captured));
                btn.Style = Ui.ShellStyle("Pill");
                btn.Height = 30;
                btn.FontSize = 12.5;
                btn.Padding = new Thickness(10, 0, 10, 0);
                btn.BorderThickness = new Thickness(0);
                btn.HorizontalContentAlignment = HorizontalAlignment.Left;
                btn.Margin = new Thickness(0, 0, 0, 2);
                if (captured == selectedIdx)
                    btn.SetResourceReference(BackgroundProperty, Ui.KeySelected);
                else
                    btn.Background = Brushes.Transparent;
                navList.Children.Add(btn);
            }
        }

        void SelectSection(int index)
        {
            selectedIdx = index;
            contentHost.Content = sections[index].Builder();
            RenderNav();
        }

        searchBox.TextChanged += (_, _) => RenderNav();
        navDock.Children.Add(navList);
        navBorder.Child = navDock;

        Grid.SetColumn(navBorder, 0);
        split.Children.Add(navBorder);
        Grid.SetColumn(contentHost, 1);
        split.Children.Add(contentHost);

        SelectSection(selectedIdx);
        outer.Children.Add(split);
        return outer;
    }

    private FrameworkElement BuildPersonalizationSettings()
    {
        var scroll = new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        var panel = new StackPanel { MaxWidth = 680, Margin = new Thickness(20, 16, 20, 24), HorizontalAlignment = HorizontalAlignment.Left };

        // Appearance card
        var appearanceStack = new StackPanel();
        appearanceStack.Children.Add(Ui.Label("Apparence", size: 14, bold: true));
        var modes = Ui.Segmented(
            [("Système", InterfaceAppearanceMode.System), ("Clair", InterfaceAppearanceMode.Day), ("Sombre", InterfaceAppearanceMode.Night)],
            state.Preferences.AppearanceMode,
            mode =>
            {
                state.Preferences.AppearanceMode = mode;
                UpdateAppearance();
                QueueSave();
            });
        modes.Margin = new Thickness(0, 10, 0, 12);
        appearanceStack.Children.Add(modes);

        var termBtnRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 4, 0, 0) };
        termBtnRow.Children.Add(Ui.Button("Palette du terminal…", () => ShowTerminalAppearanceDialog(this)));
        termBtnRow.Children.Add(Ui.Button($"Worktrees archivés ({state.Archives.Count})…", () => ShowArchivesDialog(this)));
        appearanceStack.Children.Add(termBtnRow);
        panel.Children.Add(Ui.Card(appearanceStack));

        // Terminal & Workspace card
        var termStack = new StackPanel();
        var termTitle = Ui.Label("Terminal", size: 14, bold: true);
        termTitle.Margin = new Thickness(0, 0, 0, 10);
        termStack.Children.Add(termTitle);

        var shellChoices = new[]
        {
            new ShellChoice(WindowsShellPreference.Auto, "Automatique (pwsh → Windows PowerShell)"),
            new ShellChoice(WindowsShellPreference.Pwsh, "PowerShell 7 (pwsh.exe)"),
            new ShellChoice(WindowsShellPreference.PowerShell, "Windows PowerShell 5.1 (powershell.exe)"),
            new ShellChoice(WindowsShellPreference.Cmd, "Invite de commandes (cmd.exe)")
        };
        var shellCombo = new ComboBox { ItemsSource = shellChoices, MinWidth = 340, Margin = new Thickness(0, 4, 0, 8) };
        shellCombo.SelectedItem = shellChoices.FirstOrDefault(s => s.Preference == state.Preferences.WindowsShell) ?? shellChoices[0];
        shellCombo.SelectionChanged += (_, _) =>
        {
            if (shellCombo.SelectedItem is ShellChoice chosen)
            {
                state.Preferences.WindowsShell = chosen.Preference;
                QueueSave();
            }
        };
        Field(termStack, "Shell Windows par défaut", shellCombo);

        string FormatWslSummary()
        {
            var detailed = GetDiscoveredWslInfo();
            if (detailed.Count > 0)
                return "WSL détecté : " + string.Join(", ", detailed.Select(d => $"{d.Name} (WSL {d.Version}, {d.State}{(d.IsDefault ? ", défaut" : "")})"));
            var known = GetKnownWslDistributions();
            return known.Count > 0
                ? $"WSL référencé : {string.Join(", ", known)}"
                : "WSL : aucune distribution détectée (optionnel, les terminaux Windows natifs restent actifs).";
        }

        var wslRow = new DockPanel { Margin = new Thickness(0, 0, 0, 10) };
        var wslInfo = Ui.Label(FormatWslSummary(), size: 11.5, muted: true, mono: true);
        wslInfo.TextWrapping = TextWrapping.Wrap;
        wslInfo.VerticalAlignment = VerticalAlignment.Center;
        var refreshWslBtn = Ui.Button("Actualiser WSL", async () =>
        {
            wslInfo.Text = "Détection des distributions WSL…";
            await DiscoverWslDistributionsAsync();
            wslInfo.Text = FormatWslSummary();
        });
        refreshWslBtn.Margin = new Thickness(8, 0, 0, 0);
        DockPanel.SetDock(refreshWslBtn, Dock.Right);
        wslRow.Children.Add(refreshWslBtn);
        wslRow.Children.Add(wslInfo);
        termStack.Children.Add(wslRow);

        var font = new TextBox { Text = state.Preferences.FontSize.ToString(CultureInfo.InvariantCulture), Width = 140, HorizontalAlignment = HorizontalAlignment.Left };
        Field(termStack, "Taille de police du terminal (9–30)", font);

        var history = new TextBox { Text = state.Preferences.History.ToString(CultureInfo.InvariantCulture), Width = 140, HorizontalAlignment = HorizontalAlignment.Left };
        Field(termStack, "Lignes d’historique (0–20000)", history);

        var root = new TextBox { Text = state.Preferences.ProjectsRoot, MinWidth = 360 };
        var rootRow = new DockPanel();
        var browse = Ui.Button("Parcourir…", () =>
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
        Field(termStack, "Dossier des projets locaux", rootRow);

        var status = Ui.Label("", size: 12);
        status.TextWrapping = TextWrapping.Wrap;
        status.Margin = new Thickness(0, 0, 0, 8);
        termStack.Children.Add(status);

        var apply = Ui.PrimaryButton("Appliquer", () =>
        {
            if (!double.TryParse(font.Text, NumberStyles.Float, CultureInfo.InvariantCulture, out var size) &&
                !double.TryParse(font.Text, NumberStyles.Float, CultureInfo.CurrentCulture, out size) ||
                size is < 9 or > 30 ||
                !int.TryParse(history.Text, NumberStyles.Integer, CultureInfo.InvariantCulture, out var count) ||
                count is < 0 or > 20000 ||
                !Path.IsPathFullyQualified(root.Text.Trim()))
            {
                status.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
                status.Text = "La police va de 9 à 30, l’historique de 0 à 20 000 lignes, et le dossier des projets doit être un chemin absolu.";
                return;
            }

            state.Preferences.FontSize = size;
            state.Preferences.History = count;
            state.Preferences.ProjectsRoot = root.Text.Trim();
            UpdateAppearance();
            QueueSave();
            status.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
            status.Text = "Les réglages sont enregistrés.";
        });
        apply.HorizontalAlignment = HorizontalAlignment.Left;
        termStack.Children.Add(apply);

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
        var dialog = Ui.Dialog(owner, "Palette du terminal", panel, width: 520);

        var selection = new ComboBox { ItemsSource = TerminalPalette.Names, SelectedItem = state.Preferences.TerminalTheme };
        if (selection.SelectedIndex < 0)
            selection.SelectedIndex = 0;
        Field(panel, "Palette", selection);

        var custom = state.Preferences.CustomColors ?? TerminalPalette.Create("Termiable", state.Preferences.EffectiveDark, null).Colors;
        var customPanel = new StackPanel();
        var background = ColorField(customPanel, "Fond (#RRGGBB)", custom.Background);
        var text = ColorField(customPanel, "Texte (#RRGGBB)", custom.Text);
        var highlight = ColorField(customPanel, "Sélection (#RRGGBB)", custom.Selection);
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

        Ui.AcceptCancel(panel, dialog, () => selection.SelectedItem as string != "Custom" || ChosenColors() is not null, "Appliquer");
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

    private sealed record ShellChoice(WindowsShellPreference Preference, string Label)
    {
        public override string ToString() => Label;
    }

    private FrameworkElement BuildConnectionSettings()
    {
        var panel = new StackPanel { MaxWidth = 680, Margin = new Thickness(20, 16, 20, 24), HorizontalAlignment = HorizontalAlignment.Left };
        var cardStack = new StackPanel();
        cardStack.Children.Add(Ui.Label("Machines distantes SSH (Linux, macOS & Windows OpenSSH)", size: 14, bold: true));

        var list = new ListBox { Height = 220, Margin = new Thickness(0, 10, 0, 10) };
        var errorText = Ui.Label("", size: 12);
        errorText.TextWrapping = TextWrapping.Wrap;
        errorText.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);

        void Reload()
        {
            list.ItemsSource = state.Connections
                .Select(static c =>
                {
                    var plat = c.Platform switch
                    {
                        RemoteHostPlatform.Windows => "Windows",
                        RemoteHostPlatform.Posix => "POSIX",
                        _ => c.LooksLikeWindows ? "Auto (Windows)" : "Auto"
                    };
                    return new ConnectionListItem(c, $"{c.Name} [{plat}] · {(c.User.Length > 0 ? c.User + "@" : "")}{c.Host}:{c.Port} · {c.ProjectsRoot}");
                })
                .ToArray();
        }
        Reload();
        cardStack.Children.Add(list);
        cardStack.Children.Add(errorText);

        var actions = new StackPanel { Orientation = Orientation.Horizontal };
        actions.Children.Add(Ui.PrimaryButton("Ajouter SSH…", () =>
        {
            errorText.Text = "";
            if (EditConnection(this, null) is not { } connection)
                return;
            state.Connections.Add(connection);
            Reload();
            RenderRail();
            ctoSidebarPanel?.Refresh();
            QueueSave();
        }));
        actions.Children.Add(Ui.Button("Modifier…", () =>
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
            ctoSidebarPanel?.Refresh();
            QueueSave();
        }));
        actions.Children.Add(Ui.Button("Tester", async () =>
        {
            if (list.SelectedItem is not ConnectionListItem item)
                return;
            errorText.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
            errorText.Text = $"Test de {item.Connection.Name}…";
            try
            {
                var (platform, hostName) = await SshSessions.ProbeAsync(item.Connection);
                errorText.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAccent);
                errorText.Text = $"✓ Connexion réussie : {hostName} ({platform})";
            }
            catch (Exception ex)
            {
                errorText.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
                errorText.Text = ex.GetBaseException().Message;
            }
        }));
        actions.Children.Add(Ui.DangerButton("Supprimer", () =>
        {
            errorText.Text = "";
            if (list.SelectedItem is not ConnectionListItem item)
                return;
            var selected = item.Connection;
            var attachedProjects = state.Projects.Where(p => p.Location.ConnectionId == selected.Id).ToArray();
            var attachedSessions = state.Sessions.Where(s => s.Location.ConnectionId == selected.Id).ToArray();
            var attachedSpaces = state.Spaces.Where(sp => sp.ConnectionId == selected.Id).ToArray();

            var summary = attachedProjects.Length > 0 || attachedSessions.Length > 0
                ? $"Supprimer « {selected.Name} » de Termiable ? Cela détachera {attachedProjects.Length} projet(s) et {attachedSessions.Length} session(s) localement sans interrompre les processus distants ni supprimer les fichiers."
                : $"Supprimer « {selected.Name} » de Termiable ?";

            if (!Ui.Confirm(this, "Supprimer la machine distante", summary, "Supprimer", destructive: true))
                return;

            foreach (var session in attachedSessions)
            {
                var ids = session.Tabs.SelectMany(static t => t.Root.Panes()).Select(static p => p.Id).ToArray();
                StopPanes(session, ids, closeOwnedBrowsers: true);
                DisposeSessionTabs(session, detachRemoteChatableOnly: true);
                state.Sessions.Remove(session);
            }
            foreach (var proj in attachedProjects)
            {
                state.Projects.Remove(proj);
                state.Cto.EnabledProjectIds.Remove(proj.Id);
            }
            foreach (var sp in attachedSpaces)
                state.Spaces.Remove(sp);
            state.Cto.ExtraTargets.RemoveAll(t => t.ConnectionId == selected.Id);
            state.Archives.RemoveAll(a => a.Worktree.Root.ConnectionId == selected.Id);
            state.Connections.Remove(selected);
            SshSessions.InvalidatePrepared(selected);
            if (state.ActiveConnectionId == selected.Id)
                state.ActiveConnectionId = null;

            Reload();
            RenderRail();
            RenderSidebar();
            RenderAgentsPanel();
            ctoSidebarPanel?.Refresh();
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

    private sealed record RemotePlatformChoice(RemoteHostPlatform Platform, string Label)
    {
        public override string ToString() => Label;
    }

    private static SshConnection? EditConnection(Window owner, SshConnection? original)
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var dialog = Ui.Dialog(owner, original is null ? "Ajouter une machine SSH" : "Modifier la machine SSH", panel, width: 490);

        var name = Input("Nom affiché", original?.Name);
        var host = Input("Hôte ou alias ~/.ssh/config", original?.Host);
        var user = Input("Utilisateur (optionnel si défini dans ~/.ssh/config)", original?.User);
        var port = Input("Port", (original?.Port ?? 22).ToString(CultureInfo.InvariantCulture));
        var identity = Input("Clé privée (optionnel)", original?.IdentityFile);

        var platChoices = new[]
        {
            new RemotePlatformChoice(RemoteHostPlatform.Auto, "Détection automatique (Linux / macOS / Windows)"),
            new RemotePlatformChoice(RemoteHostPlatform.Posix, "Linux / macOS (POSIX + tmux)"),
            new RemotePlatformChoice(RemoteHostPlatform.Windows, "Windows (OpenSSH + PowerShell)")
        };
        var platCombo = new ComboBox { ItemsSource = platChoices };
        platCombo.SelectedItem = platChoices.FirstOrDefault(p => p.Platform == (original?.Platform ?? RemoteHostPlatform.Auto)) ?? platChoices[0];
        Field(panel, "Système distant", platCombo);

        var root = Input("Dossier projets distant (ex. ~/Projects ou C:\\Users\\...\\Projects)", original?.ProjectsRoot ?? "~/Projects");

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
                    throw new InvalidOperationException("Saisissez un nom et un port SSH valide.");
                var directory = root.Text.Trim();
                var validPath = directory == "~" ||
                                directory.StartsWith("~/", StringComparison.Ordinal) ||
                                directory.StartsWith("~\\", StringComparison.Ordinal) ||
                                directory.StartsWith('/') ||
                                WindowsRemoteShell.LooksLikeWindowsPath(directory);
                if (!validPath)
                    throw new InvalidOperationException("Saisissez un chemin distant absolu (/..., C:\\...) ou commençant par ~/.");
                var chosenPlatform = (platCombo.SelectedItem as RemotePlatformChoice)?.Platform ?? RemoteHostPlatform.Auto;
                var edited = new SshConnection(
                    original?.Id ?? Guid.NewGuid(),
                    name.Text.Trim(),
                    host.Text.Trim(),
                    user.Text.Trim(),
                    number,
                    identity.Text.Trim(),
                    directory,
                    chosenPlatform);
                _ = edited.Arguments(false);
                result = edited;
                return true;
            }
            catch (Exception error)
            {
                status.Text = error.Message;
                return false;
            }
        }, "Enregistrer");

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
                $"{archive.ProjectName} · {archive.Destination.Directory}{(archive.Moved ? "" : " · Déplacement en attente")}")).ToArray();

        Refresh();

        var buttons = new StackPanel { Orientation = Orientation.Horizontal };
        buttons.Children.Add(Ui.Button("Ouvrir le dossier local", () =>
        {
            var path = Path.Combine(store.DirectoryPath, "Archives");
            Directory.CreateDirectory(path);
            OpenUrl(path);
        }));
        buttons.Children.Add(Ui.Button("Reprendre les déplacements", async () =>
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
            if (!Ui.Confirm(dialog, "Vider les archives", "Supprimer les fichiers des worktrees archivés ? Les branches Git sont conservées.", "Vider", destructive: true))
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
        cardStack.Children.Add(Ui.Label("Raccourcis clavier", size: 14, bold: true));
        var sub = Ui.Label("Cliquer sur un champ puis saisir un raccourci avec Ctrl. Retour arrière rétablit la valeur d’origine.", size: 12, muted: true);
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
            row.Children.Add(Ui.Label(ShortcutLabel(captured.Name), size: 12.5));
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
        browserStack.Children.Add(Ui.Label("Navigateur des agents", size: 14, bold: true));
        var browserCheck = new CheckBox
        {
            Content = "Les agents des terminaux peuvent utiliser le navigateur intégré",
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
        pfaStack.Children.Add(Ui.Label("Password for Agents", size: 14, bold: true));
        var pfaStatus = Ui.Label(
            PasswordBrokerClient.IsAvailable() ? "L’application compagnon est ouverte." : "L’application compagnon n’est pas ouverte.",
            size: 12,
            muted: true,
            mono: true);
        pfaStatus.Margin = new Thickness(0, 6, 0, 8);
        pfaStack.Children.Add(pfaStatus);

        var pfaBtn = Ui.Button("Vérifier la connexion", async () =>
        {
            try
            {
                var reply = await PasswordBrokerClient.SendAsync("state");
                var paired = reply.TryGetProperty("paired", out var pEl) && pEl.ValueKind == JsonValueKind.True;
                pfaStatus.Text = paired ? "L’application compagnon est associée." : "L’application compagnon répond. L’association se fait avec 🔑 dans un onglet Chrome.";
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
        skillsStack.Children.Add(Ui.Label("Skill Termiable pour les agents", size: 14, bold: true));
        var skillsSummary = Ui.Label("", size: 12, muted: true, mono: true);
        skillsSummary.TextWrapping = TextWrapping.Wrap;
        skillsSummary.Margin = new Thickness(0, 6, 0, 8);

        void RefreshSkillsStatusText()
        {
            if (skillInstaller is null || !File.Exists(skillInstaller.SkillsStatusPath))
            {
                skillsSummary.Text = "Le skill s’installe automatiquement dans les profils principaux.";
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
                    skillsSummary.Text = lines.Length > 0 ? string.Join("\n", lines) : "Aucun skill installé.";
                }
            }
            catch (Exception ex)
            {
                skillsSummary.Text = ex.GetBaseException().Message;
            }
        }
        RefreshSkillsStatusText();
        skillsStack.Children.Add(skillsSummary);

        var enrollBtn = Ui.Button("Réinstaller le skill", async () =>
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

        // 4. CTO Screen Control (peekaboo-win)
        var pkStack = new StackPanel();
        pkStack.Children.Add(Ui.Label("Contrôle écran CTO (peekaboo-win)", size: 14, bold: true));
        var pkInitial = CtoPeekabooBridge.Inspect();
        var pkStatus = Ui.Label(
            pkInitial.IsInstalled ? $"Détecté : {pkInitial.ExecutablePath}" : "peekaboo-win introuvable sur cette machine.",
            size: 12,
            muted: true,
            mono: true);
        pkStatus.TextWrapping = TextWrapping.Wrap;
        pkStatus.Margin = new Thickness(0, 6, 0, 8);
        pkStack.Children.Add(pkStatus);

        var pkTestBtn = Ui.Button("Tester peekaboo-win (screens list)", async () =>
        {
            pkStatus.Text = "Test de peekaboo-win…";
            try
            {
                var res = await CtoPeekabooBridge.RunAsync(["screens", "list"], CtoScreenAccessMode.ViewOnly);
                pkStatus.Text = res.ExitCode == 0
                    ? $"✓ OK ({res.ExecutablePath})"
                    : $"Erreur ({res.ExitCode}) : {res.Stderr}";
            }
            catch (Exception ex)
            {
                pkStatus.Text = ex.GetBaseException().Message;
            }
        });
        pkTestBtn.HorizontalAlignment = HorizontalAlignment.Left;
        pkStack.Children.Add(pkTestBtn);
        panel.Children.Add(Ui.Card(pkStack));

        return new ScrollViewer { Content = panel, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    }

    private sealed record Shortcut(string Name, Key Key, ModifierKeys Modifiers);

    private static readonly Shortcut[] Shortcuts =
    [
        new("Quick terminal", Key.T, ModifierKeys.Control),
        new("New terminal", Key.N, ModifierKeys.Control | ModifierKeys.Shift),
        new("New window", Key.N, ModifierKeys.Control | ModifierKeys.Alt),
        new("New tab", Key.T, ModifierKeys.Control | ModifierKeys.Shift),
        new("Split right", Key.D, ModifierKeys.Control | ModifierKeys.Shift),
        new("Split down", Key.D, ModifierKeys.Control | ModifierKeys.Alt),
        new("Close pane", Key.K, ModifierKeys.Control | ModifierKeys.Shift),
        new("Close tab", Key.W, ModifierKeys.Control),
        new("Sidebar", Key.B, ModifierKeys.Control | ModifierKeys.Shift),
        new("Dictation", Key.M, ModifierKeys.Control | ModifierKeys.Shift),
        .. Enumerable.Range(0, 9).Select(static index => new Shortcut("Agent " + (index + 1), Key.D1 + index, ModifierKeys.Control))
    ];

    // Shortcut names are the keys of the saved preferences: only their label is translated.
    private static string ShortcutLabel(string name) => name switch
    {
        "Quick terminal" => "Nouveau terminal",
        "New terminal" => "Nouvelle session dans le projet",
        "New window" => "Nouvelle fenêtre",
        "New tab" => "Nouvel onglet",
        "Split right" => "Diviser à droite",
        "Split down" => "Diviser en bas",
        "Close pane" => "Fermer le panneau",
        "Close tab" => "Fermer l’onglet",
        "Sidebar" => "Barre latérale",
        "Dictation" => "Dicter à CTO",
        _ => name
    };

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
