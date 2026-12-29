using System.ComponentModel;
using System.IO;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Execution;
using Termiable.Core.Terminal;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Terminal;

internal sealed class TerminalPane : IDisposable
{
    private readonly PaneState model;
    private readonly SessionState session;
    private readonly WorkspaceState workspace;
    private readonly ContentControl content = new();
    private readonly TextBlock status = new() { Margin = new Thickness(10, 5, 10, 5), TextWrapping = TextWrapping.Wrap };
    private readonly DispatcherTimer syncFlushTimer;
    private readonly DispatcherTimer reconnectTimer;
    private readonly StringBuilder recentOutputTail = new(1024);

    private TerminalCanvas? canvas;
    private ConsoleProcess? process;
    private int generation;
    private bool disposed;
    private bool starting;
    private bool syncDeferred;
    private bool userDisconnected;
    private bool waitingForReconnect;
    private int reconnectAttempt;
    private int reconnectCountdown;
    private int discoveryGeneration;
    private DateTime startedAt;
    private DateTime lastDiscoveryAt;
    private string previousTitle = "";
    private string previousRawAgent = "";
    private string previousRawState = "";
    private string previousDirectory = "";

    internal DockPanel View { get; } = new() { LastChildFill = true, Background = System.Windows.Media.Brushes.Transparent };
    internal Guid? InheritDirectoryFromPaneId { get; set; }
    internal string? InheritWslTtyDevice { get; set; }
    internal Action? Changed { get; set; }
    internal Action? Focused { get; set; }
    internal Action<string>? Link { get; set; }
    internal Action<ChatableOscPayload>? ChatableRequested { get; set; }
    internal Func<ExecutionLocation, ConsoleCommand, ConsoleCommand>? ConfigureLaunch { get; set; }

    internal SessionAgentKind? AgentKind { get; private set; }
    internal AgentProgramState ProgramState { get; private set; } = AgentProgramState.Idle;
    internal DateTimeOffset ActivitySince { get; private set; } = DateTimeOffset.UtcNow;
    internal bool NeedsApproval { get; private set; }
    internal string Agent => AgentKind?.ToDisplayName() ?? "";
    internal string AgentWire => AgentKind?.ToSlug() ?? "";
    internal string AgentState => ProgramState.ToSlug();
    internal string Title { get; private set; } = "";
    internal bool Running => process is not null;
    internal string Device => canvas?.Engine.Metadata(4) ?? "";
    internal string Text(int lines) => canvas?.Engine.Text(lines) ?? "";

    internal TerminalPane(PaneState model, SessionState session, WorkspaceState workspace)
    {
        this.model = model;
        this.session = session;
        this.workspace = workspace;

        status.SetResourceReference(TextBlock.ForegroundProperty, Ui.KeyMuted);
        status.FontSize = 12;

        syncFlushTimer = new DispatcherTimer(DispatcherPriority.Render)
        {
            Interval = TimeSpan.FromMilliseconds(150)
        };
        syncFlushTimer.Tick += (_, _) =>
        {
            syncFlushTimer.Stop();
            if (syncDeferred)
            {
                syncDeferred = false;
                canvas?.Refresh(redraw: true);
            }
        };

        reconnectTimer = new DispatcherTimer(DispatcherPriority.Background)
        {
            Interval = TimeSpan.FromSeconds(1)
        };
        reconnectTimer.Tick += (_, _) => OnReconnectTick();

        DockPanel.SetDock(status, Dock.Bottom);
        View.Children.Add(status);
        View.Children.Add(content);
        status.Visibility = Visibility.Collapsed;
        ShowOpen();
    }

    internal LivePaneAgentInfo? GetLiveAgentInfo() =>
        Running && AgentKind is { } kind
            ? new LivePaneAgentInfo(
                PaneId: model.Id,
                Agent: kind,
                State: ProgramState,
                ConversationTitle: string.IsNullOrWhiteSpace(Title) ? null : Title,
                ActivitySince: ActivitySince,
                NeedsApproval: NeedsApproval)
            : null;

