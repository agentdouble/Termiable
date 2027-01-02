using System.Diagnostics;
using System.Globalization;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Control;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Terminal;
using Termiable.Core.Workspace;
using Termiable.Linux.Cto;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;
using Termiable.Linux.Voice;

namespace Termiable.Linux.Views;

/// <summary>
/// Searchable 2-column Settings Hub aligned with macOS and Windows:
/// Apparence et terminal, CTO, Notifications, Serveurs MCP, Voix et dictée,
/// Connexions SSH, Raccourcis, Agents et skills.
/// </summary>
internal sealed class LinuxSettingsView
{
    public static readonly (string Key, string Label, string DefaultBinding)[] DefaultShortcuts =
    [
        ("open_cto", "Ouvrir CTO", "Ctrl+Shift+C"),
        ("cto_dictation", "Dictée vocale CTO", "Ctrl+Shift+M"),
        ("toggle_sidebar", "Afficher / masquer la barre latérale", "Ctrl+B"),
        ("new_terminal_tab", "Nouvel onglet Terminal", "Ctrl+T"),
        ("new_chatable_tab", "Nouvel onglet Chatable", "Ctrl+Shift+T"),
        ("standalone_terminal", "Fenêtre terminal autonome", "Ctrl+Alt+N"),
        ("split_right", "Diviser le terminal à droite", "Ctrl+Shift+D"),
        ("split_down", "Diviser le terminal en bas", "Ctrl+Shift+E"),
        ("open_settings", "Ouvrir les réglages", "Ctrl+,"),
        ("jump_agent_1_9", "Aller à l’agent actif 1..9", "Ctrl+1..9"),
        ("explorer_save", "Enregistrer dans l’explorateur", "Ctrl+S"),
        ("explorer_find", "Rechercher dans le fichier / diff", "Ctrl+F")
    ];

    private sealed record SettingsSection(string Id, string Title, string Keywords, Action Render);

    private readonly WorkspaceState state;
    private readonly WorkspaceStore store;
    private readonly Worktrees worktrees;
    private readonly SkillInstaller skillInstaller;
    private readonly nint parentWindow;
    private readonly Func<TerminalPalette> terminalPaletteProvider;
    private readonly Func<CtoAgentCatalog> ctoCatalogProvider;
    private readonly Func<LinuxCtoNotificationService> notificationServiceProvider;
    private readonly Action onAppearanceChanged;
    private readonly Action onConnectionsChanged;
    private readonly Action onCtoSettingsChanged;
    private readonly Action onWorkspaceDirty;

    private readonly SettingsSection[] sections;
    private readonly nint navListBox;
    private readonly nint searchEntry;
    private readonly nint detailContentBox;

    private LinuxNative.DrawCb? termPreviewDrawCb;
    private nint termPreviewCanvas;
    private IReadOnlyList<SkillInstallResult> cachedSkills = [];
    private LinuxVoiceProbeResult? cachedVoiceProbe;
    private string activeSectionId = "appearance";

    public nint RootWidget { get; }

    public LinuxSettingsView(
        WorkspaceState state,
        WorkspaceStore store,
        SkillInstaller skillInstaller,
        nint parentWindow,
        Func<TerminalPalette> terminalPaletteProvider,
        Func<CtoAgentCatalog> ctoCatalogProvider,
        Func<LinuxCtoNotificationService> notificationServiceProvider,
        Action onAppearanceChanged,
        Action onConnectionsChanged,
        Action onCtoSettingsChanged,
        Action onWorkspaceDirty)
    {
        this.state = state;
        this.store = store;
        this.skillInstaller = skillInstaller;
        this.parentWindow = parentWindow;
        this.terminalPaletteProvider = terminalPaletteProvider;
        this.ctoCatalogProvider = ctoCatalogProvider;
        this.notificationServiceProvider = notificationServiceProvider;
        this.onAppearanceChanged = onAppearanceChanged;
        this.onConnectionsChanged = onConnectionsChanged;
        this.onCtoSettingsChanged = onCtoSettingsChanged;
        this.onWorkspaceDirty = onWorkspaceDirty;
        worktrees = new Worktrees(state, store);

        sections =
        [
            new("appearance", "Apparence et terminal", "apparence theme jour nuit systeme palette police scrollback projets worktrees", RenderAppearanceSection),
            new("cto", "CTO", "cto orchestrateur workers dynamique modele effort agy claude codex opencode pi terra ecran peekaboo", RenderCtoSection),
            new("notifications", "Notifications", "notifications cto alerte son arriere-plan worker erreur notify-send", RenderNotificationsSection),
            new("mcp", "Serveurs MCP", "mcp serveurs cto workers agy claude codex opencode pi stdio http sse", RenderMcpSection),
            new("voice", "Voix et dictée", "voix dictee micro microphone whisper faster-whisper pipewire pw-record arecord", RenderVoiceSection),
            new("connections", "Connexions SSH", "ssh machines serveur distant cle hote port", RenderConnectionsSection),
            new("shortcuts", "Raccourcis", "raccourcis clavier ctrl shortcut", RenderShortcutsSection),
            new("agents", "Agents et skills", "agent browser mcp password skills codex claude agy opencode pi", () => _ = RefreshAndRenderAgentsSectionAsync(force: false))
        ];

        RootWidget = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 1);

