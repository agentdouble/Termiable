using Termiable.Core.Cto;
using Termiable.Core.Identity;
using Termiable.Linux.Markdown;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Cto;

internal sealed record LinuxCtoWorkerActions(
    Action<CtoWorkerRecord> Inspect,
    Action<CtoWorkerRecord> Resume,
    Action<CtoWorkerRecord> Stop,
    Action<CtoWorkerRecord> Close,
    Action<CtoWorkerRecord> Remove,
    Action<string> OpenProof);

/// <summary>
/// CTO worker card tinted with its machine color, showing live elapsed duration,
/// model/agent subtitle, single-line activity/status headline, clickable proofs, and actions.
/// Survives frequent status/timer updates without recreating GTK widgets.
/// </summary>
internal sealed class LinuxCtoWorkerCard
{
    private readonly LinuxCtoWorkerActions actions;
    private readonly nint accentBar;
    private readonly nint statusDotLabel;
    private readonly nint nameLabel;
    private readonly nint elapsedLabel;
    private readonly nint modelLabel;
    private readonly nint activityLabel;
    private readonly nint proofsBtn;
    private readonly nint stopBtn;
    private readonly nint resumeBtn;
    private readonly nint closeBtn;

    private CtoWorkerRecord worker;
    private string currentMachineCss = "";

    public nint RootWidget { get; }

    public LinuxCtoWorkerCard(
        CtoWorkerRecord worker,
        int? machineAccentIndex,
        LinuxCtoWorkerActions actions,
        bool stretch = false)
    {
        this.worker = worker;
        this.actions = actions;

        RootWidget = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-worker-card");
        if (!stretch)
            LinuxNative.tl_gtk_widget_set_size_request(RootWidget, 264, 62);
        else
            LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 0);

        accentBar = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-worker-bar");
        LinuxNative.tl_gtk_widget_set_size_request(accentBar, 3, -1);
        LinuxNative.tl_gtk_widget_set_expand(accentBar, 0, 1);
        LinuxNative.tl_gtk_widget_set_margins(accentBar, 2, 2, 0, 0);
        LinuxNative.tl_gtk_box_append(RootWidget, accentBar);

        var textCol = GtkUi.Box(vertical: true, spacing: 2);
        LinuxNative.tl_gtk_widget_set_expand(textCol, 1, 0);

        var topRow = GtkUi.Box(vertical: false, spacing: 6);
        statusDotLabel = GtkUi.Label("●", cssClass: "tl-small tl-accent");
        nameLabel = GtkUi.Label(worker.Name, cssClass: "tl-bold tl-small", ellipsize: true);
        LinuxNative.tl_gtk_widget_set_expand(nameLabel, 1, 0);
        elapsedLabel = GtkUi.Label(worker.ElapsedDisplay(), cssClass: "tl-worker-elapsed");
        LinuxNative.tl_gtk_box_append(topRow, statusDotLabel);
        LinuxNative.tl_gtk_box_append(topRow, nameLabel);
        LinuxNative.tl_gtk_box_append(topRow, elapsedLabel);

        modelLabel = GtkUi.Label(worker.DisplayModelLabel, cssClass: "tl-muted tl-small", ellipsize: true);
        activityLabel = GtkUi.Label("", cssClass: "tl-muted tl-small", ellipsize: true);

        var clickSurface = GtkUi.IconButton(textCol, () => actions.Inspect(this.worker), cssClass: "tl-btn-flat");
        LinuxNative.tl_gtk_widget_set_expand(clickSurface, 1, 0);
        LinuxNative.tl_gtk_box_append(textCol, topRow);
        LinuxNative.tl_gtk_box_append(textCol, modelLabel);
        LinuxNative.tl_gtk_box_append(textCol, activityLabel);
        LinuxNative.tl_gtk_box_append(RootWidget, clickSurface);

