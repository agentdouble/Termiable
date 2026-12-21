using System.Diagnostics;
using System.Globalization;
using Termiable.Core.Agents;
using Termiable.Core.Control;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Kanban;
using Termiable.Core.Terminal;
using Termiable.Core.Workspace;
using Termiable.Linux.Native;
using Termiable.Linux.SoftwareFactory;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Views;

/// <summary>
/// 5-Tab Settings Hub:
/// 1. Shortcuts
/// 2. Personalization (System/Day/Night, Terminal appearance live Cairo preview + 6 themes + custom hex colors, Projects folder, Archived worktrees)
/// 3. Connections (Add/Edit/Test/Remove SSH)
/// 4. Agents (Agent Browser MCP toggle + Password for Agents + installed skills status)
/// 5. SoftwareFactory (embeds LinuxSoftwareFactorySettingsView)
/// </summary>
internal sealed class LinuxSettingsView
{
    public static readonly (string Key, string Label, string DefaultBinding)[] DefaultShortcuts =
    [
        ("toggle_sidebar", "Toggle Project Sidebar", "Ctrl+B"),
        ("new_terminal_tab", "New Terminal Tab", "Ctrl+T"),
        ("new_chatable_tab", "New Chatable Tab", "Ctrl+Shift+T"),
        ("standalone_terminal", "New Standalone Terminal Window", "Ctrl+Alt+N"),
        ("split_right", "Split Terminal Right", "Ctrl+Shift+D"),
        ("split_down", "Split Terminal Down", "Ctrl+Shift+E"),
        ("open_kanban", "Open Kanban Board", "Ctrl+Shift+K"),
        ("open_factory", "Open SoftwareFactory Hub", "Ctrl+Shift+F"),
        ("open_settings", "Open Settings", "Ctrl+,"),
        ("jump_agent_1_9", "Jump to Running Agent 1..9", "Ctrl+1..9"),
        ("explorer_save", "Save File in Explorer", "Ctrl+S"),
        ("explorer_find", "Find in File / Git Diff", "Ctrl+F"),
        ("kanban_preview", "Toggle Kanban Markdown Preview", "Ctrl+E")
    ];

    private readonly WorkspaceState state;
    private readonly WorkspaceStore store;
    private readonly Worktrees worktrees;
    private readonly SkillInstaller skillInstaller;
    private readonly nint parentWindow;
    private readonly Func<TerminalPalette> terminalPaletteProvider;
    private readonly Action onAppearanceChanged;
    private readonly Action onConnectionsChanged;
    private readonly Action onWorkspaceDirty;

    private readonly nint[] tabButtons = new nint[5];
    private readonly nint[] tabPages = new nint[5];

    private readonly nint shortcutsBox;
    private readonly nint personalizationBox;
    private readonly nint connectionsBox;
    private readonly nint agentsBox;
    private readonly LinuxSoftwareFactorySettingsView sfSettingsView;

    private LinuxNative.DrawCb? termPreviewDrawCb;
    private nint termPreviewCanvas;
    private IReadOnlyList<SkillInstallResult> cachedSkills = [];
    private int activeTab;

    public nint RootWidget { get; }

    public LinuxSettingsView(
        WorkspaceState state,
        WorkspaceStore store,
        SkillInstaller skillInstaller,
        nint parentWindow,
        Func<TerminalPalette> terminalPaletteProvider,
        Action onAppearanceChanged,
        Action onConnectionsChanged,
        Action onWorkspaceDirty)
    {
        this.state = state;
        this.store = store;
        this.skillInstaller = skillInstaller;
        this.parentWindow = parentWindow;
        this.terminalPaletteProvider = terminalPaletteProvider;
        this.onAppearanceChanged = onAppearanceChanged;
        this.onConnectionsChanged = onConnectionsChanged;
        this.onWorkspaceDirty = onWorkspaceDirty;
        worktrees = new Worktrees(state, store);

        RootWidget = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 1);

        var header = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-toolbar");
        LinuxNative.tl_gtk_box_append(header, GtkUi.Label("SETTINGS", cssClass: "tl-section-title"));
        string[] names = ["Shortcuts", "Personalization", "Connections", "Agents", "SoftwareFactory"];
        for (var i = 0; i < 5; i++)
        {
            var idx = i;
            tabButtons[i] = GtkUi.Button(names[i], () => SelectTab(idx), cssClass: "tl-tab");
            LinuxNative.tl_gtk_box_append(header, tabButtons[i]);
        }
        LinuxNative.tl_gtk_box_append(RootWidget, header);