    internal string? TryGetLiveDirectory()
    {
        if (session.Location.Kind == HostKind.Local && process?.TryGetForegroundDirectory() is { Length: > 0 } liveDir)
        {
            model.Directory = liveDir;
            return liveDir;
        }
        return model.Directory ?? session.Location.Directory;
    }

    private void ShowOpen()
    {
        var open = Ui.Button("Ouvrir le terminal", Activate);
        open.HorizontalAlignment = HorizontalAlignment.Center;
        open.VerticalAlignment = VerticalAlignment.Center;
        content.Content = open;
    }

    internal void Activate()
    {
        if (disposed) return;
        userDisconnected = false;
        if (waitingForReconnect)
        {
            CancelReconnectTimer();
            Start();
            return;
        }
        if (process is null && !starting)
            Start();
        else
            canvas?.Focus();
    }

    internal async void Start()
    {
        if (disposed || starting || process is not null)
            return;

        starting = true;
        userDisconnected = false;
        CancelReconnectTimer();
        var request = ++generation;

        try
        {
            Report("");
            if (InheritDirectoryFromPaneId is Guid sourcePaneId && session.Location.Kind == HostKind.Ssh)
            {
                InheritDirectoryFromPaneId = null;
                var inherited = await SshSessions.TryGetPaneDirectory(session.Location, workspace.Connections, sourcePaneId);
                if (!string.IsNullOrWhiteSpace(inherited))
                    model.Directory = inherited;
            }
            else if (InheritWslTtyDevice is { Length: > 0 } sourceWslTty && session.Location.Kind == HostKind.Wsl)
            {
                InheritWslTtyDevice = null;
                var inherited = await SshSessions.TryGetWslTtyDirectory(session.Location, sourceWslTty);
                if (!string.IsNullOrWhiteSpace(inherited))
                    model.Directory = inherited;
            }

            var restored = session.Location with { Directory = model.Directory ?? session.Location.Directory };
            if (restored.Kind == HostKind.Ssh)
                await SshSessions.Prepare(restored.Connection(workspace.Connections));

            if (disposed || request != generation)
                return;

            recentOutputTail.Clear();
            previousTitle = "";
            previousRawAgent = "";
            previousRawState = "";
            previousDirectory = "";

            if (canvas is null)
            {
                var engine = new TerminalEngine(80, 24, workspace.Preferences.History);
                var surface = new TerminalCanvas(engine);
                canvas = surface;
                surface.SetAppearance(Palette(), workspace.Preferences.FontSize);
                surface.RawInput += SendBytes;
                surface.GridResized += Resize;
                surface.OpenLink += address => Link?.Invoke(address);
                surface.Activated += () => Focused?.Invoke();
                content.Content = surface;
            }
            else
            {
                canvas.Engine.ResetInputModes();
                canvas.SetAppearance(Palette(), workspace.Preferences.FontSize);
                if (!ReferenceEquals(content.Content, canvas))
                    content.Content = canvas;
            }

            var initialCols = canvas.Columns;
            var initialRows = canvas.Rows;
            var saved = model.EffectiveConversation;
            bool? remoteIsWin = restored.Kind == HostKind.Ssh
                ? SshSessions.IsWindowsHost(restored.Connection(workspace.Connections))
                : null;
            var command = restored.Shell(
                workspace.Connections,
                model.Id,
                saved?.Agent,
                saved?.Id,
                shellPreference: workspace.Preferences.WindowsShell,
                remoteIsWindows: remoteIsWin);
            var configured = ConfigureLaunch?.Invoke(restored, command) ?? command;

            process = ConsoleProcess.Start(
                configured,
                initialCols,
                initialRows,
                bytes =>
                {
                    View.Dispatcher.Invoke(() => Receive(request, bytes), DispatcherPriority.Background);
                },
                exitInfo =>
                {
                    _ = View.Dispatcher.InvokeAsync(() => Exited(request, exitInfo), DispatcherPriority.Background);
                });

            startedAt = DateTime.UtcNow;
            if (View.IsVisible)
            {
                canvas.Focus();
                _ = View.Dispatcher.InvokeAsync(() =>
                {
                    if (!disposed && request == generation && View.IsVisible)
                        canvas?.Focus();
                }, DispatcherPriority.Input);
            }
            Changed?.Invoke();
        }
        catch (Exception error) when (error is InvalidOperationException or IOException or Win32Exception or
                                           DllNotFoundException or System.Runtime.InteropServices.ExternalException or TimeoutException)
        {
            Report(error.Message);
            if (session.Location.Kind == HostKind.Ssh &&
                RemoteReconnectPolicy.ShouldAutoReconnect(255, error.Message, userDisconnected))
            {
                ScheduleReconnect();
            }
            else if (canvas is null)
            {
                ShowOpen();
            }
        }
        finally
        {
            if (request == generation)
                starting = false;
        }
    }