        var topBar = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-toolbar");
        LinuxNative.tl_gtk_box_append(topBar, GtkUi.Label("RÉGLAGES", cssClass: "tl-section-title"));
        LinuxNative.tl_gtk_box_append(RootWidget, topBar);

        var bodyRow = GtkUi.Box(vertical: false, spacing: 0);
        LinuxNative.tl_gtk_widget_set_expand(bodyRow, 1, 1);

        // Left navigation rail with live search filter
        var navCol = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-settings-nav");
        LinuxNative.tl_gtk_widget_set_size_request(navCol, 210, -1);
        LinuxNative.tl_gtk_widget_set_expand(navCol, 0, 1);

        searchEntry = GtkUi.Entry("", "Rechercher…", onChanged: _ => RenderNavList());
        LinuxNative.tl_gtk_box_append(navCol, searchEntry);

        navListBox = GtkUi.Box(vertical: true, spacing: 3);
        LinuxNative.tl_gtk_box_append(navCol, GtkUi.Scrolled(navListBox, hPolicy: 1, vPolicy: 0, hexpand: true, vexpand: true));
        LinuxNative.tl_gtk_box_append(bodyRow, navCol);

        // Right detail pane
        detailContentBox = GtkUi.Box(vertical: true, spacing: 12);
        LinuxNative.tl_gtk_widget_set_margins(detailContentBox, 18, 24, 24, 24);
        var detailScroll = GtkUi.Scrolled(detailContentBox);
        LinuxNative.tl_gtk_box_append(bodyRow, detailScroll);

        LinuxNative.tl_gtk_box_append(RootWidget, bodyRow);