        var pagesHost = GtkUi.Box(vertical: true, spacing: 0);
        LinuxNative.tl_gtk_widget_set_expand(pagesHost, 1, 1);

        shortcutsBox = GtkUi.Box(vertical: true, spacing: 8);
        LinuxNative.tl_gtk_widget_set_margins(shortcutsBox, 16, 16, 20, 20);
        tabPages[0] = GtkUi.Scrolled(shortcutsBox);

        personalizationBox = GtkUi.Box(vertical: true, spacing: 12);
        LinuxNative.tl_gtk_widget_set_margins(personalizationBox, 16, 16, 20, 20);
        tabPages[1] = GtkUi.Scrolled(personalizationBox);

        connectionsBox = GtkUi.Box(vertical: true, spacing: 10);
        LinuxNative.tl_gtk_widget_set_margins(connectionsBox, 16, 16, 20, 20);
        tabPages[2] = GtkUi.Scrolled(connectionsBox);

        agentsBox = GtkUi.Box(vertical: true, spacing: 10);
        LinuxNative.tl_gtk_widget_set_margins(agentsBox, 16, 16, 20, 20);
        tabPages[3] = GtkUi.Scrolled(agentsBox);

        sfSettingsView = new LinuxSoftwareFactorySettingsView(parentWindow,
            KanbanMachineTarget.FromPreferences(state.Preferences, state.Connections));
        tabPages[4] = sfSettingsView.RootWidget;

        for (var i = 0; i < 5; i++)
            LinuxNative.tl_gtk_box_append(pagesHost, tabPages[i]);
        LinuxNative.tl_gtk_box_append(RootWidget, pagesHost);