    private void Receive(int request, ReadOnlyMemory<byte> bytes)
    {
        if (disposed || request != generation || canvas is not { } surface)
            return;

        AppendDiagnosticTail(bytes.Span);

        var engine = surface.Engine;
        var reply = engine.Feed(bytes.Span);
        if (reply is { Length: > 0 })
            process?.Send(reply);

        // Drain OSC 52 clipboard writes
        while (engine.PopClipboard() is { } clipboardText)
        {
            try { Clipboard.SetText(clipboardText); }
            catch { /* clipboard busy */ }
        }

        // Drain OSC 7503 Chatable launch requests (`cta`)
        while (engine.PopChatable() is { } rawOsc)
        {
            if (ChatableOscPayload.Parse(rawOsc) is { } payload)
                ChatableRequested?.Invoke(payload);
        }

        // DEC 2026 Synchronized Output batching with 150ms flush safeguard.
        // Note: engine.State() consumes and resets the dirty row range in Swift, so we pass
        // the returned TerminalState directly to ApplyState() instead of querying State() twice.
        var termState = engine.State();
        if (termState.Modes.HasFlag(TerminalModes.SynchronizedOutput))
        {
            syncDeferred = true;
            if (!syncFlushTimer.IsEnabled)
                syncFlushTimer.Start();
        }
        else
        {
            var forceRedraw = syncDeferred;
            if (syncFlushTimer.IsEnabled)
                syncFlushTimer.Stop();
            syncDeferred = false;
            surface.ApplyState(termState, redraw: forceRedraw);
        }

        var title = engine.Metadata(0);
        var rawAgent = engine.Metadata(1);
        var rawState = engine.Metadata(2);
        var working = engine.Metadata(3);

        if (session.Location.Kind == HostKind.Ssh &&
            title.Contains("Mimpli remote ready", StringComparison.OrdinalIgnoreCase))
        {
            reconnectAttempt = 0;
        }

        var moved = working != previousDirectory &&
                    Uri.TryCreate(working, UriKind.Absolute, out var directoryUri) &&
                    directoryUri.IsFile;
        previousDirectory = working;
        if (moved && Uri.TryCreate(working, UriKind.Absolute, out var reported))
        {
            var path = session.Location.UsesWindowsPaths
                ? reported.LocalPath
                : Uri.UnescapeDataString(reported.AbsolutePath);
            if (!path.Any(char.IsControl) &&
                (session.Location.UsesWindowsPaths ? Path.IsPathFullyQualified(path) : path.StartsWith('/')))
            {
                model.Directory = path;
            }
        }

        var projectNames = CodexTerminalTitle.ProjectNames(model.Directory ?? session.Location.Directory);
        var codexMatch = CodexTerminalTitle.Parse(title, projectNames);
        var claudeTitle = AgentProcessIdentity.CleanClaudeTitle(title, reportedStatus: false);

        var resolvedKind = SessionAgentKindExtensions.ParseOrNull(rawAgent);
        if (resolvedKind is null)
        {
            if (codexMatch is not null)
                resolvedKind = SessionAgentKind.Codex;
            else if (claudeTitle is not null)
                resolvedKind = SessionAgentKind.Claude;
        }

        // If local Windows shell returned to idle foreground prompt with no child processes, clear stale agent state.
        if (resolvedKind is not null &&
            string.IsNullOrEmpty(rawAgent) &&
            session.Location.Kind == HostKind.Local &&
            process?.IsForegroundShell() == true)
        {
            resolvedKind = null;
        }

        var approvalHint = title.Contains("Action Required", StringComparison.OrdinalIgnoreCase);
        var nextProgramState = resolvedKind is null
            ? AgentProgramState.Idle
            : AgentProgramStateExtensions.Parse(rawState, needsApproval: approvalHint);

        var metadataChanged = moved ||
                              title != previousTitle ||
                              rawAgent != previousRawAgent ||
                              rawState != previousRawState ||
                              resolvedKind != AgentKind ||
                              nextProgramState != ProgramState ||
                              approvalHint != NeedsApproval;

        if (!metadataChanged)
            return;

        var hadAgentBefore = AgentKind is not null;
        var stateChanged = resolvedKind != AgentKind || nextProgramState != ProgramState;

        previousTitle = title;
        previousRawAgent = rawAgent;
        previousRawState = rawState;
        NeedsApproval = resolvedKind is not null && approvalHint;

        if (stateChanged)
            ActivitySince = DateTimeOffset.UtcNow;

        AgentKind = resolvedKind;
        ProgramState = nextProgramState;

        if (resolvedKind is { } activeAgent)
        {
            UpdateImmediateTitleAndHints(activeAgent, title, codexMatch, claudeTitle);
            TriggerAgentDiscovery(request, activeAgent, title);
        }
        else
        {
            Title = "";
            if (hadAgentBefore || (session.Location.Kind == HostKind.Local && process?.IsForegroundShell() == true))
            {
                // Returning to an idle foreground shell clears the saved resume conversation.
                model.EffectiveConversation = null;
            }
        }

        Changed?.Invoke();
    }

