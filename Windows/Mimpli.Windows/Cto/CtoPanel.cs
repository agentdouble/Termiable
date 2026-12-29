using System.Diagnostics;
using System.IO;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using System.Windows.Threading;
using Mimpli.Windows.Markdown;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Cto;

/// <summary>
/// Native WPF CTO orchestrator view with short/detailed reply toggle, peekaboo-win screen access control,
/// configurable fixed/dynamic worker grid + Computer Use fast model, inline worker cards with clickable proofs
/// (links + screenshots), and streaming orchestrator chat.
/// </summary>
internal sealed class CtoPanel : IDisposable
{
    private readonly Window owner;
    private readonly WorkspaceState workspace;
    private readonly CtoWorkerManager workerManager;
    private readonly ChatableStore chatableStore;
    private readonly ChatableAgentClient agentClient = new();
    private readonly Func<IReadOnlyList<CtoScopeTarget>> getTargets;
    private readonly Func<IReadOnlyList<string>> getWslDistributions;
    private readonly Func<IReadOnlyDictionary<string, string?>> getExtraEnv;
    private readonly Action queueSave;
    private readonly Action<string> openLink;

    private readonly Grid root = new();
    private readonly Dictionary<ChatableAgentKind, Button> agentButtons = [];
    private readonly Button runtimeBtn;
    private readonly Button replyModeBtn;
    private readonly Button screenAccessBtn;
    private readonly Button closedWorkersBtn;
    private readonly Border workersStripBorder = new() { BorderThickness = new Thickness(0, 0, 0, 1), Padding = new Thickness(12, 8, 12, 8) };
    private readonly WrapPanel activeWorkersWrap = new();
    private readonly ScrollViewer transcriptScroll = new()
    {
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled
    };
    private readonly StackPanel transcriptStack = new()
    {
        MaxWidth = 860,
        HorizontalAlignment = HorizontalAlignment.Stretch,
        Margin = new Thickness(18, 14, 18, 20)
    };
    private readonly TextBox composer = new()
    {
        AcceptsReturn = true,
        TextWrapping = TextWrapping.Wrap,
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        MinHeight = 46,
        MaxHeight = 150,
        FontSize = 13.5,
        Padding = new Thickness(10, 8, 10, 8)
    };
    private readonly Button sendBtn;
    private readonly Button stopBtn;
    private readonly TextBlock statusHint = new() { FontSize = 11.5, VerticalAlignment = VerticalAlignment.Center };

    private ChatableTranscriptDocument transcript;
    private IChatableTurnHandle? activeTurn;
    private ChatableMessage? streamingMessage;
    private MarkdownView? streamingMarkdownView;
    private TextBlock? streamingActivityText;
    private readonly DispatcherTimer streamThrottle;
    private bool disposed;

    internal FrameworkElement View => root;

    internal CtoPanel(
        Window owner,
        WorkspaceState workspace,
        CtoWorkerManager workerManager,
        ChatableStore chatableStore,
        Func<IReadOnlyList<CtoScopeTarget>> getTargets,
        Func<IReadOnlyList<string>> getWslDistributions,
        Func<IReadOnlyDictionary<string, string?>> getExtraEnv,
        Action queueSave,
        Action<string> openLink)
    {
        this.owner = owner;
        this.workspace = workspace;
        this.workerManager = workerManager;
        this.chatableStore = chatableStore;
        this.getTargets = getTargets;
        this.getWslDistributions = getWslDistributions;
        this.getExtraEnv = getExtraEnv;
        this.queueSave = queueSave;
        this.openLink = openLink;

        transcript = chatableStore.LoadTranscript(workspace.Cto.TabId);

        streamThrottle = new DispatcherTimer(DispatcherPriority.Background) { Interval = TimeSpan.FromMilliseconds(60) };
        streamThrottle.Tick += (_, _) =>
        {
            streamThrottle.Stop();
            if (streamingMarkdownView is not null && streamingMessage is not null)
                streamingMarkdownView.SetMarkdown(streamingMessage.Text);
        };

        runtimeBtn = CompactHeaderButton("Windows", ShowRuntimeMenu, "Choisir l’environnement d’exécution du CTO (Windows ou WSL)");
        replyModeBtn = CompactHeaderButton("Court", ToggleReplyStyle, "Basculer entre réponses courtes (défaut) et détaillées");
        screenAccessBtn = CompactHeaderButton("Écran : Off", ShowScreenAccessMenu, "Accès écran Windows via peekaboo-win");
        closedWorkersBtn = Ui.Button("Terminés (0)", ShowClosedWorkersDialog, "Voir les workers terminés et relançables");
        sendBtn = Ui.PrimaryButton("Envoyer ↑", SubmitFromComposer, "Envoyer au CTO (Entrée)");
        stopBtn = Ui.DangerButton("Arrêter", CancelTurn, "Arrêter la réponse en cours");
        stopBtn.Visibility = Visibility.Collapsed;

        BuildLayout();
        RefreshHeaderControls();
        RenderWorkers();
        RenderTranscript();
    }

    internal void ApplyTheme()
    {
        RefreshHeaderControls();
        RenderWorkers();
        RenderTranscript();
    }

    internal void RefreshScope()
    {
        var targets = getTargets();
        statusHint.Text = targets.Count == 0
            ? "Aucun projet activé — cochez des projets dans la barre latérale CTO"
            : $"{targets.Count} projet{(targets.Count > 1 ? "s" : "")} dans le périmètre CTO";
    }