        SelectTab(1); // Default to Personalization or keep 0/1
    }

    public void SelectTab(int index)
    {
        activeTab = Math.Clamp(index, 0, 4);
        for (var i = 0; i < 5; i++)
        {
            LinuxNative.tl_gtk_widget_set_visible(tabPages[i], i == activeTab ? 1 : 0);
            if (i == activeTab)
                LinuxNative.tl_gtk_widget_add_css_class(tabButtons[i], "tl-tab-active");
            else
                LinuxNative.tl_gtk_widget_remove_css_class(tabButtons[i], "tl-tab-active");
        }

        switch (activeTab)
        {
            case 0: RenderShortcutsTab(); break;
            case 1: RenderPersonalizationTab(); break;
            case 2: RenderConnectionsTab(); break;
            case 3: _ = RefreshAndRenderAgentsTabAsync(force: false); break;
            case 4:
                sfSettingsView.SetTarget(KanbanMachineTarget.FromPreferences(state.Preferences, state.Connections));
                break;
        }
    }

    public void RefreshCurrentTab() => SelectTab(activeTab);

    // =========================================================================
    // TAB 1: SHORTCUTS
    // =========================================================================

    private void RenderShortcutsTab()
    {
        LinuxNative.tl_gtk_box_clear(shortcutsBox);
        var hdr = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(hdr, GtkUi.Label("KEYBOARD SHORTCUTS", cssClass: "tl-section-title"));
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(hdr, sp);
        LinuxNative.tl_gtk_box_append(hdr, GtkUi.Button("Reset Defaults", () =>
        {
            state.Preferences.Shortcuts.Clear();
            onWorkspaceDirty();
            RenderShortcutsTab();
        }, cssClass: "tl-btn-flat tl-small"));
        LinuxNative.tl_gtk_box_append(shortcutsBox, hdr);

        foreach (var (key, label, defBinding) in DefaultShortcuts)
        {
            var capturedKey = key;
            var capturedLabel = label;
            var current = state.Preferences.Shortcuts.TryGetValue(key, out var custom) && !string.IsNullOrWhiteSpace(custom)
                ? custom
                : defBinding;

            var row = GtkUi.Box(vertical: false, spacing: 10, cssClass: "tl-card");
            var lbl = GtkUi.Label(label);
            LinuxNative.tl_gtk_widget_set_expand(lbl, 1, 0);
            LinuxNative.tl_gtk_box_append(row, lbl);
            LinuxNative.tl_gtk_box_append(row, GtkUi.Label(current, cssClass: "tl-pill tl-mono"));
            LinuxNative.tl_gtk_box_append(row, GtkUi.Button("Edit…", () =>
            {
                _ = Task.Run(async () =>
                {
                    var edited = await GtkUi.InvokeAsync(() =>
                        GtkDialogs.PromptTextAsync(parentWindow, "Edit Shortcut",
                            $"Binding for {capturedLabel}:", current, defBinding, "Save")).Unwrap();
                    if (edited is not null)
                    {
                        GtkUi.Dispatch(() =>
                        {
                            if (string.IsNullOrWhiteSpace(edited) || edited.Trim() == defBinding)
                                state.Preferences.Shortcuts.Remove(capturedKey);
                            else
                                state.Preferences.Shortcuts[capturedKey] = edited.Trim();
                            onWorkspaceDirty();
                            RenderShortcutsTab();
                        });
                    }
                });
            }, cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(shortcutsBox, row);
        }
    }

    // =========================================================================
    // TAB 2: PERSONALIZATION
    // =========================================================================

    private void RenderPersonalizationTab()
    {
        LinuxNative.tl_gtk_box_clear(personalizationBox);
        var prefs = state.Preferences;

        // 1. Interface Appearance (System / Day / Night)
        LinuxNative.tl_gtk_box_append(personalizationBox, GtkUi.Label("INTERFACE APPEARANCE", cssClass: "tl-section-title"));
        var modeRow = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card");
        LinuxNative.tl_gtk_box_append(modeRow, GtkUi.Label("Theme mode :", cssClass: "tl-bold"));
        foreach (var mode in new[] { InterfaceAppearanceMode.System, InterfaceAppearanceMode.Day, InterfaceAppearanceMode.Night })
        {
            var captured = mode;
            var active = prefs.AppearanceMode == mode;
            var btn = GtkUi.Button(mode.ToString(), () =>
            {
                prefs.AppearanceMode = captured;
                onWorkspaceDirty();
                onAppearanceChanged();
                RenderPersonalizationTab();
            }, cssClass: active ? "tl-btn-selected" : "");
            LinuxNative.tl_gtk_box_append(modeRow, btn);
        }
        LinuxNative.tl_gtk_box_append(personalizationBox, modeRow);

        // 2. Terminal Appearance Live Preview + 6 Themes + Custom Hex Colors + Font Size & Scrollback
        LinuxNative.tl_gtk_box_append(personalizationBox, GtkUi.Label("TERMINAL APPEARANCE", cssClass: "tl-section-title"));
        var termCard = GtkUi.Box(vertical: true, spacing: 10, cssClass: "tl-card");

        termPreviewDrawCb ??= GtkUi.Pin<LinuxNative.DrawCb>(DrawTerminalPreview);
        termPreviewCanvas = LinuxNative.tl_gtk_canvas_new(termPreviewDrawCb, null, 0);
        LinuxNative.tl_gtk_widget_set_size_request(termPreviewCanvas, -1, 96);
        LinuxNative.tl_gtk_widget_set_expand(termPreviewCanvas, 1, 0);
        LinuxNative.tl_gtk_box_append(termCard, termPreviewCanvas);

        var themesRow = GtkUi.Box(vertical: false, spacing: 6);
        var currentTheme = TerminalPalette.NormalizeThemeName(prefs.TerminalTheme);
        foreach (var tName in TerminalPalette.Names)
        {
            var capturedName = tName;
            var isSel = string.Equals(currentTheme, tName, StringComparison.OrdinalIgnoreCase);
            LinuxNative.tl_gtk_box_append(themesRow, GtkUi.Button(tName, () =>
            {
                prefs.TerminalTheme = capturedName;
                if (capturedName == "Custom" && prefs.CustomColors is null)
                    prefs.CustomColors = new TerminalColors(0x101013, 0xFAFAF4, 0x3A2416);
                onWorkspaceDirty();
                onAppearanceChanged();
                RenderPersonalizationTab();
            }, cssClass: isSel ? "tl-btn-selected" : ""));
        }
        LinuxNative.tl_gtk_box_append(termCard, themesRow);

        if (currentTheme == "Custom")
        {
            var custom = prefs.CustomColors ?? new TerminalColors(0x101013, 0xFAFAF4, 0x3A2416);
            var hexRow = GtkUi.Box(vertical: false, spacing: 8);
            var bgEntry = GtkUi.Entry(WorkspaceTheme.Hex(custom.Background), "#101013");
            var fgEntry = GtkUi.Entry(WorkspaceTheme.Hex(custom.Text), "#FAFAF4");
            var selEntry = GtkUi.Entry(WorkspaceTheme.Hex(custom.Selection), "#3A2416");
            LinuxNative.tl_gtk_widget_set_size_request(bgEntry, 95, -1);
            LinuxNative.tl_gtk_widget_set_size_request(fgEntry, 95, -1);
            LinuxNative.tl_gtk_widget_set_size_request(selEntry, 95, -1);

            LinuxNative.tl_gtk_box_append(hexRow, GtkUi.Label("Background:", cssClass: "tl-small tl-muted"));
            LinuxNative.tl_gtk_box_append(hexRow, bgEntry);
            LinuxNative.tl_gtk_box_append(hexRow, GtkUi.Label("Text:", cssClass: "tl-small tl-muted"));
            LinuxNative.tl_gtk_box_append(hexRow, fgEntry);
            LinuxNative.tl_gtk_box_append(hexRow, GtkUi.Label("Selection:", cssClass: "tl-small tl-muted"));
            LinuxNative.tl_gtk_box_append(hexRow, selEntry);
            LinuxNative.tl_gtk_box_append(hexRow, GtkUi.Button("Apply Hex", () =>
            {
                var bg = TryParseHexRgb(GtkUi.GetEntryText(bgEntry)) ?? custom.Background;
                var fg = TryParseHexRgb(GtkUi.GetEntryText(fgEntry)) ?? custom.Text;
                var sl = TryParseHexRgb(GtkUi.GetEntryText(selEntry)) ?? custom.Selection;
                prefs.CustomColors = new TerminalColors(bg, fg, sl);
                onWorkspaceDirty();
                onAppearanceChanged();
                LinuxNative.tl_gtk_widget_queue_draw(termPreviewCanvas);
            }, cssClass: "tl-btn-primary tl-small"));
            LinuxNative.tl_gtk_box_append(termCard, hexRow);
        }

        // Font size & scrollback history
        var metricsRow = GtkUi.Box(vertical: false, spacing: 10);
        var fontLbl = GtkUi.Label($"{prefs.FontSize:F1} pt", cssClass: "tl-pill tl-mono");
        LinuxNative.tl_gtk_box_append(metricsRow, GtkUi.Label("Font size :", cssClass: "tl-small tl-muted"));
        LinuxNative.tl_gtk_box_append(metricsRow, GtkUi.Button("−", () =>
        {
            prefs.FontSize = Math.Clamp(prefs.FontSize - 0.5, 9.0, 32.0);
            LinuxNative.tl_gtk_label_set_text(fontLbl, $"{prefs.FontSize:F1} pt");
            onWorkspaceDirty();
            onAppearanceChanged();
            LinuxNative.tl_gtk_widget_queue_draw(termPreviewCanvas);
        }, cssClass: "tl-btn-flat"));
        LinuxNative.tl_gtk_box_append(metricsRow, fontLbl);
        LinuxNative.tl_gtk_box_append(metricsRow, GtkUi.Button("+", () =>
        {
            prefs.FontSize = Math.Clamp(prefs.FontSize + 0.5, 9.0, 32.0);
            LinuxNative.tl_gtk_label_set_text(fontLbl, $"{prefs.FontSize:F1} pt");
            onWorkspaceDirty();
            onAppearanceChanged();
            LinuxNative.tl_gtk_widget_queue_draw(termPreviewCanvas);
        }, cssClass: "tl-btn-flat"));

        var histEntry = GtkUi.Entry(prefs.History.ToString(CultureInfo.InvariantCulture), "2000", onActivate: () => { });
        LinuxNative.tl_gtk_widget_set_size_request(histEntry, 90, -1);
        LinuxNative.tl_gtk_box_append(metricsRow, GtkUi.Label("Scrollback lines :", cssClass: "tl-small tl-muted"));
        LinuxNative.tl_gtk_box_append(metricsRow, histEntry);
        LinuxNative.tl_gtk_box_append(metricsRow, GtkUi.Button("Save", () =>
        {
            if (int.TryParse(GtkUi.GetEntryText(histEntry), out var h))
            {
                prefs.History = Math.Clamp(h, 500, 50_000);
                onWorkspaceDirty();
            }
        }, cssClass: "tl-btn-flat tl-small"));
        LinuxNative.tl_gtk_box_append(termCard, metricsRow);
        LinuxNative.tl_gtk_box_append(personalizationBox, termCard);

        // 3. Default Projects Folder
        LinuxNative.tl_gtk_box_append(personalizationBox, GtkUi.Label("DEFAULT PROJECTS FOLDER", cssClass: "tl-section-title"));
        var projDirCard = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card");
        var projEntry = GtkUi.Entry(prefs.ProjectsRoot, "~/Projects");
        LinuxNative.tl_gtk_widget_set_expand(projEntry, 1, 0);
        LinuxNative.tl_gtk_box_append(projDirCard, projEntry);
        LinuxNative.tl_gtk_box_append(projDirCard, GtkUi.Button("Browse…", () =>
        {
            _ = Task.Run(async () =>
            {
                var chosen = await GtkUi.InvokeAsync(() =>
                    GtkDialogs.PickFolderAsync(parentWindow, "Select Projects Folder",
                        new ExecutionLocation(HostKind.Local, prefs.ProjectsRoot), state.Connections)).Unwrap();
                if (!string.IsNullOrWhiteSpace(chosen))
                {
                    GtkUi.Dispatch(() =>
                    {
                        prefs.ProjectsRoot = chosen;
                        LinuxNative.tl_gtk_entry_set_text(projEntry, chosen);
                        onWorkspaceDirty();
                    });
                }
            });
        }));
        LinuxNative.tl_gtk_box_append(projDirCard, GtkUi.Button("Save", () =>
        {
            var raw = GtkUi.GetEntryText(projEntry).Trim();
            if (!string.IsNullOrEmpty(raw))
            {
                prefs.ProjectsRoot = AppChannel.ExpandHome(raw);
                onWorkspaceDirty();
            }
        }, cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(personalizationBox, projDirCard);

        // 4. Archived Git Worktrees
        LinuxNative.tl_gtk_box_append(personalizationBox, GtkUi.Label($"ARCHIVED GIT WORKTREES ({state.Archives.Count})", cssClass: "tl-section-title"));
        if (state.Archives.Count == 0)
        {
            LinuxNative.tl_gtk_box_append(personalizationBox,
                GtkUi.Label("Closed isolated worktree sessions are safely archived here until you delete them.", cssClass: "tl-muted tl-small"));
        }
        else
        {
            foreach (var arch in state.Archives.ToArray())
            {
                var captured = arch;
                var aCard = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card");
                var loc = arch.Moved ? arch.Destination : arch.Worktree.Root;
                var infoCol = GtkUi.Box(vertical: true, spacing: 2);
                LinuxNative.tl_gtk_widget_set_expand(infoCol, 1, 0);
                LinuxNative.tl_gtk_box_append(infoCol, GtkUi.Label($"{arch.ProjectName} · {arch.Worktree.Branch}", cssClass: "tl-bold"));
                var metaLbl = GtkUi.Label(loc.Directory, cssClass: "tl-mono tl-small tl-muted", ellipsize: true);
                LinuxNative.tl_gtk_box_append(infoCol, metaLbl);
                LinuxNative.tl_gtk_box_append(aCard, infoCol);

                var statusBadge = GtkUi.Label("Checking…", cssClass: "tl-pill tl-mono tl-small");
                LinuxNative.tl_gtk_box_append(aCard, statusBadge);

                _ = Task.Run(async () =>
                {
                    var dirty = await worktrees.IsDirty(captured);
                    var bytes = await worktrees.Size(captured);
                    var mb = $"{bytes / (1024.0 * 1024.0):F1} MB";
                    GtkUi.Dispatch(() =>
                        LinuxNative.tl_gtk_label_set_text(statusBadge, dirty ? $"{mb} · Dirty" : $"{mb} · Clean"));
                });

                if (loc.Kind == HostKind.Local)
                {
                    LinuxNative.tl_gtk_box_append(aCard, GtkUi.Button("Open", () => GtkUi.OpenInFileManager(loc.Directory), cssClass: "tl-btn-flat tl-small"));
                }
                LinuxNative.tl_gtk_box_append(aCard, GtkUi.Button("Delete", () => _ = DeleteArchivedWorktreeAsync(captured), cssClass: "tl-btn-danger tl-small"));
                LinuxNative.tl_gtk_box_append(personalizationBox, aCard);
            }
        }
    }

    private void DrawTerminalPreview(nint userData, nint cr, int width, int height)
    {
        var pal = terminalPaletteProvider();
        var fs = Math.Clamp(state.Preferences.FontSize, 10.0, 20.0);
        const string font = "JetBrains Mono, Ubuntu Mono, Monospace";

        LinuxNative.tl_cairo_rounded_rect(cr, 0, 0, width, height, 6.0, pal.Colors.Background, 1.0, 0x27272Bu, 1.0, 1.0);
        LinuxNative.tl_pango_draw_text(cr, font, fs, 12, 10, "jeremy@linux:~/Projects/termiable$ git status -sb", pal.Colors.Text, 1.0, 1, 0);
        LinuxNative.tl_pango_draw_text(cr, font, fs, 12, 34, "## dev...origin/dev [ahead 1]", pal.Ansi[2], 1.0, 0, 0);
        LinuxNative.tl_pango_draw_text(cr, font, fs, 12, 58, " M Linux/Termiable.Linux/MainWindow.cs", pal.Ansi[3], 1.0, 0, 0);

        for (var i = 0; i < 8; i++)
            LinuxNative.tl_cairo_rounded_rect(cr, width - 190 + i * 22, 12, 16, 16, 3.0, pal.Ansi[i], 1.0, 0, 0, 0);
        for (var i = 8; i < 16; i++)
            LinuxNative.tl_cairo_rounded_rect(cr, width - 190 + (i - 8) * 22, 34, 16, 16, 3.0, pal.Ansi[i], 1.0, 0, 0, 0);
    }

    private static uint? TryParseHexRgb(string raw)
    {
        var clean = raw.Trim().TrimStart('#');
        return clean.Length == 6 && uint.TryParse(clean, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out var v)
            ? v
            : null;
    }

    private async Task DeleteArchivedWorktreeAsync(ArchivedWorktree archive)
    {
        var ok = await GtkDialogs.ConfirmAsync(
            parentWindow,
            "Delete Archived Worktree",
            $"Permanently remove worktree '{archive.Worktree.Branch}' for {archive.ProjectName}?",
            confirmLabel: "Delete Worktree",
            destructive: true);
        if (!ok) return;

        try
        {
            var moved = archive.Moved ? archive : await worktrees.Move(archive);
            await worktrees.Remove(moved);
            state.Archives.RemoveAll(a => a.Id == archive.Id);
            onWorkspaceDirty();
            GtkUi.Dispatch(RenderPersonalizationTab);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Worktree Removal Failed", ex.Message);
        }
    }

    // =========================================================================
    // TAB 3: CONNECTIONS (SSH Add / Edit / Test / Remove)
    // =========================================================================

    private void RenderConnectionsTab()
    {
        LinuxNative.tl_gtk_box_clear(connectionsBox);

        var hdr = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(hdr, GtkUi.Label($"SSH MACHINES ({state.Connections.Count})", cssClass: "tl-section-title"));
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(hdr, sp);
        LinuxNative.tl_gtk_box_append(hdr, GtkUi.Button("+ Add SSH Connection", () => ShowConnectionEditorModal(null), cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(connectionsBox, hdr);

        if (state.Connections.Count == 0)
        {
            LinuxNative.tl_gtk_box_append(connectionsBox, GtkUi.Label(
                "Add remote Linux or macOS servers over SSH to get persistent tmux terminals, remote File Explorer, Git Diff, Chatable, Kanban, and SoftwareFactory in the left machine rail.",
                cssClass: "tl-muted", wrap: true));
            return;
        }

        for (var i = 0; i < state.Connections.Count; i++)
        {
            var conn = state.Connections[i];
            var captured = conn;
            var card = GtkUi.Box(vertical: false, spacing: 10, cssClass: "tl-card");

            var mono = GtkUi.Label($"[{WorkspaceTheme.Monogram(conn.Name)}]", cssClass: $"tl-mono tl-machine-accent-{i % WorkspaceTheme.MachineAccents.Length}");
            LinuxNative.tl_gtk_box_append(card, mono);

            var info = GtkUi.Box(vertical: true, spacing: 2);
            LinuxNative.tl_gtk_widget_set_expand(info, 1, 0);
            var targetSpec = string.IsNullOrEmpty(conn.User) ? $"{conn.Host}:{conn.Port}" : $"{conn.User}@{conn.Host}:{conn.Port}";
            LinuxNative.tl_gtk_box_append(info, GtkUi.Label($"{conn.Name}  ·  {targetSpec}", cssClass: "tl-bold"));
            var sub = $"Projects: {conn.ProjectsRoot}" + (string.IsNullOrEmpty(conn.IdentityFile) ? "" : $"  ·  Key: {conn.IdentityFile}");
            LinuxNative.tl_gtk_box_append(info, GtkUi.Label(sub, cssClass: "tl-mono tl-small tl-muted", ellipsize: true));
            LinuxNative.tl_gtk_box_append(card, info);

            LinuxNative.tl_gtk_box_append(card, GtkUi.Button("Test", () => _ = TestSshConnectionAsync(captured), cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(card, GtkUi.Button("Edit…", () => ShowConnectionEditorModal(captured), cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(card, GtkUi.Button("Remove…", () => _ = RemoveConnectionInteractiveAsync(captured), cssClass: "tl-btn-danger tl-small"));
            LinuxNative.tl_gtk_box_append(connectionsBox, card);
        }
    }

    public void ShowConnectionEditorModal(SshConnection? existing)
    {
        nint dlg = 0;
        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ => { if (dlg != 0) LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; return 1; });
        dlg = LinuxNative.tl_gtk_dialog_new(parentWindow, existing is null ? "Add SSH Connection" : $"Edit {existing.Name}", 480, 390, 1, onClose, 0);

        var box = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(box, 16, 16, 16, 16);

        var nameEntry = GtkUi.Entry(existing?.Name ?? "", "ovh3");
        var hostEntry = GtkUi.Entry(existing?.Host ?? "", "server.example.com");
        var userEntry = GtkUi.Entry(existing?.User ?? "ubuntu", "ubuntu");
        var portEntry = GtkUi.Entry((existing?.Port ?? 22).ToString(CultureInfo.InvariantCulture), "22");
        var keyEntry = GtkUi.Entry(existing?.IdentityFile ?? "", "~/.ssh/id_ed25519 (optional)");
        var rootEntry = GtkUi.Entry(existing?.ProjectsRoot ?? "~/projets", "~/projets");
        var errLbl = GtkUi.Label("", cssClass: "tl-attention tl-small", wrap: true);

        void Row(string lbl, nint entry)
        {
            var r = GtkUi.Box(vertical: false, spacing: 8);
            var l = GtkUi.Label(lbl, cssClass: "tl-small tl-muted");
            LinuxNative.tl_gtk_widget_set_size_request(l, 115, -1);
            LinuxNative.tl_gtk_widget_set_expand(entry, 1, 0);
            LinuxNative.tl_gtk_box_append(r, l);
            LinuxNative.tl_gtk_box_append(r, entry);
            LinuxNative.tl_gtk_box_append(box, r);
        }

        Row("Display Name :", nameEntry);
        Row("Host / IP :", hostEntry);
        Row("User :", userEntry);
        Row("Port :", portEntry);
        Row("SSH Key Path :", keyEntry);
        Row("Projects Root :", rootEntry);
        LinuxNative.tl_gtk_box_append(box, errLbl);

        var btns = GtkUi.Box(vertical: false, spacing: 8);
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(btns, sp);
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Cancel", () => { LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; }));
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Save Connection", () =>
        {
            var name = GtkUi.GetEntryText(nameEntry).Trim();
            var host = GtkUi.GetEntryText(hostEntry).Trim();
            var user = GtkUi.GetEntryText(userEntry).Trim();
            var port = int.TryParse(GtkUi.GetEntryText(portEntry).Trim(), out var p) ? p : 22;
            var key = GtkUi.GetEntryText(keyEntry).Trim();
            var root = GtkUi.GetEntryText(rootEntry).Trim();
            if (string.IsNullOrEmpty(name)) name = host;
            if (string.IsNullOrEmpty(root)) root = "~/Projects";

            var candidate = new SshConnection(existing?.Id ?? Guid.NewGuid(), name, host, user, port, key, root);
            try
            {
                _ = candidate.Arguments(interactive: false);
            }
            catch (Exception ex)
            {
                LinuxNative.tl_gtk_label_set_text(errLbl, ex.Message);
                return;
            }

            if (existing is null)
            {
                state.Connections.Add(candidate);
            }
            else
            {
                var idx = state.Connections.FindIndex(c => c.Id == existing.Id);
                if (idx >= 0) state.Connections[idx] = candidate;
                SshSessions.InvalidatePrepared(existing);
            }

            LinuxNative.tl_gtk_window_destroy(dlg);
            dlg = 0;
            onWorkspaceDirty();
            onConnectionsChanged();
            RenderConnectionsTab();
        }, cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(box, btns);

        LinuxNative.tl_gtk_window_set_child(dlg, box);
        LinuxNative.tl_gtk_window_present(dlg);
    }

    private async Task TestSshConnectionAsync(SshConnection conn)
    {
        var sw = Stopwatch.StartNew();
        try
        {
            var cmd = new ConsoleCommand(
                ExecutionLocation.SshExe,
                [.. conn.Arguments(false), ExecutionLocation.RemotePathExport + "uname -sr && (tmux -V || echo 'tmux missing')"]);
            var outBytes = await CommandRunner.Run(cmd, seconds: 12);
            sw.Stop();
            var info = CommandRunner.Decode(outBytes).Trim();
            GtkDialogs.ShowInfo(parentWindow, $"SSH OK · {conn.Name}",
                $"Connected in {sw.ElapsedMilliseconds} ms:\n{info}");
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, $"SSH Failed · {conn.Name}", ex.Message);
        }
    }

    private async Task RemoveConnectionInteractiveAsync(SshConnection conn)
    {
        var hasItems = state.Projects.Any(p => p.Location.ConnectionId == conn.Id) ||
                       state.Sessions.Any(s => s.Location.ConnectionId == conn.Id);
        var msg = hasItems
            ? $"Remove SSH connection '{conn.Name}' and detach its saved remote projects/sessions from Termiable?"
            : $"Remove SSH connection '{conn.Name}'?";

        var ok = await GtkDialogs.ConfirmAsync(parentWindow, "Remove SSH Connection", msg, "Remove", destructive: true);
        if (!ok) return;

        state.Projects.RemoveAll(p => p.Location.ConnectionId == conn.Id);
        state.Spaces.RemoveAll(s => s.ConnectionId == conn.Id);
        state.Sessions.RemoveAll(s => s.Location.ConnectionId == conn.Id);
        state.Connections.RemoveAll(c => c.Id == conn.Id);
        if (state.ActiveConnectionId == conn.Id) state.ActiveConnectionId = null;
        if (state.Preferences.KanbanConnectionId == conn.Id) state.Preferences.KanbanConnectionId = null;

        onWorkspaceDirty();
        onConnectionsChanged();
        RenderConnectionsTab();
    }

    // =========================================================================
    // TAB 4: AGENTS (Agent Browser MCP + Password for Agents + Skills Status)
    // =========================================================================

    private async Task RefreshAndRenderAgentsTabAsync(bool force)
    {
        var results = await skillInstaller.EnrollAsync(ExecutionLocation.Home, force: force);
        GtkUi.Dispatch(() =>
        {
            cachedSkills = results;
            RenderAgentsTab();
        });
    }

    private void RenderAgentsTab()
    {
        LinuxNative.tl_gtk_box_clear(agentsBox);

        // Agent Browser MCP
        LinuxNative.tl_gtk_box_append(agentsBox, GtkUi.Label("EMBEDDED AGENT BROWSER (MCP)", cssClass: "tl-section-title"));
        var browserCard = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-card");
        LinuxNative.tl_gtk_box_append(browserCard, GtkUi.Check(
            "Enable Agent Browser (mimpli_browser MCP) for local Codex, Claude Code, AGY & Pi terminals",
            state.Preferences.AgentBrowser,
            enabled =>
            {
                state.Preferences.AgentBrowser = enabled;
                onWorkspaceDirty();
            }));
        LinuxNative.tl_gtk_box_append(browserCard, GtkUi.Label(
            "Each local terminal pane receives an isolated capability token so agents can inspect and automate only the WebKitGTK Chrome tabs they open.",
            cssClass: "tl-muted tl-small", wrap: true));

        var pfaActive = PasswordBrokerClient.IsAvailable();
        LinuxNative.tl_gtk_box_append(browserCard, GtkUi.Label(
            pfaActive
                ? "🔑 Password for Agents companion: Connected (Unix socket active)"
                : "🔑 Password for Agents companion: Not detected",
            cssClass: pfaActive ? "tl-add tl-small" : "tl-muted tl-small"));
        LinuxNative.tl_gtk_box_append(agentsBox, browserCard);

        // Installed Skills
        var skillsHdr = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(skillsHdr, GtkUi.Label("INSTALLED MIMPLI AGENT SKILLS", cssClass: "tl-section-title"));
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(skillsHdr, sp);
        LinuxNative.tl_gtk_box_append(skillsHdr, GtkUi.Button("↻ Verify / Reinstall Skills",
            () => _ = RefreshAndRenderAgentsTabAsync(force: true), cssClass: "tl-btn-flat tl-small"));
        LinuxNative.tl_gtk_box_append(agentsBox, skillsHdr);

        foreach (var item in cachedSkills)
        {
            var card = GtkUi.Box(vertical: true, spacing: 4, cssClass: "tl-card");
            var row = GtkUi.Box(vertical: false, spacing: 8);
            LinuxNative.tl_gtk_box_append(row, GtkUi.Label(item.Agent.ToUpperInvariant(), cssClass: "tl-bold"));
            LinuxNative.tl_gtk_box_append(row, GtkUi.Label(item.State, cssClass: "tl-pill tl-mono tl-small"));
            LinuxNative.tl_gtk_box_append(card, row);
            LinuxNative.tl_gtk_box_append(card, GtkUi.Label(item.Path, cssClass: "tl-mono tl-small tl-muted", selectable: true));
            if (!string.IsNullOrEmpty(item.Message))
                LinuxNative.tl_gtk_box_append(card, GtkUi.Label(item.Message, cssClass: "tl-small tl-muted", wrap: true));
            LinuxNative.tl_gtk_box_append(agentsBox, card);
        }
    }
}