    private void UpdateImmediateTitleAndHints(
        SessionAgentKind agent,
        string terminalTitle,
        CodexTitleMatch? codexMatch,
        string? claudeTitle)
    {
        switch (agent)
        {
            case SessionAgentKind.Codex:
                if (codexMatch?.Kind == CodexTitleKind.ThreadId)
                    model.EffectiveConversation = new SavedAgentConversation("codex", codexMatch.Value);
                else if (codexMatch?.Kind == CodexTitleKind.Name)
                    Title = AgentProcessIdentity.FormatTitle(codexMatch.Value) ?? Title;
                break;

            case SessionAgentKind.Claude:
                if (claudeTitle is not null)
                    Title = claudeTitle;
                else if (AgentProcessIdentity.CleanClaudeTitle(terminalTitle, reportedStatus: true) is { } cleaned)
                    Title = cleaned;
                break;

            case SessionAgentKind.Agy:
                if (string.IsNullOrEmpty(Title) &&
                    !string.IsNullOrWhiteSpace(terminalTitle) &&
                    !terminalTitle.Equals("Termiable", StringComparison.OrdinalIgnoreCase) &&
                    !terminalTitle.Equals("Termiable Dev", StringComparison.OrdinalIgnoreCase) &&
                    !terminalTitle.Equals("Mimpli", StringComparison.OrdinalIgnoreCase))
                {
                    Title = AgentProcessIdentity.FormatTitle(terminalTitle) ?? "";
                }
                break;
        }
    }