        var buttonsCol = GtkUi.Box(vertical: false, spacing: 2);
        LinuxNative.tl_gtk_widget_set_align(buttonsCol, 2, 3);
        proofsBtn = GtkUi.Button("↗", ShowProofsMenu, "Preuves (liens et captures)", "tl-btn-flat tl-small");
        stopBtn = GtkUi.Button("■", () => actions.Stop(this.worker), "Arrêter", "tl-btn-flat tl-small");
        resumeBtn = GtkUi.Button("↻", () => actions.Resume(this.worker), "Relancer…", "tl-btn-flat tl-small");
        closeBtn = GtkUi.Button("×", () => actions.Close(this.worker), "Clôturer", "tl-btn-flat tl-small");
        LinuxNative.tl_gtk_box_append(buttonsCol, proofsBtn);
        LinuxNative.tl_gtk_box_append(buttonsCol, stopBtn);
        LinuxNative.tl_gtk_box_append(buttonsCol, resumeBtn);
        LinuxNative.tl_gtk_box_append(buttonsCol, closeBtn);
        LinuxNative.tl_gtk_box_append(RootWidget, buttonsCol);

        GtkUi.AttachRightClick(RootWidget, (x, y) => ShowContextMenu(x, y));
        Update(worker, machineAccentIndex);
    }

    public void Update(CtoWorkerRecord next, int? machineAccentIndex)
    {
        worker = next;
        var running = worker.Status == CtoWorkerStatus.Running;
        var failed = worker.Status == CtoWorkerStatus.Error;

        LinuxNative.tl_gtk_label_set_text(nameLabel, worker.Name);
        LinuxNative.tl_gtk_label_set_text(modelLabel, worker.DisplayModelLabel);
        LinuxNative.tl_gtk_label_set_text(elapsedLabel, worker.ElapsedDisplay());

        var statusGlyph = worker.Status switch
        {
            CtoWorkerStatus.Running => "●",
            CtoWorkerStatus.Error => "!",
            CtoWorkerStatus.Cancelled => "❚❚",
            _ => "✓"
        };
        LinuxNative.tl_gtk_label_set_text(statusDotLabel, statusGlyph);
        LinuxNative.tl_gtk_widget_remove_css_class(statusDotLabel, "tl-accent");
        LinuxNative.tl_gtk_widget_remove_css_class(statusDotLabel, "tl-attention");
        LinuxNative.tl_gtk_widget_remove_css_class(statusDotLabel, "tl-muted");
        LinuxNative.tl_gtk_widget_remove_css_class(statusDotLabel, "tl-add");
        LinuxNative.tl_gtk_widget_add_css_class(statusDotLabel, worker.Status switch
        {
            CtoWorkerStatus.Running => "tl-accent",
            CtoWorkerStatus.Error => "tl-attention",
            CtoWorkerStatus.Done => "tl-add",
            _ => "tl-muted"
        });

        var headline = worker.Status switch
        {
            CtoWorkerStatus.Running => CtoText.Headline(worker.LiveActivity, 72) ?? "En cours…",
            CtoWorkerStatus.Done => CtoText.Headline(worker.LastSummary, 72) ?? "Terminé",
            CtoWorkerStatus.Error => CtoText.Headline(worker.LastError, 72) ?? "Erreur",
            _ => CtoText.Headline(worker.LastError, 72) ?? CtoText.Headline(worker.LastSummary, 72) ?? "Arrêté"
        };
        LinuxNative.tl_gtk_label_set_text(activityLabel, headline);
        if (failed)
        {
            LinuxNative.tl_gtk_widget_remove_css_class(activityLabel, "tl-muted");
            LinuxNative.tl_gtk_widget_add_css_class(activityLabel, "tl-attention");
            LinuxNative.tl_gtk_widget_add_css_class(RootWidget, "tl-worker-card-error");
        }
        else
        {
            LinuxNative.tl_gtk_widget_remove_css_class(activityLabel, "tl-attention");
            LinuxNative.tl_gtk_widget_add_css_class(activityLabel, "tl-muted");
            LinuxNative.tl_gtk_widget_remove_css_class(RootWidget, "tl-worker-card-error");
        }

        // Apply machine accent CSS class to card & left bar
        var nextCardCss = machineAccentIndex is int idx
            ? $"tl-worker-machine-{idx % WorkspaceTheme.MachineAccents.Length}"
            : "tl-worker-local";
        var nextBarCss = machineAccentIndex is int barIdx
            ? $"tl-worker-bar-{barIdx % WorkspaceTheme.MachineAccents.Length}"
            : "tl-worker-bar-local";

        if (currentMachineCss != nextCardCss)
        {
            if (currentMachineCss.Length > 0)
            {
                LinuxNative.tl_gtk_widget_remove_css_class(RootWidget, currentMachineCss);
                LinuxNative.tl_gtk_widget_remove_css_class(accentBar, currentMachineCss.Replace("tl-worker-machine-", "tl-worker-bar-").Replace("tl-worker-local", "tl-worker-bar-local"));
            }
            LinuxNative.tl_gtk_widget_add_css_class(RootWidget, nextCardCss);
            LinuxNative.tl_gtk_widget_add_css_class(accentBar, nextBarCss);
            currentMachineCss = nextCardCss;
        }

        LinuxNative.tl_gtk_widget_set_visible(proofsBtn, worker.TestLinks.Count + worker.Screenshots.Count > 0 ? 1 : 0);
        LinuxNative.tl_gtk_widget_set_visible(stopBtn, running ? 1 : 0);
        LinuxNative.tl_gtk_widget_set_visible(resumeBtn, !running ? 1 : 0);
        LinuxNative.tl_gtk_widget_set_visible(closeBtn, worker.Lifecycle == CtoWorkerLifecycle.Attention ? 1 : 0);

        var place = worker.MachineName ?? CtoProjectControl.LocalMachineLabel;
        var tooltipLines = new List<string> { $"{place} · {worker.EffectiveDirectory}" };
        if (!string.IsNullOrWhiteSpace(worker.WorktreeBranch)) tooltipLines.Add($"Branche : {worker.WorktreeBranch}");
        if (!string.IsNullOrWhiteSpace(worker.LaunchNotice)) tooltipLines.Add(worker.LaunchNotice!);
        LinuxNative.tl_gtk_widget_set_tooltip(RootWidget, string.Join('\n', tooltipLines));
    }

    public void TickElapsed(DateTimeOffset now)
    {
        if (worker.Status == CtoWorkerStatus.Running)
            LinuxNative.tl_gtk_label_set_text(elapsedLabel, worker.ElapsedDisplay(now));
    }

    private void ShowProofsMenu()
    {
        var items = new List<(string Label, Action? Handler, bool Enabled)>();
        foreach (var link in worker.TestLinks)
        {
            var target = link.Target;
            items.Add(($"↗ {link.Title}", () => actions.OpenProof(target), true));
        }
        if (worker.TestLinks.Count > 0 && worker.Screenshots.Count > 0)
            items.Add(("---", null, false));
        foreach (var shot in worker.Screenshots)
        {
            var target = shot.Path;
            items.Add(($"🖼 {shot.DisplayTitle}", () => actions.OpenProof(target), true));
        }
        GtkUi.ShowMenu(proofsBtn, items);
    }

    private void ShowContextMenu(double x, double y)
    {
        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            ("Inspecter", () => actions.Inspect(worker), true)
        };
        if (worker.Status == CtoWorkerStatus.Running)
        {
            items.Add(("Arrêter", () => actions.Stop(worker), true));
        }
        else
        {
            items.Add(("Relancer…", () => actions.Resume(worker), true));
            if (worker.Lifecycle == CtoWorkerLifecycle.Attention)
                items.Add(("Clôturer", () => actions.Close(worker), true));
            items.Add(("---", null, false));
            items.Add(("Supprimer", () => actions.Remove(worker), true));
        }
        GtkUi.ShowMenu(RootWidget, items, x, y);
    }

    public static void ShowInspectorDialog(
        nint parentWindow,
        CtoWorkerRecord worker,
        Func<ThemePalette> paletteProvider,
        Action<CtoWorkerRecord> onResume,
        Action<CtoWorkerRecord> onStop,
        Action<string> onOpenProof)
    {
        nint dlg = 0;
        void Close()
        {
            if (dlg != 0)
            {
                LinuxNative.tl_gtk_window_destroy(dlg);
                dlg = 0;
            }
        }

        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ => { Close(); return 1; });
        dlg = LinuxNative.tl_gtk_dialog_new(parentWindow, $"{worker.Name} · {worker.DisplayModelLabel}", 760, 580, 1, onClose, 0);

        var root = GtkUi.Box(vertical: true, spacing: 10, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(root, 14, 14, 16, 16);

        var metaText = $"{worker.EffectiveDirectory}" +
                       (string.IsNullOrWhiteSpace(worker.WorktreeBranch) ? "" : $" · {worker.WorktreeBranch}") +
                       $" · {worker.ElapsedDisplay()}";
        LinuxNative.tl_gtk_box_append(root, GtkUi.Label(metaText, cssClass: "tl-mono tl-small tl-muted", selectable: true, ellipsize: true));

        var body = GtkUi.Box(vertical: true, spacing: 10);
        foreach (var turn in worker.Turns)
        {
            var promptCard = GtkUi.Box(vertical: true, spacing: 4, cssClass: "tl-bubble-user");
            LinuxNative.tl_gtk_box_append(promptCard, GtkUi.Label(turn.Prompt, selectable: true, wrap: true));
            LinuxNative.tl_gtk_box_append(body, promptCard);

            if (!string.IsNullOrWhiteSpace(turn.Response))
            {
                var md = new LinuxMarkdownView(paletteProvider, onOpenProof);
                md.SetMarkdown(turn.Response);
                LinuxNative.tl_gtk_box_append(body, md.RootWidget);
            }
            if (!string.IsNullOrWhiteSpace(turn.Error))
                LinuxNative.tl_gtk_box_append(body, GtkUi.Label(turn.Error, cssClass: "tl-attention", selectable: true, wrap: true));
        }

        if (worker.TestLinks.Count > 0)
        {
            LinuxNative.tl_gtk_box_append(body, GtkUi.Label("LIENS DE TEST", cssClass: "tl-section-title"));
            var linksRow = GtkUi.Box(vertical: false, spacing: 6);
            foreach (var link in worker.TestLinks)
            {
                var target = link.Target;
                LinuxNative.tl_gtk_box_append(linksRow, GtkUi.Button($"↗ {link.Title}", () => onOpenProof(target), target, "tl-pill"));
            }
            LinuxNative.tl_gtk_box_append(body, linksRow);
        }

        if (worker.Screenshots.Count > 0)
        {
            LinuxNative.tl_gtk_box_append(body, GtkUi.Label("CAPTURES D’ÉCRAN", cssClass: "tl-section-title"));
            var shotsRow = GtkUi.Box(vertical: false, spacing: 8);
            foreach (var shot in worker.Screenshots)
            {
                var target = shot.Path;
                if (File.Exists(target))
                {
                    try
                    {
                        var pic = GtkUi.PictureFromBytes(File.ReadAllBytes(target), 200, 130);
                        LinuxNative.tl_gtk_box_append(shotsRow, GtkUi.IconButton(pic, () => onOpenProof(target), target, "tl-card"));
                        continue;
                    }
                    catch { }
                }
                LinuxNative.tl_gtk_box_append(shotsRow, GtkUi.Button($"🖼 {shot.DisplayTitle}", () => onOpenProof(target), target, "tl-pill"));
            }
            LinuxNative.tl_gtk_box_append(body, GtkUi.Scrolled(shotsRow, hPolicy: 0, vPolicy: 1, hexpand: true, vexpand: false));
        }

        LinuxNative.tl_gtk_box_append(root, GtkUi.Scrolled(body));

        var footer = GtkUi.Box(vertical: false, spacing: 8);
        var sp = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(sp, 1, 0);
        LinuxNative.tl_gtk_box_append(footer, sp);
        if (worker.Status == CtoWorkerStatus.Running)
            LinuxNative.tl_gtk_box_append(footer, GtkUi.Button("Arrêter", () => { Close(); onStop(worker); }, cssClass: "tl-btn-danger"));
        else
            LinuxNative.tl_gtk_box_append(footer, GtkUi.Button("Relancer…", () => { Close(); onResume(worker); }, cssClass: "tl-btn-primary"));
        LinuxNative.tl_gtk_box_append(footer, GtkUi.Button("Fermer", Close));
        LinuxNative.tl_gtk_box_append(root, footer);

        LinuxNative.tl_gtk_window_set_child(dlg, root);
        LinuxNative.tl_gtk_window_present(dlg);
    }
}