        SelectSection("appearance");
    }

    public void SelectConnectionsTab() => SelectSection("connections");
    public void SelectCtoTab() => SelectSection("cto");

    public void SelectSection(string id)
    {
        if (sections.All(s => s.Id != id))
            id = "appearance";
        activeSectionId = id;
        RenderNavList();
        RenderActiveSection();
    }

    public void RefreshCurrentTab() => RenderActiveSection();

    private void RenderNavList()
    {
        LinuxNative.tl_gtk_box_clear(navListBox);
        var query = GtkUi.GetEntryText(searchEntry).Trim();

        var visible = sections
            .Where(s => query.Length == 0 ||
                        s.Title.Contains(query, StringComparison.OrdinalIgnoreCase) ||
                        s.Keywords.Contains(query, StringComparison.OrdinalIgnoreCase))
            .ToArray();

        if (visible.Length > 0 && visible.All(s => s.Id != activeSectionId))
        {
            activeSectionId = visible[0].Id;
            RenderActiveSection();
        }

        foreach (var sec in visible)
        {
            var captured = sec;
            var css = sec.Id == activeSectionId
                ? "tl-settings-nav-btn tl-settings-nav-active"
                : "tl-settings-nav-btn";
            var btn = GtkUi.LeftButton(sec.Title, () => SelectSection(captured.Id), cssClass: css);
            LinuxNative.tl_gtk_box_append(navListBox, btn);
        }
    }

    private void RenderActiveSection()
    {
        var current = sections.FirstOrDefault(s => s.Id == activeSectionId) ?? sections[0];
        current.Render();
    }

    // =========================================================================
    // 1. APPARENCE ET TERMINAL
    // =========================================================================

    private void RenderAppearanceSection()
    {
        LinuxNative.tl_gtk_box_clear(detailContentBox);
        var prefs = state.Preferences;

        LinuxNative.tl_gtk_box_append(detailContentBox, GtkUi.Label("APPARENCE", cssClass: "tl-section-title"));
        var modeRow = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card");
        LinuxNative.tl_gtk_box_append(modeRow, GtkUi.Label("Thème :", cssClass: "tl-bold"));
        foreach (var (label, mode) in new[]
        {
            ("Système", InterfaceAppearanceMode.System),
            ("Jour", InterfaceAppearanceMode.Day),
            ("Nuit", InterfaceAppearanceMode.Night)
        })
        {
            var captured = mode;
            var active = prefs.AppearanceMode == mode;
            LinuxNative.tl_gtk_box_append(modeRow, GtkUi.Button(label, () =>
            {
                prefs.AppearanceMode = captured;
                onWorkspaceDirty();
                onAppearanceChanged();
                RenderAppearanceSection();
            }, cssClass: active ? "tl-btn-selected" : ""));
        }
        LinuxNative.tl_gtk_box_append(detailContentBox, modeRow);

        LinuxNative.tl_gtk_box_append(detailContentBox, GtkUi.Label("TERMINAL", cssClass: "tl-section-title"));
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
                RenderAppearanceSection();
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

            LinuxNative.tl_gtk_box_append(hexRow, GtkUi.Label("Fond :", cssClass: "tl-small tl-muted"));
            LinuxNative.tl_gtk_box_append(hexRow, bgEntry);
            LinuxNative.tl_gtk_box_append(hexRow, GtkUi.Label("Texte :", cssClass: "tl-small tl-muted"));
            LinuxNative.tl_gtk_box_append(hexRow, fgEntry);
            LinuxNative.tl_gtk_box_append(hexRow, GtkUi.Label("Sélection :", cssClass: "tl-small tl-muted"));
            LinuxNative.tl_gtk_box_append(hexRow, selEntry);
            LinuxNative.tl_gtk_box_append(hexRow, GtkUi.Button("Appliquer", () =>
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

        var metricsRow = GtkUi.Box(vertical: false, spacing: 10);
        var fontLbl = GtkUi.Label($"{prefs.FontSize:F1} pt", cssClass: "tl-pill tl-mono");
        LinuxNative.tl_gtk_box_append(metricsRow, GtkUi.Label("Police :", cssClass: "tl-small tl-muted"));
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

        var histEntry = GtkUi.Entry(prefs.History.ToString(CultureInfo.InvariantCulture), "2000");
        LinuxNative.tl_gtk_widget_set_size_request(histEntry, 90, -1);
        LinuxNative.tl_gtk_box_append(metricsRow, GtkUi.Label("Historique :", cssClass: "tl-small tl-muted"));
        LinuxNative.tl_gtk_box_append(metricsRow, histEntry);
        LinuxNative.tl_gtk_box_append(metricsRow, GtkUi.Button("Enregistrer", () =>
        {
            if (int.TryParse(GtkUi.GetEntryText(histEntry), out var h))
            {
                prefs.History = Math.Clamp(h, 500, 50_000);
                onWorkspaceDirty();
            }
        }, cssClass: "tl-btn-flat tl-small"));
        LinuxNative.tl_gtk_box_append(termCard, metricsRow);
        LinuxNative.tl_gtk_box_append(detailContentBox, termCard);

        LinuxNative.tl_gtk_box_append(detailContentBox, GtkUi.Label("DOSSIER PROJETS PAR DÉFAUT", cssClass: "tl-section-title"));
        var projDirCard = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card");
        var projEntry = GtkUi.Entry(prefs.ProjectsRoot, "~/Projects");
        LinuxNative.tl_gtk_widget_set_expand(projEntry, 1, 0);
        LinuxNative.tl_gtk_box_append(projDirCard, projEntry);
        LinuxNative.tl_gtk_box_append(projDirCard, GtkUi.Button("Parcourir…", () =>
        {
            _ = Task.Run(async () =>
            {
                var chosen = await GtkUi.InvokeAsync(() =>
                    GtkDialogs.PickFolderAsync(parentWindow, "Dossier projets par défaut",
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
        LinuxNative.tl_gtk_box_append(projDirCard, GtkUi.Button("Enregistrer", () =>
        {
            var raw = GtkUi.GetEntryText(projEntry).Trim();
            if (!string.IsNullOrEmpty(raw))
            {
                prefs.ProjectsRoot = AppChannel.ExpandHome(raw);
                onWorkspaceDirty();
            }
        }, cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(detailContentBox, projDirCard);

        if (state.Archives.Count > 0)
        {
            LinuxNative.tl_gtk_box_append(detailContentBox, GtkUi.Label($"WORKTREES ARCHIVÉS ({state.Archives.Count})", cssClass: "tl-section-title"));
            foreach (var arch in state.Archives.ToArray())
            {
                var captured = arch;
                var aCard = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-card");
                var loc = arch.Moved ? arch.Destination : arch.Worktree.Root;
                var infoCol = GtkUi.Box(vertical: true, spacing: 2);
                LinuxNative.tl_gtk_widget_set_expand(infoCol, 1, 0);
                LinuxNative.tl_gtk_box_append(infoCol, GtkUi.Label($"{arch.ProjectName} · {arch.Worktree.Branch}", cssClass: "tl-bold"));
                LinuxNative.tl_gtk_box_append(infoCol, GtkUi.Label(loc.Directory, cssClass: "tl-mono tl-small tl-muted", ellipsize: true));
                LinuxNative.tl_gtk_box_append(aCard, infoCol);

                var statusBadge = GtkUi.Label("…", cssClass: "tl-pill tl-mono tl-small");
                LinuxNative.tl_gtk_box_append(aCard, statusBadge);
                _ = Task.Run(async () =>
                {
                    var dirty = await worktrees.IsDirty(captured);
                    var bytes = await worktrees.Size(captured);
                    var mb = $"{bytes / (1024.0 * 1024.0):F1} Mo";
                    GtkUi.Dispatch(() =>
                        LinuxNative.tl_gtk_label_set_text(statusBadge, dirty ? $"{mb} · Modifié" : $"{mb} · Propre"));
                });

                if (loc.Kind == HostKind.Local)
                    LinuxNative.tl_gtk_box_append(aCard, GtkUi.Button("Ouvrir", () => GtkUi.OpenInFileManager(loc.Directory), cssClass: "tl-btn-flat tl-small"));
                LinuxNative.tl_gtk_box_append(aCard, GtkUi.Button("Supprimer", () => _ = DeleteArchivedWorktreeAsync(captured), cssClass: "tl-btn-danger tl-small"));
                LinuxNative.tl_gtk_box_append(detailContentBox, aCard);
            }
        }
    }

    // =========================================================================
    // 2. CTO (Orchestrateur, Mode dynamique workers 4 niveaux, Écran)
    // =========================================================================

    private void RenderCtoSection()
    {
        LinuxNative.tl_gtk_box_clear(detailContentBox);
        var catalog = ctoCatalogProvider();
        _ = catalog.RefreshAsync(state.Cto.OrchestratorLocation, state.Connections);

        var hdr = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(hdr, GtkUi.Label("CONFIGURATION CTO", cssClass: "tl-section-title"));
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(hdr, sp);
        LinuxNative.tl_gtk_box_append(hdr, GtkUi.Button("↻ Actualiser les modèles", () =>
        {
            _ = catalog.RefreshAsync(state.Cto.OrchestratorLocation, state.Connections)
                .ContinueWith(_ => GtkUi.Dispatch(() => { if (activeSectionId == "cto") RenderCtoSection(); }));
        }, cssClass: "tl-btn-flat tl-small"));
        LinuxNative.tl_gtk_box_append(detailContentBox, hdr);

        var card = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-card");
        var ctoSettings = new LinuxCtoSettingsView(state.Cto, catalog, () =>
        {
            onCtoSettingsChanged();
            onWorkspaceDirty();
        });
        LinuxNative.tl_gtk_box_append(card, ctoSettings.RootWidget);
        LinuxNative.tl_gtk_box_append(detailContentBox, card);
    }

    // =========================================================================
    // 3. NOTIFICATIONS CTO CONFIGURABLES
    // =========================================================================

    private void RenderNotificationsSection()
    {
        LinuxNative.tl_gtk_box_clear(detailContentBox);
        var prefs = state.Cto.Notifications;

        var hdr = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(hdr, GtkUi.Label("NOTIFICATIONS CTO", cssClass: "tl-section-title"));
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(hdr, sp);
        LinuxNative.tl_gtk_box_append(hdr, GtkUi.Button("Tester", () =>
        {
            if (!notificationServiceProvider().SendTestNotification(prefs.PlaySound))
                GtkDialogs.ShowInfo(parentWindow, "Notifications Linux", "`notify-send` est introuvable (paquet `libnotify-bin` ou `libnotify`).");
        }, cssClass: "tl-btn-flat tl-small"));
        LinuxNative.tl_gtk_box_append(detailContentBox, hdr);

        var primaryCard = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-card");
        LinuxNative.tl_gtk_box_append(primaryCard, GtkUi.Check("Activer les notifications CTO", prefs.IsEnabled, val =>
        {
            prefs.IsEnabled = val;
            onWorkspaceDirty();
            RenderNotificationsSection();
        }));
        if (!LinuxCtoNotificationService.IsNotifySendAvailable)
        {
            LinuxNative.tl_gtk_box_append(primaryCard, GtkUi.Label(
                "`notify-send` non détecté (installer `libnotify-bin`).",
                cssClass: "tl-attention tl-small"));
        }
        LinuxNative.tl_gtk_box_append(detailContentBox, primaryCard);

        LinuxNative.tl_gtk_box_append(detailContentBox, GtkUi.Label("ÉVÉNEMENTS", cssClass: "tl-section-title"));
        var eventsCard = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-card");
        var msgChk = GtkUi.Check("Nouveau message CTO", prefs.NotifyOnCtoMessage, v => { prefs.NotifyOnCtoMessage = v; onWorkspaceDirty(); });
        var okChk = GtkUi.Check("Fin d’un agent worker", prefs.NotifyOnWorkerSuccess, v => { prefs.NotifyOnWorkerSuccess = v; onWorkspaceDirty(); });
        var errChk = GtkUi.Check("Erreur d’un agent worker", prefs.NotifyOnWorkerError, v => { prefs.NotifyOnWorkerError = v; onWorkspaceDirty(); });
        LinuxNative.tl_gtk_widget_set_sensitive(msgChk, prefs.IsEnabled ? 1 : 0);
        LinuxNative.tl_gtk_widget_set_sensitive(okChk, prefs.IsEnabled ? 1 : 0);
        LinuxNative.tl_gtk_widget_set_sensitive(errChk, prefs.IsEnabled ? 1 : 0);
        LinuxNative.tl_gtk_box_append(eventsCard, msgChk);
        LinuxNative.tl_gtk_box_append(eventsCard, okChk);
        LinuxNative.tl_gtk_box_append(eventsCard, errChk);
        LinuxNative.tl_gtk_box_append(detailContentBox, eventsCard);

        LinuxNative.tl_gtk_box_append(detailContentBox, GtkUi.Label("COMPORTEMENT", cssClass: "tl-section-title"));
        var behavCard = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-card");
        var soundChk = GtkUi.Check("Son de notification", prefs.PlaySound, v => { prefs.PlaySound = v; onWorkspaceDirty(); });
        var bgChk = GtkUi.Check("Uniquement quand Termiable est en arrière-plan", prefs.OnlyWhenInBackground, v => { prefs.OnlyWhenInBackground = v; onWorkspaceDirty(); });
        LinuxNative.tl_gtk_widget_set_sensitive(soundChk, prefs.IsEnabled ? 1 : 0);
        LinuxNative.tl_gtk_widget_set_sensitive(bgChk, prefs.IsEnabled ? 1 : 0);
        LinuxNative.tl_gtk_box_append(behavCard, soundChk);
        LinuxNative.tl_gtk_box_append(behavCard, bgChk);
        LinuxNative.tl_gtk_box_append(detailContentBox, behavCard);
    }

    // =========================================================================
    // 4. SERVEURS MCP (Branchés au CTO et aux Workers — lecture seule sans secrets)
    // =========================================================================

    private void RenderMcpSection()
    {
        LinuxNative.tl_gtk_box_clear(detailContentBox);

        var ctx = McpInspectionContext.FromCtoState(state.Cto.AgentKind, state.Cto.WorkerSettings);
        var snap = McpServerInspector.Inspect(context: ctx);

        var ctoHdr = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(ctoHdr, GtkUi.Label($"CTO · {ctx.CtoRuntime.DisplayTitle().ToUpperInvariant()}", cssClass: "tl-section-title"));
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(ctoHdr, sp);
        LinuxNative.tl_gtk_box_append(ctoHdr, GtkUi.Button("↻ Actualiser", RenderMcpSection, cssClass: "tl-btn-flat tl-small"));
        LinuxNative.tl_gtk_box_append(detailContentBox, ctoHdr);

        AppendMcpGroupCard(snap.CtoServers, showRuntime: false, emptyLabel: $"Aucun serveur MCP pour {ctx.CtoRuntime.DisplayTitle()}");

        LinuxNative.tl_gtk_box_append(detailContentBox, GtkUi.Label($"WORKERS · {ctx.WorkersMode.Summary.ToUpperInvariant()}", cssClass: "tl-section-title"));
        AppendMcpGroupCard(snap.WorkerServers, showRuntime: ctx.WorkerRuntimes.Count > 1, emptyLabel: "Aucun serveur MCP pour les Workers");
    }

    private void AppendMcpGroupCard(IReadOnlyList<McpServerEntry> entries, bool showRuntime, string emptyLabel)
    {
        var card = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-card");
        if (entries.Count == 0)
        {
            LinuxNative.tl_gtk_box_append(card, GtkUi.Label(emptyLabel, cssClass: "tl-muted tl-small"));
            LinuxNative.tl_gtk_box_append(detailContentBox, card);
            return;
        }

        for (var i = 0; i < entries.Count; i++)
        {
            if (i > 0) LinuxNative.tl_gtk_box_append(card, GtkUi.Divider());
            var entry = entries[i];
            var row = GtkUi.Box(vertical: false, spacing: 10);

            var left = GtkUi.Box(vertical: true, spacing: 2);
            LinuxNative.tl_gtk_widget_set_expand(left, 1, 0);

            var titleRow = GtkUi.Box(vertical: false, spacing: 6);
            LinuxNative.tl_gtk_box_append(titleRow, GtkUi.Label(entry.Name, cssClass: "tl-bold"));
            if (showRuntime)
                LinuxNative.tl_gtk_box_append(titleRow, GtkUi.Label(entry.Runtime.DisplayTitle(), cssClass: "tl-pill tl-mono"));
            LinuxNative.tl_gtk_box_append(titleRow, GtkUi.Label(entry.Transport.ToLabel(), cssClass: "tl-pill tl-mono"));
            LinuxNative.tl_gtk_box_append(left, titleRow);

            LinuxNative.tl_gtk_box_append(left, GtkUi.Label($"{entry.TargetSummary} · {entry.SourcePath}", cssClass: "tl-mono tl-small tl-muted", ellipsize: true));
            LinuxNative.tl_gtk_box_append(row, left);

            var statusLbl = GtkUi.Label(entry.IsEnabled ? "● Actif" : "○ Désactivé",
                cssClass: entry.IsEnabled ? "tl-mcp-dot-on tl-small" : "tl-mcp-dot-off tl-small");
            LinuxNative.tl_gtk_box_append(row, statusLbl);
            LinuxNative.tl_gtk_box_append(card, row);
        }

        LinuxNative.tl_gtk_box_append(detailContentBox, card);
    }

    // =========================================================================
    // 5. VOIX ET DICTÉE LINUX
    // =========================================================================

    private void RenderVoiceSection()
    {
        LinuxNative.tl_gtk_box_clear(detailContentBox);

        var hdr = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(hdr, GtkUi.Label("DICTÉE VOCALE LINUX", cssClass: "tl-section-title"));
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(hdr, sp);
        LinuxNative.tl_gtk_box_append(hdr, GtkUi.Button("↻ Vérifier", () =>
        {
            cachedVoiceProbe = null;
            RenderVoiceSection();
        }, cssClass: "tl-btn-flat tl-small"));
        LinuxNative.tl_gtk_box_append(detailContentBox, hdr);

        var card = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-card");
        if (cachedVoiceProbe is null)
        {
            LinuxNative.tl_gtk_box_append(card, GtkUi.Label("Vérification des outils audio et STT…", cssClass: "tl-muted tl-small"));
            LinuxNative.tl_gtk_box_append(detailContentBox, card);
            _ = Task.Run(async () =>
            {
                var probe = await LinuxDictationService.ProbeAsync().ConfigureAwait(false);
                GtkUi.Dispatch(() =>
                {
                    cachedVoiceProbe = probe;
                    if (activeSectionId == "voice")
                        RenderVoiceSection();
                });
            });
            return;
        }

        var p = cachedVoiceProbe;
        LinuxNative.tl_gtk_box_append(card, GtkUi.Label(
            p.Ready ? "● Prêt" : "○ Configuration requise",
            cssClass: p.Ready ? "tl-add tl-bold" : "tl-attention tl-bold"));
        LinuxNative.tl_gtk_box_append(card, GtkUi.Label(p.Summary, cssClass: "tl-small", wrap: true));

        void MetaRow(string k, string? v)
        {
            var r = GtkUi.Box(vertical: false, spacing: 8);
            var kl = GtkUi.Label(k, cssClass: "tl-small tl-muted");
            LinuxNative.tl_gtk_widget_set_size_request(kl, 120, -1);
            LinuxNative.tl_gtk_box_append(r, kl);
            LinuxNative.tl_gtk_box_append(r, GtkUi.Label(string.IsNullOrWhiteSpace(v) ? "Non détecté" : v, cssClass: "tl-mono tl-small", selectable: true));
            LinuxNative.tl_gtk_box_append(card, r);
        }

        MetaRow("Capture audio", p.RecorderTool);
        MetaRow("Moteur STT", p.SttBackend);
        MetaRow("Modèle", p.ModelName);
        MetaRow("Raccourci CTO", "Ctrl+Shift+M");

        if (!p.Ready && LinuxDictationService.ResolveSetupScript() is { } setupScript)
        {
            LinuxNative.tl_gtk_box_append(card, GtkUi.Divider());
            var cmd = $"bash \"{setupScript}\"";
            var cmdRow = GtkUi.Box(vertical: false, spacing: 8);
            var cmdLbl = GtkUi.Label(cmd, cssClass: "tl-mono tl-small tl-muted", selectable: true, ellipsize: true);
            LinuxNative.tl_gtk_widget_set_expand(cmdLbl, 1, 0);
            LinuxNative.tl_gtk_box_append(cmdRow, cmdLbl);
            LinuxNative.tl_gtk_box_append(cmdRow, GtkUi.Button("Copier", () => LinuxNative.tl_gtk_clipboard_set_text(cmd), cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(card, cmdRow);
        }

        LinuxNative.tl_gtk_box_append(detailContentBox, card);
    }

    // =========================================================================
    // 6. CONNEXIONS SSH
    // =========================================================================

    private void RenderConnectionsSection()
    {
        LinuxNative.tl_gtk_box_clear(detailContentBox);

        var hdr = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(hdr, GtkUi.Label($"MACHINES SSH ({state.Connections.Count})", cssClass: "tl-section-title"));
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(hdr, sp);
        LinuxNative.tl_gtk_box_append(hdr, GtkUi.Button("+ Ajouter SSH", () => ShowConnectionEditorModal(null), cssClass: "tl-btn-primary tl-small"));
        LinuxNative.tl_gtk_box_append(detailContentBox, hdr);

        if (state.Connections.Count == 0)
        {
            LinuxNative.tl_gtk_box_append(detailContentBox, GtkUi.Label("Aucune machine SSH configurée.", cssClass: "tl-muted tl-small"));
            return;
        }

        for (var i = 0; i < state.Connections.Count; i++)
        {
            var conn = state.Connections[i];
            var captured = conn;
            var card = GtkUi.Box(vertical: false, spacing: 10, cssClass: "tl-card");

            LinuxNative.tl_gtk_box_append(card, GtkUi.Label($"[{WorkspaceTheme.Monogram(conn.Name)}]",
                cssClass: $"tl-mono tl-machine-accent-{i % WorkspaceTheme.MachineAccents.Length}"));

            var info = GtkUi.Box(vertical: true, spacing: 2);
            LinuxNative.tl_gtk_widget_set_expand(info, 1, 0);
            var targetSpec = string.IsNullOrEmpty(conn.User) ? $"{conn.Host}:{conn.Port}" : $"{conn.User}@{conn.Host}:{conn.Port}";
            LinuxNative.tl_gtk_box_append(info, GtkUi.Label($"{conn.Name} · {targetSpec}", cssClass: "tl-bold"));
            var sub = conn.ProjectsRoot + (string.IsNullOrEmpty(conn.IdentityFile) ? "" : $" · {conn.IdentityFile}");
            LinuxNative.tl_gtk_box_append(info, GtkUi.Label(sub, cssClass: "tl-mono tl-small tl-muted", ellipsize: true));
            LinuxNative.tl_gtk_box_append(card, info);

            LinuxNative.tl_gtk_box_append(card, GtkUi.Button("Tester", () => _ = TestSshConnectionAsync(captured), cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(card, GtkUi.Button("Modifier…", () => ShowConnectionEditorModal(captured), cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(card, GtkUi.Button("Retirer…", () => _ = RemoveConnectionInteractiveAsync(captured), cssClass: "tl-btn-danger tl-small"));
            LinuxNative.tl_gtk_box_append(detailContentBox, card);
        }
    }

    // =========================================================================
    // 7. RACCOURCIS CLAVIER
    // =========================================================================

    private void RenderShortcutsSection()
    {
        LinuxNative.tl_gtk_box_clear(detailContentBox);

        var hdr = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(hdr, GtkUi.Label("RACCOURCIS CLAVIER", cssClass: "tl-section-title"));
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(hdr, sp);
        LinuxNative.tl_gtk_box_append(hdr, GtkUi.Button("Réinitialiser", () =>
        {
            state.Preferences.Shortcuts.Clear();
            onWorkspaceDirty();
            RenderShortcutsSection();
        }, cssClass: "tl-btn-flat tl-small"));
        LinuxNative.tl_gtk_box_append(detailContentBox, hdr);

        var card = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-card");
        for (var i = 0; i < DefaultShortcuts.Length; i++)
        {
            if (i > 0) LinuxNative.tl_gtk_box_append(card, GtkUi.Divider());
            var (key, label, defBinding) = DefaultShortcuts[i];
            var capturedKey = key;
            var capturedLabel = label;
            var current = state.Preferences.Shortcuts.TryGetValue(key, out var custom) && !string.IsNullOrWhiteSpace(custom)
                ? custom
                : defBinding;

            var row = GtkUi.Box(vertical: false, spacing: 10);
            var lbl = GtkUi.Label(label);
            LinuxNative.tl_gtk_widget_set_expand(lbl, 1, 0);
            LinuxNative.tl_gtk_box_append(row, lbl);
            LinuxNative.tl_gtk_box_append(row, GtkUi.Label(current, cssClass: "tl-pill tl-mono"));
            LinuxNative.tl_gtk_box_append(row, GtkUi.Button("Modifier…", () =>
            {
                _ = Task.Run(async () =>
                {
                    var edited = await GtkUi.InvokeAsync(() =>
                        GtkDialogs.PromptTextAsync(parentWindow, "Modifier le raccourci",
                            $"Combinaison pour {capturedLabel} :", current, defBinding, "Enregistrer")).Unwrap();
                    if (edited is not null)
                    {
                        GtkUi.Dispatch(() =>
                        {
                            if (string.IsNullOrWhiteSpace(edited) || edited.Trim() == defBinding)
                                state.Preferences.Shortcuts.Remove(capturedKey);
                            else
                                state.Preferences.Shortcuts[capturedKey] = edited.Trim();
                            onWorkspaceDirty();
                            RenderShortcutsSection();
                        });
                    }
                });
            }, cssClass: "tl-btn-flat tl-small"));
            LinuxNative.tl_gtk_box_append(card, row);
        }
        LinuxNative.tl_gtk_box_append(detailContentBox, card);
    }

    // =========================================================================
    // 8. AGENTS ET SKILLS
    // =========================================================================

    private async Task RefreshAndRenderAgentsSectionAsync(bool force)
    {
        var results = await skillInstaller.EnrollAsync(ExecutionLocation.Home, force: force);
        GtkUi.Dispatch(() =>
        {
            cachedSkills = results;
            if (activeSectionId == "agents")
                RenderAgentsSection();
        });
    }

    private void RenderAgentsSection()
    {
        LinuxNative.tl_gtk_box_clear(detailContentBox);

        LinuxNative.tl_gtk_box_append(detailContentBox, GtkUi.Label("NAVIGATEUR AGENT (MCP)", cssClass: "tl-section-title"));
        var browserCard = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-card");
        LinuxNative.tl_gtk_box_append(browserCard, GtkUi.Check(
            "Activer mimpli_browser MCP pour les terminaux locaux",
            state.Preferences.AgentBrowser,
            enabled =>
            {
                state.Preferences.AgentBrowser = enabled;
                onWorkspaceDirty();
            }));

        var pfaActive = PasswordBrokerClient.IsAvailable();
        LinuxNative.tl_gtk_box_append(browserCard, GtkUi.Label(
            pfaActive ? "🔑 Password for Agents : connecté" : "🔑 Password for Agents : non détecté",
            cssClass: pfaActive ? "tl-add tl-small" : "tl-muted tl-small"));
        LinuxNative.tl_gtk_box_append(detailContentBox, browserCard);

        var skillsHdr = GtkUi.Box(vertical: false, spacing: 8);
        LinuxNative.tl_gtk_box_append(skillsHdr, GtkUi.Label("SKILLS INSTALLÉS", cssClass: "tl-section-title"));
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(skillsHdr, sp);
        LinuxNative.tl_gtk_box_append(skillsHdr, GtkUi.Button("↻ Réinstaller",
            () => _ = RefreshAndRenderAgentsSectionAsync(force: true), cssClass: "tl-btn-flat tl-small"));
        LinuxNative.tl_gtk_box_append(detailContentBox, skillsHdr);

        var skillsCard = GtkUi.Box(vertical: true, spacing: 6, cssClass: "tl-card");
        for (var i = 0; i < cachedSkills.Count; i++)
        {
            if (i > 0) LinuxNative.tl_gtk_box_append(skillsCard, GtkUi.Divider());
            var item = cachedSkills[i];
            var row = GtkUi.Box(vertical: false, spacing: 8);
            LinuxNative.tl_gtk_box_append(row, GtkUi.Label(item.Agent.ToUpperInvariant(), cssClass: "tl-bold"));
            LinuxNative.tl_gtk_box_append(row, GtkUi.Label(item.State, cssClass: "tl-pill tl-mono tl-small"));
            var pathLbl = GtkUi.Label(item.Path, cssClass: "tl-mono tl-small tl-muted", ellipsize: true);
            LinuxNative.tl_gtk_widget_set_expand(pathLbl, 1, 0);
            LinuxNative.tl_gtk_box_append(row, pathLbl);
            LinuxNative.tl_gtk_box_append(skillsCard, row);
        }
        LinuxNative.tl_gtk_box_append(detailContentBox, skillsCard);
    }

    // =========================================================================
    // SHARED HELPERS & SSH EDITOR MODAL
    // =========================================================================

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
            "Supprimer le worktree archivé",
            $"Supprimer définitivement le worktree « {archive.Worktree.Branch} » ({archive.ProjectName}) ?",
            confirmLabel: "Supprimer",
            destructive: true);
        if (!ok) return;

        try
        {
            var moved = archive.Moved ? archive : await worktrees.Move(archive);
            await worktrees.Remove(moved);
            state.Archives.RemoveAll(a => a.Id == archive.Id);
            onWorkspaceDirty();
            GtkUi.Dispatch(RenderAppearanceSection);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, "Suppression impossible", ex.Message);
        }
    }

    public void ShowConnectionEditorModal(SshConnection? existing)
    {
        nint dlg = 0;
        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ => { if (dlg != 0) LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; return 1; });
        dlg = LinuxNative.tl_gtk_dialog_new(parentWindow, existing is null ? "Ajouter une connexion SSH" : $"Modifier {existing.Name}", 480, 390, 1, onClose, 0);

        var box = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(box, 16, 16, 16, 16);

        var nameEntry = GtkUi.Entry(existing?.Name ?? "", "agentia");
        var hostEntry = GtkUi.Entry(existing?.Host ?? "", "server.example.com");
        var userEntry = GtkUi.Entry(existing?.User ?? "ubuntu", "ubuntu");
        var portEntry = GtkUi.Entry((existing?.Port ?? 22).ToString(CultureInfo.InvariantCulture), "22");
        var keyEntry = GtkUi.Entry(existing?.IdentityFile ?? "", "~/.ssh/id_ed25519 (optionnel)");
        var rootEntry = GtkUi.Entry(existing?.ProjectsRoot ?? "~/Projects", "~/Projects");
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

        Row("Nom :", nameEntry);
        Row("Hôte / IP :", hostEntry);
        Row("Utilisateur :", userEntry);
        Row("Port :", portEntry);
        Row("Clé SSH :", keyEntry);
        Row("Dossier projets :", rootEntry);
        LinuxNative.tl_gtk_box_append(box, errLbl);

        var btns = GtkUi.Box(vertical: false, spacing: 8);
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(btns, sp);
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Annuler", () => { LinuxNative.tl_gtk_window_destroy(dlg); dlg = 0; }));
        LinuxNative.tl_gtk_box_append(btns, GtkUi.Button("Enregistrer", () =>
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
            try { _ = candidate.Arguments(interactive: false); }
            catch (Exception ex) { LinuxNative.tl_gtk_label_set_text(errLbl, ex.Message); return; }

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
            RenderConnectionsSection();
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
            GtkDialogs.ShowInfo(parentWindow, $"SSH OK · {conn.Name}", $"Connecté en {sw.ElapsedMilliseconds} ms :\n{info}");
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(parentWindow, $"SSH échec · {conn.Name}", ex.Message);
        }
    }

    private async Task RemoveConnectionInteractiveAsync(SshConnection conn)
    {
        var ok = await GtkDialogs.ConfirmAsync(
            parentWindow,
            "Retirer la machine SSH",
            $"Retirer « {conn.Name} » de Termiable ? Les fichiers distants ne sont pas modifiés.",
            "Retirer",
            destructive: true);
        if (!ok) return;

        state.Projects.RemoveAll(p => p.Location.ConnectionId == conn.Id);
        state.Spaces.RemoveAll(s => s.ConnectionId == conn.Id);
        state.Sessions.RemoveAll(s => s.Location.ConnectionId == conn.Id);
        state.Connections.RemoveAll(c => c.Id == conn.Id);
        if (state.ActiveConnectionId == conn.Id) state.ActiveConnectionId = null;

        onWorkspaceDirty();
        onConnectionsChanged();
        RenderConnectionsSection();
    }
}