    private void TriggerAgentDiscovery(int request, SessionAgentKind agent, string terminalTitle)
    {
        var now = DateTime.UtcNow;
        var saved = model.EffectiveConversation;
        var needsId = saved is null || !string.Equals(saved.Agent, agent.ToSlug(), StringComparison.OrdinalIgnoreCase);
        if (!needsId && (now - lastDiscoveryAt) < TimeSpan.FromSeconds(3))
            return;

        lastDiscoveryAt = now;
        var discReq = ++discoveryGeneration;
        var target = session.Location with { Directory = model.Directory ?? session.Location.Directory };
        var shellPid = process?.ProcessId;
        var tty = Device;
        var knownId = saved is not null && string.Equals(saved.Agent, agent.ToSlug(), StringComparison.OrdinalIgnoreCase)
            ? saved.Id
            : null;

        _ = Task.Run(async () =>
        {
            var discovered = await AgentProcessIdentity.DiscoverAsync(
                location: target,
                connections: workspace.Connections,
                agent: agent,
                terminalTitle: terminalTitle,
                shellPid: shellPid,
                ttyDevice: tty,
                paneId: model.Id,
                knownConversationId: knownId).ConfigureAwait(false);

            _ = View.Dispatcher.InvokeAsync(() =>
            {
                if (disposed || request != generation || discReq != discoveryGeneration || AgentKind != agent)
                    return;

                var updated = false;
                if (!string.IsNullOrEmpty(discovered.ConversationId) &&
                    (discovered.VerifiedOnDisk || agent == SessionAgentKind.Codex))
                {
                    var nextSaved = new SavedAgentConversation(agent.ToSlug(), discovered.ConversationId);
                    if (model.EffectiveConversation != nextSaved)
                    {
                        model.EffectiveConversation = nextSaved;
                        updated = true;
                    }
                }

                if (!string.IsNullOrWhiteSpace(discovered.ConversationTitle) &&
                    (string.IsNullOrEmpty(Title) || discovered.TitleIsFinal))
                {
                    if (!string.Equals(Title, discovered.ConversationTitle, StringComparison.Ordinal))
                    {
                        Title = discovered.ConversationTitle!;
                        updated = true;
                    }
                }

                if (updated)
                    Changed?.Invoke();
            }, DispatcherPriority.Background);
        });
    }

    private void Exited(int request, TerminalExitInfo exit)
    {
        if (request != generation || disposed)
            return;

        syncFlushTimer.Stop();
        if (syncDeferred)
        {
            syncDeferred = false;
            canvas?.Refresh(redraw: true);
        }

        process = null;
        starting = false;
        AgentKind = null;
        ProgramState = AgentProgramState.Idle;
        NeedsApproval = false;
        Title = "";

        if (session.Location.Kind == HostKind.Ssh)
        {
            var diagnostic = exit.Error?.Message ?? recentOutputTail.ToString();
            if (RemoteReconnectPolicy.ShouldAutoReconnect(exit.ExitCode, diagnostic, userDisconnected))
            {
                ScheduleReconnect();
                Changed?.Invoke();
                return;
            }
            if (exit.ExitCode == 0)
                model.EffectiveConversation = null;
        }
        else
        {
            // Intentional shell exit clears saved resume conversation.
            if (exit.Error is null)
                model.EffectiveConversation = null;
        }

        Report(exit.Error?.Message ?? "Le terminal est fermé.");
        DestroyCanvasAndShowOpen();
        Changed?.Invoke();

        if (exit.Error is null &&
            session.Location.Kind != HostKind.Ssh &&
            !userDisconnected &&
            View.IsVisible &&
            DateTime.UtcNow - startedAt > TimeSpan.FromSeconds(2))
        {
            _ = View.Dispatcher.InvokeAsync(() =>
            {
                if (View.IsVisible && request == generation && !disposed && !userDisconnected)
                    Activate();
            }, DispatcherPriority.Background);
        }
    }

    private void ScheduleReconnect()
    {
        waitingForReconnect = true;
        var delay = RemoteReconnectPolicy.DelaySeconds(reconnectAttempt);
        reconnectAttempt++;
        reconnectCountdown = delay;
        UpdateReconnectBanner();
        reconnectTimer.Start();
    }

    private void OnReconnectTick()
    {
        if (disposed || !waitingForReconnect)
        {
            reconnectTimer.Stop();
            return;
        }

        reconnectCountdown--;
        if (reconnectCountdown <= 0)
        {
            CancelReconnectTimer();
            Start();
        }
        else
        {
            UpdateReconnectBanner();
        }
    }