    internal void RefreshWorkersUi()
    {
        RenderWorkers();
    }

    internal void RefreshRuntimeOptions()
    {
        RefreshHeaderControls();
    }

    internal void FocusComposer() => composer.Focus();

    internal void NotifyWorkerFinished(CtoWorkerRecord worker)
    {
        var icon = worker.Status == CtoWorkerStatus.Done ? "✓" : "⚠";
        var summary = string.IsNullOrWhiteSpace(worker.LastError)
            ? (string.IsNullOrWhiteSpace(worker.LastSummary) ? "Terminé." : Truncate(worker.LastSummary, 400))
            : worker.LastError!;
        var msg = new ChatableMessage
        {
            Role = ChatableMessageRole.Assistant,
            Agent = worker.Agent,
            Text = $"**{icon} Worker « {worker.Name} » ({worker.DisplayModelLabel})**\n\n{summary}"
        };
        transcript.Messages.Add(msg);
        chatableStore.SaveTranscript(workspace.Cto.TabId, transcript);
        RenderWorkers();
        RenderTranscript();
    }

    internal void InspectWorker(Guid workerId)
    {
        if (workerManager.FindWorker(workerId) is { } worker)
            ShowWorkerInspectorDialog(worker);
    }

    private void BuildLayout()
    {
        root.SetResourceReference(Panel.BackgroundProperty, Ui.KeyCanvas);
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto }); // Header
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto }); // Workers strip
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) }); // Transcript
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto }); // Composer

        // Row 0: Header
        var headerBorder = new Border
        {
            BorderThickness = new Thickness(0, 0, 0, 1),
            Padding = new Thickness(12, 6, 12, 6)
        };
        headerBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        headerBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var headerDock = new DockPanel { LastChildFill = true };
        var rightBtns = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        rightBtns.Children.Add(runtimeBtn);
        rightBtns.Children.Add(replyModeBtn);
        rightBtns.Children.Add(screenAccessBtn);
        rightBtns.Children.Add(CompactHeaderButton("Faire le point", () => SendPrompt(CtoPromptBuilder.BriefingRequest), "Demander au CTO de faire le point sur les projets activés"));
        rightBtns.Children.Add(CompactHeaderButton("Réglages", ShowCtoSettingsDialog, "Configurer les workers, la grille dynamique et peekaboo-win"));
        rightBtns.Children.Add(CompactHeaderButton("Nouveau", ResetConversation, "Démarrer une nouvelle conversation CTO", flat: true));
        DockPanel.SetDock(rightBtns, Dock.Right);
        headerDock.Children.Add(rightBtns);

        var leftBar = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 8, 0) };
        var ctoTitle = Ui.Label("CTO", size: 13.5, bold: true);
        ctoTitle.Margin = new Thickness(0, 0, 8, 0);
        leftBar.Children.Add(ctoTitle);

        foreach (var kind in new[] { ChatableAgentKind.Agy, ChatableAgentKind.Claude, ChatableAgentKind.Codex })
        {
            var captured = kind;
            var btn = Ui.FlatButton(captured.DisplayTitle(), () =>
            {
                workspace.Cto.AgentKind = captured;
                RefreshHeaderControls();
                queueSave();
            }, $"Orchestrateur CTO : {captured.DisplayTitle()}");
            btn.Padding = new Thickness(7, 3, 7, 3);
            btn.Margin = new Thickness(1, 0, 1, 0);
            btn.MinHeight = 24;
            btn.FontSize = 12;
            agentButtons[captured] = btn;
            leftBar.Children.Add(btn);
        }

        headerDock.Children.Add(leftBar);
        headerBorder.Child = headerDock;
        Grid.SetRow(headerBorder, 0);
        root.Children.Add(headerBorder);

        // Row 1: Workers strip
        workersStripBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        workersStripBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
        var workersDock = new DockPanel();
        var closedHost = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Top };
        closedHost.Children.Add(closedWorkersBtn);
        DockPanel.SetDock(closedHost, Dock.Right);
        workersDock.Children.Add(closedHost);
        workersDock.Children.Add(activeWorkersWrap);
        workersStripBorder.Child = workersDock;
        Grid.SetRow(workersStripBorder, 1);
        root.Children.Add(workersStripBorder);

        // Row 2: Transcript
        transcriptScroll.Content = transcriptStack;
        Grid.SetRow(transcriptScroll, 2);
        root.Children.Add(transcriptScroll);

        // Row 3: Composer
        var composerBorder = new Border
        {
            BorderThickness = new Thickness(0, 1, 0, 0),
            Padding = new Thickness(14, 10, 14, 12)
        };
        composerBorder.SetResourceReference(Border.BackgroundProperty, Ui.KeySidebar);
        composerBorder.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);

        var composerStack = new StackPanel { MaxWidth = 860 };
        composer.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Key.Enter && !Keyboard.Modifiers.HasFlag(ModifierKeys.Shift))
            {
                e.Handled = true;
                SubmitFromComposer();
            }
        };
        composerStack.Children.Add(composer);

        var footer = new DockPanel { Margin = new Thickness(0, 8, 0, 0) };
        var sendRow = new StackPanel { Orientation = Orientation.Horizontal };
        sendRow.Children.Add(stopBtn);
        sendRow.Children.Add(sendBtn);
        DockPanel.SetDock(sendRow, Dock.Right);
        footer.Children.Add(sendRow);

        statusHint.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
        footer.Children.Add(statusHint);
        composerStack.Children.Add(footer);

        composerBorder.Child = composerStack;
        Grid.SetRow(composerBorder, 3);
        root.Children.Add(composerBorder);

        RefreshScope();
    }

    private void RefreshHeaderControls()
    {
        var cto = workspace.Cto;
        foreach (var (kind, btn) in agentButtons)
            Ui.SetButtonSelected(btn, cto.AgentKind == kind);

        replyModeBtn.Content = cto.DetailedReplies ? "Détaillé" : "Court";
        Ui.SetButtonSelected(replyModeBtn, cto.DetailedReplies);

        var distros = getWslDistributions();
        var activeDistro = string.IsNullOrWhiteSpace(cto.OrchestratorDistribution) ? null : cto.OrchestratorDistribution.Trim();
        runtimeBtn.Content = activeDistro is null ? "Windows" : $"WSL : {activeDistro}";
        runtimeBtn.Visibility = distros.Count > 0 || activeDistro is not null ? Visibility.Visible : Visibility.Collapsed;
        Ui.SetButtonSelected(runtimeBtn, activeDistro is not null);

        var pkStatus = CtoPeekabooBridge.Inspect();
        var modeShort = cto.ScreenAccessMode switch
        {
            CtoScreenAccessMode.ViewOnly => "Voir",
            CtoScreenAccessMode.Control => "Contrôle",
            _ => "Off"
        };
        screenAccessBtn.Content = cto.ScreenAccessMode == CtoScreenAccessMode.Off
            ? "Écran : Off"
            : $"Écran : {modeShort}{(pkStatus.IsInstalled ? "" : " ⚠")}";
        Ui.SetButtonSelected(screenAccessBtn, cto.ScreenAccessMode != CtoScreenAccessMode.Off);
    }

    private static Button CompactHeaderButton(string label, Action onClick, string tooltip, bool flat = false)
    {
        var btn = flat ? Ui.FlatButton(label, onClick, tooltip) : Ui.Button(label, onClick, tooltip);
        btn.FontSize = 11.5;
        btn.Padding = new Thickness(7, 3, 7, 3);
        btn.Margin = new Thickness(2, 0, 2, 0);
        btn.MinHeight = 25;
        return btn;
    }

    private void ShowRuntimeMenu()
    {
        var cto = workspace.Cto;
        var items = new List<object>
        {
            Ui.Item("Windows (local)", () => SetOrchestratorDistribution(null), isChecked: string.IsNullOrWhiteSpace(cto.OrchestratorDistribution))
        };
        var distros = getWslDistributions();
        if (distros.Count > 0)
        {
            items.Add(new Separator());
            foreach (var distro in distros)
            {
                var captured = distro;
                items.Add(Ui.Item(
                    $"{captured} (WSL)",
                    () => SetOrchestratorDistribution(captured),
                    isChecked: string.Equals(cto.OrchestratorDistribution, captured, StringComparison.OrdinalIgnoreCase)));
            }
        }
        Ui.Menu(runtimeBtn, [.. items]);
    }

    private void SetOrchestratorDistribution(string? distribution)
    {
        workspace.Cto.OrchestratorDistribution = string.IsNullOrWhiteSpace(distribution) ? null : distribution.Trim();
        RefreshHeaderControls();
        queueSave();
    }

    private void ToggleReplyStyle()
    {
        workspace.Cto.DetailedReplies = !workspace.Cto.DetailedReplies;
        RefreshHeaderControls();
        queueSave();
    }

    private void ShowScreenAccessMenu()
    {
        var cto = workspace.Cto;
        var pkStatus = CtoPeekabooBridge.Inspect();
        var statusLine = pkStatus.IsInstalled
            ? $"peekaboo-win détecté : {pkStatus.ExecutablePath}"
            : "peekaboo-win introuvable";
        var infoItem = new MenuItem { Header = statusLine, IsEnabled = false };

        Ui.Menu(
            screenAccessBtn,
            infoItem,
            new Separator(),
            Ui.Item("Désactivé", () => SetScreenAccess(CtoScreenAccessMode.Off), isChecked: cto.ScreenAccessMode == CtoScreenAccessMode.Off),
            Ui.Item("Voir l’écran (lecture seule)", () => SetScreenAccess(CtoScreenAccessMode.ViewOnly), isChecked: cto.ScreenAccessMode == CtoScreenAccessMode.ViewOnly),
            Ui.Item("Voir + Contrôler (clics & clavier)", () => SetScreenAccess(CtoScreenAccessMode.Control), isChecked: cto.ScreenAccessMode == CtoScreenAccessMode.Control));
    }

    private void SetScreenAccess(CtoScreenAccessMode mode)
    {
        workspace.Cto.ScreenAccessMode = mode;
        RefreshHeaderControls();
        queueSave();
    }

    private void RenderWorkers()
    {
        activeWorkersWrap.Children.Clear();
        var all = workerManager.Workers;
        var openWorkers = all.Where(static w => w.Lifecycle != CtoWorkerLifecycle.Closed).ToArray();
        var closedWorkers = all.Where(static w => w.Lifecycle == CtoWorkerLifecycle.Closed).ToArray();

        closedWorkersBtn.Content = $"Terminés ({closedWorkers.Length})";
        closedWorkersBtn.Visibility = closedWorkers.Length > 0 ? Visibility.Visible : Visibility.Collapsed;

        if (openWorkers.Length == 0 && closedWorkers.Length == 0)
        {
            workersStripBorder.Visibility = Visibility.Collapsed;
            return;
        }

        workersStripBorder.Visibility = Visibility.Visible;
        if (openWorkers.Length == 0)
        {
            var idleText = Ui.Label("Aucun worker actif.", size: 11.5, muted: true);
            idleText.VerticalAlignment = VerticalAlignment.Center;
            idleText.Margin = new Thickness(4, 4, 8, 4);
            activeWorkersWrap.Children.Add(idleText);
            return;
        }

        foreach (var worker in openWorkers)
            activeWorkersWrap.Children.Add(BuildWorkerCard(worker));
    }

    private uint ResolveWorkerMachineAccent(CtoWorkerRecord worker)
    {
        var isNight = Ui.Theme.IsNight;
        if (worker.HostKind == HostKind.Ssh && worker.ConnectionId is Guid connId)
            return WorkspaceTheme.AccentForMachine(connId).Color(isNight);
        if (worker.HostKind == HostKind.Wsl && !string.IsNullOrWhiteSpace(worker.Distribution))
        {
            var distros = getWslDistributions();
            var idx = 0;
            for (var i = 0; i < distros.Count; i++)
            {
                if (string.Equals(distros[i], worker.Distribution, StringComparison.OrdinalIgnoreCase))
                {
                    idx = i;
                    break;
                }
            }
            return WorkspaceTheme.AccentForMachine(1 + idx).Color(isNight);
        }
        return WorkspaceTheme.AccentForMachine(0).Color(isNight);
    }

    private FrameworkElement BuildWorkerCard(CtoWorkerRecord worker)
    {
        var machineAccent = ResolveWorkerMachineAccent(worker);
        var card = new Border
        {
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(10, 7, 10, 7),
            Margin = new Thickness(0, 0, 8, 6),
            MinWidth = 230,
            MaxWidth = 340,
            Background = Ui.Brush(machineAccent, Ui.Theme.IsNight ? 0.11 : 0.08),
            BorderBrush = Ui.Brush(machineAccent, Ui.Theme.IsNight ? 0.42 : 0.34)
        };

        var stack = new StackPanel();

        // Top row: icon + name + status dot
        var topRow = new DockPanel();
        var dotColor = worker.Status switch
        {
            CtoWorkerStatus.Running => Ui.Theme.Accent,
            CtoWorkerStatus.Error => Ui.Theme.Attention,
            CtoWorkerStatus.Cancelled => 0xFFAF01u,
            _ => 0x22C55Eu
        };
        var dot = new Ellipse
        {
            Width = 8,
            Height = 8,
            Fill = Ui.Brush(dotColor),
            Margin = new Thickness(6, 0, 0, 0),
            VerticalAlignment = VerticalAlignment.Center
        };
        DockPanel.SetDock(dot, Dock.Right);
        topRow.Children.Add(dot);

        var titleStack = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var icon = Ui.AgentIcon(worker.Agent.ToWireName(), 13);
        icon.Margin = new Thickness(0, 0, 6, 0);
        titleStack.Children.Add(icon);
        var nameBlock = Ui.Label(worker.Name, size: 12.5, bold: true);
        nameBlock.TextTrimming = TextTrimming.CharacterEllipsis;
        nameBlock.MaxWidth = 220;
        titleStack.Children.Add(nameBlock);
        topRow.Children.Add(titleStack);
        stack.Children.Add(topRow);

        // Model & path subtitle
        var subParts = new List<string> { worker.DisplayModelLabel };
        if (!string.IsNullOrWhiteSpace(worker.MachineName)) subParts.Add(worker.MachineName!);
        else if (!string.IsNullOrWhiteSpace(worker.Distribution)) subParts.Add($"WSL:{worker.Distribution}");
        if (!string.IsNullOrWhiteSpace(worker.WorktreeBranch)) subParts.Add($"⑂ {worker.WorktreeBranch}");
        var subLine = Ui.Label(string.Join(" · ", subParts), size: 10.5, muted: true, mono: true);
        subLine.TextTrimming = TextTrimming.CharacterEllipsis;
        subLine.Margin = new Thickness(0, 2, 0, 3);
        stack.Children.Add(subLine);

        // Activity / error line
        var detailText = worker.Status == CtoWorkerStatus.Running
            ? (worker.LiveActivity ?? "En cours…")
            : (!string.IsNullOrWhiteSpace(worker.LastError) ? worker.LastError! : Truncate(worker.LastSummary, 90));
        if (!string.IsNullOrWhiteSpace(detailText))
        {
            var detail = Ui.Label(detailText, size: 11, muted: worker.Status != CtoWorkerStatus.Error);
            if (worker.Status == CtoWorkerStatus.Error)
                detail.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
            detail.TextTrimming = TextTrimming.CharacterEllipsis;
            detail.Margin = new Thickness(0, 0, 0, 5);
            stack.Children.Add(detail);
        }

        // Clickable proof links & screenshots
        if (worker.TestLinks.Count > 0 || worker.Screenshots.Count > 0)
        {
            var proofs = new WrapPanel { Margin = new Thickness(0, 2, 0, 5) };
            foreach (var link in worker.TestLinks.Take(4))
            {
                var target = link.Target;
                var pill = Ui.FlatButton($"↗ {link.Title}", () => openLink(target), target);
                pill.FontSize = 11;
                pill.Padding = new Thickness(6, 2, 6, 2);
                pill.MinHeight = 22;
                proofs.Children.Add(pill);
            }
            foreach (var shot in worker.Screenshots.Take(3))
            {
                var path = shot.Path;
                var pill = Ui.FlatButton($"🖼 {shot.DisplayTitle}", () => openLink(path), path);
                pill.FontSize = 11;
                pill.Padding = new Thickness(6, 2, 6, 2);
                pill.MinHeight = 22;
                proofs.Children.Add(pill);
            }
            stack.Children.Add(proofs);
        }

        // Action buttons
        var actions = new StackPanel { Orientation = Orientation.Horizontal };
        actions.Children.Add(SmallAction("Inspecter", () => ShowWorkerInspectorDialog(worker)));
        if (worker.Status == CtoWorkerStatus.Running)
        {
            actions.Children.Add(SmallAction("Arrêter", () => workerManager.StopWorker(worker.Id)));
        }
        else
        {
            actions.Children.Add(SmallAction("Reprendre…", () => PromptResumeWorker(worker)));
            if (worker.Lifecycle == CtoWorkerLifecycle.Attention)
                actions.Children.Add(SmallAction("Clôturer", () => workerManager.CloseWorker(worker.Id)));
            actions.Children.Add(SmallAction("Supprimer", () => workerManager.RemoveWorker(worker.Id)));
        }
        stack.Children.Add(actions);

        card.Child = stack;
        return card;
    }

    private static Button SmallAction(string label, Action onClick)
    {
        var btn = Ui.FlatButton(label, onClick);
        btn.FontSize = 11;
        btn.Padding = new Thickness(6, 2, 6, 2);
        btn.MinHeight = 22;
        return btn;
    }

    private void PromptResumeWorker(CtoWorkerRecord worker)
    {
        if (Ui.Ask(owner, $"Reprendre {worker.Name}", "Nouvelle consigne", "Continue et vérifie le résultat.") is not { } followUp)
            return;
        try
        {
            workerManager.SendToWorker(worker.Id, followUp);
        }
        catch (Exception ex)
        {
            MessageBox.Show(owner, ex.Message, "CTO", MessageBoxButton.OK, MessageBoxImage.Warning);
        }
    }

    private void ShowClosedWorkersDialog()
    {
        var closed = workerManager.Workers.Where(static w => w.Lifecycle == CtoWorkerLifecycle.Closed).Reverse().ToArray();
        var panel = new StackPanel { Margin = new Thickness(14) };
        var dialog = Ui.Dialog(owner, $"Workers terminés ({closed.Length})", panel, width: 640);

        var scroll = new ScrollViewer { MaxHeight = 420, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        var stack = new StackPanel();
        foreach (var w in closed)
            stack.Children.Add(BuildWorkerCard(w));
        scroll.Content = stack;
        panel.Children.Add(scroll);

        var footer = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 10, 0, 0) };
        footer.Children.Add(Ui.DangerButton("Vider les terminés", () =>
        {
            workerManager.RemoveClosedWorkers();
            dialog.Close();
        }));
        footer.Children.Add(Ui.Button("Fermer", () => dialog.Close()));
        panel.Children.Add(footer);
        dialog.ShowDialog();
    }

    private void ShowWorkerInspectorDialog(CtoWorkerRecord worker)
    {
        var panel = new DockPanel { Margin = new Thickness(14) };
        var dialog = Ui.Dialog(owner, $"Worker : {worker.Name} ({worker.DisplayModelLabel})", panel, width: 720);
        dialog.Height = 560;

        var meta = Ui.Label($"{worker.EffectiveDirectory}{(worker.WorktreeBranch is { Length: > 0 } b ? $" · branche {b}" : "")}", size: 11.5, muted: true, mono: true);
        meta.Margin = new Thickness(0, 0, 0, 8);
        DockPanel.SetDock(meta, Dock.Top);
        panel.Children.Add(meta);

        var footer = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 10, 0, 0) };
        if (worker.Status != CtoWorkerStatus.Running)
            footer.Children.Add(Ui.PrimaryButton("Reprendre…", () => { dialog.Close(); PromptResumeWorker(worker); }));
        footer.Children.Add(Ui.Button("Fermer", () => dialog.Close()));
        DockPanel.SetDock(footer, Dock.Bottom);
        panel.Children.Add(footer);

        var scroll = new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        var body = new StackPanel();
        foreach (var turn in worker.Turns)
        {
            body.Children.Add(Ui.Label("Consigne", size: 11, muted: true, bold: true));
            var promptBox = Ui.Card(Ui.Label(turn.Prompt, size: 12));
            body.Children.Add(promptBox);

            if (!string.IsNullOrWhiteSpace(turn.Response))
            {
                var md = new MarkdownView(turn.Response, openLink);
                body.Children.Add(Ui.Card(md));
            }
            if (!string.IsNullOrWhiteSpace(turn.Error))
            {
                var err = Ui.Label(turn.Error, size: 12);
                err.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
                body.Children.Add(err);
            }
        }

        if (worker.Screenshots.Count > 0)
        {
            body.Children.Add(Ui.Label("Captures d’écran", size: 11.5, bold: true));
            var shotsWrap = new WrapPanel { Margin = new Thickness(0, 6, 0, 8) };
            foreach (var shot in worker.Screenshots)
            {
                if (!File.Exists(shot.Path)) continue;
                try
                {
                    var bmp = new BitmapImage();
                    bmp.BeginInit();
                    bmp.CacheOption = BitmapCacheOption.OnLoad;
                    bmp.DecodePixelWidth = 220;
                    bmp.UriSource = new Uri(shot.Path, UriKind.Absolute);
                    bmp.EndInit();
                    var img = new Image { Source = bmp, MaxWidth = 220, MaxHeight = 140, Cursor = Cursors.Hand, ToolTip = shot.Path };
                    var shotPath = shot.Path;
                    img.MouseLeftButtonUp += (_, _) => openLink(shotPath);
                    var frame = new Border { BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(6), Margin = new Thickness(0, 0, 8, 8), Child = img };
                    frame.SetResourceReference(Border.BorderBrushProperty, Ui.KeyBorder);
                    shotsWrap.Children.Add(frame);
                }
                catch { }
            }
            body.Children.Add(shotsWrap);
        }

        scroll.Content = body;
        panel.Children.Add(scroll);
        dialog.ShowDialog();
    }

    private void ShowCtoSettingsDialog()
    {
        var cto = workspace.Cto;
        var panel = new StackPanel { Margin = new Thickness(16) };
        var dialog = Ui.Dialog(owner, "Réglages CTO", panel, width: 580);

        // 1. Worker Mode (Fixed vs Dynamic Grid)
        panel.Children.Add(Ui.Label("Mode des workers CTO", size: 13.5, bold: true));
        var dynamicCheck = new CheckBox
        {
            Content = "Mode dynamique (grille Simple / Standard / Complexe)",
            IsChecked = cto.WorkerSettings.IsDynamic,
            Margin = new Thickness(0, 6, 0, 8)
        };
        dynamicCheck.SetResourceReference(Control.ForegroundProperty, Ui.KeyText);
        panel.Children.Add(dynamicCheck);

        var fixedAgentCombo = new ComboBox
        {
            ItemsSource = new[] { "Automatique (agent CTO)", "AGY", "Claude", "Codex" },
            SelectedIndex = cto.WorkerSettings.Agent switch
            {
                ChatableAgentKind.Agy => 1,
                ChatableAgentKind.Claude => 2,
                ChatableAgentKind.Codex => 3,
                _ => 0
            },
            Margin = new Thickness(0, 4, 0, 10)
        };
        panel.Children.Add(Ui.Label("Agent worker (mode fixe)", size: 11.5, muted: true));
        panel.Children.Add(fixedAgentCombo);

        // Editable 3-level grid preview/editor
        var gridStack = new StackPanel { Margin = new Thickness(0, 4, 0, 12) };
        gridStack.Children.Add(Ui.Label("Grille dynamique (agent / modèle / effort)", size: 11.5, muted: true));
        var profiles = cto.WorkerSettings.ResolveProfiles(cto.AgentKind);
        var gridEditors = new Dictionary<CtoTaskComplexity, (ComboBox Agent, TextBox Model, TextBox Effort)>();
        foreach (var profile in profiles)
        {
            var row = new Grid { Margin = new Thickness(0, 4, 0, 2) };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(82) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(90) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(90) });

            var lbl = Ui.Label(profile.Complexity.ToTitle(), size: 12, bold: true);
            lbl.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(lbl, 0);
            row.Children.Add(lbl);

            var agCombo = new ComboBox
            {
                ItemsSource = new[] { "agy", "claude", "codex" },
                SelectedItem = profile.Agent.ToWireName(),
                Margin = new Thickness(4, 0, 4, 0)
            };
            Grid.SetColumn(agCombo, 1);
            row.Children.Add(agCombo);

            var modelBox = new TextBox { Text = profile.Model ?? "", Margin = new Thickness(4, 0, 4, 0) };
            Grid.SetColumn(modelBox, 2);
            row.Children.Add(modelBox);

            var effortBox = new TextBox { Text = profile.Effort ?? "", Margin = new Thickness(4, 0, 0, 0) };
            Grid.SetColumn(effortBox, 3);
            row.Children.Add(effortBox);

            gridEditors[profile.Complexity] = (agCombo, modelBox, effortBox);
            gridStack.Children.Add(row);
        }
        panel.Children.Add(gridStack);

        // 2. Computer Use / peekaboo-win settings
        panel.Children.Add(Ui.Label("Computer Use (peekaboo-win)", size: 13.5, bold: true));
        var cuStrategyCombo = new ComboBox
        {
            ItemsSource = new[] { "Modèle rapide dédié (recommandé)", "Identique au CTO", "Personnalisé" },
            SelectedIndex = cto.ComputerUseSettings.Strategy switch
            {
                CtoComputerUseStrategy.SameAsCto => 1,
                CtoComputerUseStrategy.Custom => 2,
                _ => 0
            },
            Margin = new Thickness(0, 6, 0, 6)
        };
        panel.Children.Add(cuStrategyCombo);

        var pkStatus = CtoPeekabooBridge.Inspect();
        var pkLabel = Ui.Label(
            pkStatus.IsInstalled ? $"✓ peekaboo-win : {pkStatus.ExecutablePath}" : "⚠ peekaboo-win introuvable",
            size: 11.5,
            muted: true,
            mono: true);
        pkLabel.Margin = new Thickness(0, 2, 0, 12);
        panel.Children.Add(pkLabel);

        Ui.AcceptCancel(panel, dialog, () =>
        {
            cto.WorkerSettings.IsDynamic = dynamicCheck.IsChecked == true;
            cto.WorkerSettings.Agent = fixedAgentCombo.SelectedIndex switch
            {
                1 => ChatableAgentKind.Agy,
                2 => ChatableAgentKind.Claude,
                3 => ChatableAgentKind.Codex,
                _ => null
            };
            foreach (var (level, ed) in gridEditors)
            {
                var ag = ChatableAgentExtensions.ParseAgent(ed.Agent.SelectedItem as string);
                var m = ed.Model.Text.Trim();
                var e = ed.Effort.Text.Trim();
                if (m.Length > 0)
                {
                    cto.WorkerSettings.Grid[level.ToKey()] = new CtoWorkerProfileChoice
                    {
                        Agent = ag,
                        Model = m,
                        Effort = e.Length > 0 ? e : null
                    };
                }
            }
            cto.ComputerUseSettings.Strategy = cuStrategyCombo.SelectedIndex switch
            {
                1 => CtoComputerUseStrategy.SameAsCto,
                2 => CtoComputerUseStrategy.Custom,
                _ => CtoComputerUseStrategy.FastDefault
            };
            RefreshHeaderControls();
            queueSave();
            return true;
        }, "Enregistrer");

        dialog.ShowDialog();
    }

    private void ResetConversation()
    {
        CancelTurn();
        workspace.Cto.ConversationIds.Clear();
        transcript = new ChatableTranscriptDocument { ThreadId = workspace.Cto.TabId };
        chatableStore.SaveTranscript(workspace.Cto.TabId, transcript);
        RenderTranscript();
        queueSave();
    }

    private void RenderTranscript()
    {
        transcriptStack.Children.Clear();
        if (transcript.Messages.Count == 0)
        {
            var welcome = Ui.Label("Mode CTO — Pilotez vos projets Windows, WSL et SSH avec des workers asynchrones.", size: 13, muted: true);
            welcome.Margin = new Thickness(0, 24, 0, 8);
            transcriptStack.Children.Add(welcome);
            return;
        }

        foreach (var msg in transcript.Messages)
            transcriptStack.Children.Add(BuildMessageElement(msg));

        transcriptScroll.ScrollToEnd();
    }

    private FrameworkElement BuildMessageElement(ChatableMessage msg)
    {
        if (msg.Role == ChatableMessageRole.User)
        {
            var bubble = new Border
            {
                CornerRadius = new CornerRadius(10),
                Padding = new Thickness(12, 8, 12, 8),
                Margin = new Thickness(60, 4, 0, 10),
                HorizontalAlignment = HorizontalAlignment.Right
            };
            bubble.SetResourceReference(Border.BackgroundProperty, Ui.KeySelected);
            var txt = Ui.Label(msg.Text, size: 13);
            txt.TextWrapping = TextWrapping.Wrap;
            bubble.Child = txt;
            return bubble;
        }

        var container = new StackPanel { Margin = new Thickness(0, 2, 0, 14) };
        var md = new MarkdownView(msg.Text, openLink);
        container.Children.Add(md);
        if (!string.IsNullOrWhiteSpace(msg.Error))
        {
            var err = Ui.Label(msg.Error, size: 12);
            err.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyAttention);
            err.TextWrapping = TextWrapping.Wrap;
            container.Children.Add(err);
        }
        return container;
    }

    private void SubmitFromComposer()
    {
        var text = composer.Text.Trim();
        if (text.Length == 0 || activeTurn is not null)
            return;
        composer.Text = "";
        SendPrompt(text);
    }

    private void SendPrompt(string userPrompt)
    {
        if (activeTurn is not null)
            return;

        var cto = workspace.Cto;
        var targets = getTargets();
        var userMsg = new ChatableMessage
        {
            Role = ChatableMessageRole.User,
            Agent = cto.AgentKind,
            Text = userPrompt
        };
        transcript.Messages.Add(userMsg);

        var assistantMsg = new ChatableMessage
        {
            Role = ChatableMessageRole.Assistant,
            Agent = cto.AgentKind,
            Text = ""
        };
        transcript.Messages.Add(assistantMsg);
        streamingMessage = assistantMsg;
        chatableStore.SaveTranscript(cto.TabId, transcript);

        RenderTranscript();

        // Replace last rendered assistant element with live streaming markdown + activity
        var liveHost = new StackPanel { Margin = new Thickness(0, 2, 0, 14) };
        streamingActivityText = Ui.Label("Réflexion…", size: 11.5, muted: true, mono: true);
        streamingActivityText.Margin = new Thickness(0, 0, 0, 4);
        liveHost.Children.Add(streamingActivityText);
        streamingMarkdownView = new MarkdownView(null, openLink);
        liveHost.Children.Add(streamingMarkdownView);
        if (transcriptStack.Children.Count > 0)
            transcriptStack.Children[^1] = liveHost;

        sendBtn.Visibility = Visibility.Collapsed;
        stopBtn.Visibility = Visibility.Visible;

        var convId = cto.GetConversationId(cto.AgentKind);
        var wrapped = CtoPromptBuilder.WrapUserPrompt(
            userPrompt: userPrompt,
            tabId: cto.TabId,
            targets: targets,
            workers: workerManager.Workers,
            includeFullInstructions: string.IsNullOrWhiteSpace(convId),
            detailedReplies: cto.DetailedReplies,
            screenMode: cto.ScreenAccessMode,
            peekabooStatus: CtoPeekabooBridge.Inspect(),
            workerSettings: cto.WorkerSettings,
            orchestrator: cto.AgentKind);

        var useWslOrchestrator = !string.IsNullOrWhiteSpace(cto.OrchestratorDistribution);
        var orchestratorLocation = useWslOrchestrator
            ? new ExecutionLocation(HostKind.Wsl, "~", cto.OrchestratorDistribution!.Trim())
            : ExecutionLocation.Home;

        var extraDirs = useWslOrchestrator
            ? targets
                .Where(t => t.HostKind == HostKind.Local ||
                            (t.HostKind == HostKind.Wsl && string.Equals(t.Distribution, cto.OrchestratorDistribution, StringComparison.OrdinalIgnoreCase)))
                .Select(t => WslPaths.ToWslPath(t.Directory))
                .ToArray()
            : targets
                .Where(static t => t.HostKind == HostKind.Local && Directory.Exists(t.Directory))
                .Select(static t => t.Directory)
                .ToArray();

        var request = new ChatableTurnRequest(
            Agent: cto.AgentKind,
            Prompt: wrapped,
            Location: orchestratorLocation,
            Connections: workspace.Connections,
            ConversationId: convId,
            TabId: cto.TabId,
            Model: cto.GetModelOverride(cto.AgentKind),
            Effort: cto.GetEffortOverride(cto.AgentKind),
            ExtraEnvironment: getExtraEnv(),
            AdditionalDirectories: extraDirs);

        var buf = new StringBuilder();
        activeTurn = agentClient.StartTurn(
            request,
            update =>
            {
                _ = owner.Dispatcher.InvokeAsync(() =>
                {
                    if (disposed || streamingMessage != assistantMsg) return;
                    switch (update)
                    {
                        case ChatableStreamUpdate.ConversationId cid:
                            cto.SetConversationId(cto.AgentKind, cid.Id);
                            queueSave();
                            break;
                        case ChatableStreamUpdate.TextDelta delta:
                            buf.Append(delta.Delta);
                            assistantMsg.Text = buf.ToString();
                            if (!streamThrottle.IsEnabled)
                                streamThrottle.Start();
                            break;
                        case ChatableStreamUpdate.Activity act:
                            if (streamingActivityText is not null)
                                streamingActivityText.Text = act.Label ?? "";
                            break;
                    }
                }, DispatcherPriority.Background);
            },
            outcome =>
            {
                _ = owner.Dispatcher.InvokeAsync(() =>
                {
                    if (disposed) return;
                    streamThrottle.Stop();
                    activeTurn = null;
                    streamingMessage = null;
                    streamingMarkdownView = null;
                    streamingActivityText = null;
                    sendBtn.Visibility = Visibility.Visible;
                    stopBtn.Visibility = Visibility.Collapsed;

                    switch (outcome)
                    {
                        case ChatableTurnOutcome.Succeeded ok:
                            if (!string.IsNullOrWhiteSpace(ok.Result.ConversationId))
                                cto.SetConversationId(cto.AgentKind, ok.Result.ConversationId);
                            assistantMsg.Text = string.IsNullOrWhiteSpace(ok.Result.ResponseText)
                                ? buf.ToString()
                                : ok.Result.ResponseText;
                            _ = ExecuteInlineCtoActionsAsync(assistantMsg.Text);
                            break;
                        case ChatableTurnOutcome.Failed fail:
                            assistantMsg.Error = fail.ErrorMessage;
                            break;
                        case ChatableTurnOutcome.Cancelled:
                            if (string.IsNullOrWhiteSpace(assistantMsg.Text))
                                assistantMsg.Text = "_Réponse arrêtée._";
                            break;
                    }

                    chatableStore.SaveTranscript(cto.TabId, transcript);
                    RenderTranscript();
                    queueSave();
                }, DispatcherPriority.Background);
            });
    }

    private async Task ExecuteInlineCtoActionsAsync(string markdown)
    {
        var directives = CtoActionBlockParser.Parse(markdown);
        foreach (var directive in directives)
        {
            try
            {
                switch (directive)
                {
                    case CtoActionDirective.Spawn sp:
                        await workerManager.SpawnWorkerAsync(new CtoWorkerSpawnOptions(
                            Prompt: sp.Prompt,
                            Name: sp.Name,
                            Path: sp.Path,
                            Agent: sp.Agent,
                            Model: sp.Model,
                            Effort: sp.Effort,
                            Isolated: sp.Isolated,
                            TargetId: sp.TargetId,
                            ComputerUse: sp.ComputerUse));
                        break;
                    case CtoActionDirective.Send sd:
                        workerManager.SendToWorker(sd.WorkerId, sd.Prompt);
                        break;
                    case CtoActionDirective.Stop st:
                        workerManager.StopWorker(st.WorkerId);
                        break;
                }
            }
            catch
            {
                // Surface errors on next turn if needed.
            }
        }
    }

    private void CancelTurn()
    {
        activeTurn?.Cancel();
        activeTurn = null;
        sendBtn.Visibility = Visibility.Visible;
        stopBtn.Visibility = Visibility.Collapsed;
    }

    private static string Truncate(string text, int max)
    {
        var clean = (text ?? "").Trim();
        return clean.Length <= max ? clean : clean[..(max - 1)] + "…";
    }

    public void Dispose()
    {
        disposed = true;
        streamThrottle.Stop();
        activeTurn?.Cancel();
    }
}