    private void UpdateReconnectBanner() =>
        Report($"SSH connection lost — reconnecting in {reconnectCountdown}s… (press Enter to reconnect immediately)");

    private void CancelReconnectTimer()
    {
        waitingForReconnect = false;
        reconnectTimer.Stop();
    }

    /// <summary>
    /// Invoked by <see cref="RemoteReconnectMonitor"/> after system sleep/wake or network interface change
    /// so half-open SSH client sockets recycle immediately.
    /// </summary>
    internal void RecycleAfterWake(bool wokeFromSleep)
    {
        if (disposed || session.Location.Kind != HostKind.Ssh || userDisconnected)
            return;

        if (waitingForReconnect)
        {
            CancelReconnectTimer();
            reconnectAttempt = 0;
            Start();
        }
        else if (wokeFromSleep && process is { } activeProc)
        {
            // Terminate half-open pre-sleep ssh.exe transport and immediately re-attach to remote tmux session.
            generation++;
            process = null;
            activeProc.Dispose();
            reconnectAttempt = 0;
            Start();
        }
    }

    internal void SendBytes(byte[] bytes)
    {
        if (waitingForReconnect && RemoteReconnectPolicy.IsReconnectKeyInput(bytes))
        {
            CancelReconnectTimer();
            reconnectAttempt = 0;
            Start();
            return;
        }
        if (process is null)
            return;
        if (!process.Send(bytes))
            Report("Le tampon de saisie du terminal est plein.");
    }

    internal void Send(string text) => SendBytes(Encoding.UTF8.GetBytes(text));

    internal bool TrySend(string text) => process?.Send(Encoding.UTF8.GetBytes(text)) == true;

    internal void Copy() => canvas?.CopySelection();
    internal void Paste() => canvas?.Paste();
    internal void Appearance() => canvas?.SetAppearance(Palette(), workspace.Preferences.FontSize);

    private TerminalPalette Palette() =>
        TerminalPalette.Create(
            workspace.Preferences.TerminalTheme,
            workspace.Preferences.EffectiveDark,
            workspace.Preferences.CustomColors);

    private void Resize(int columns, int rows, int pxWidth, int pxHeight)
    {
        try
        {
            process?.Resize(
                (short)Math.Clamp(columns, 1, short.MaxValue),
                (short)Math.Clamp(rows, 1, short.MaxValue),
                (short)Math.Clamp(pxWidth, 0, short.MaxValue),
                (short)Math.Clamp(pxHeight, 0, short.MaxValue));
        }
        catch (System.Runtime.InteropServices.ExternalException error)
        {
            Report(error.Message);
        }
    }

    private void AppendDiagnosticTail(ReadOnlySpan<byte> bytes)
    {
        if (session.Location.Kind != HostKind.Ssh || bytes.IsEmpty)
            return;
        var chunk = Encoding.UTF8.GetString(bytes[..Math.Min(bytes.Length, 512)]);
        recentOutputTail.Append(chunk);
        if (recentOutputTail.Length > 1024)
            recentOutputTail.Remove(0, recentOutputTail.Length - 1024);
    }

    private void Report(string message)
    {
        status.Text = message;
        status.Visibility = message.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private void DestroyCanvasAndShowOpen()
    {
        canvas?.Engine.Dispose();
        canvas = null;
        ShowOpen();
    }

    internal void Stop(bool preserveConversation = false)
    {
        userDisconnected = true;
        CancelReconnectTimer();
        syncFlushTimer.Stop();
        syncDeferred = false;
        generation++;
        starting = false;
        process?.Dispose();
        process = null;
        if (!preserveConversation)
            model.EffectiveConversation = null;
        AgentKind = null;
        ProgramState = AgentProgramState.Idle;
        NeedsApproval = false;
        Title = "";
        Report("");
        DestroyCanvasAndShowOpen();
        Changed?.Invoke();
    }

    public void Dispose()
    {
        if (disposed)
            return;
        disposed = true;
        Stop(preserveConversation: true);
    }
}
