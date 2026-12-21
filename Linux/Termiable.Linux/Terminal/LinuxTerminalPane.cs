using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Control;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Terminal;
using Termiable.Core.Workspace;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Terminal;

internal sealed class LinuxTerminalHostContext
{
    public required string ProfileDirectory { get; init; }
    public required string ControlConfigPath { get; init; }
    public required Func<Preferences> PreferencesProvider { get; init; }
    public required Func<IReadOnlyList<SshConnection>> ConnectionsProvider { get; init; }
    public required Func<TerminalPalette> PaletteProvider { get; init; }
    public required RemoteReconnectMonitor ReconnectMonitor { get; init; }
    public required Action<Guid, string?> RegisterBrowserToken { get; init; }
    public required Action<Guid> OnPaneClosed { get; init; }
    public required Action<string> OnCreateProjectFromFolder { get; init; }
}

internal sealed class LinuxTerminalPane : IDisposable
{
    private readonly PaneState model;
    private readonly ExecutionLocation sessionLocation;
    private readonly LinuxTerminalHostContext host;
    private readonly Action<LinuxTerminalPane, bool>? onSplitRequested;
    private readonly Action<LinuxTerminalPane>? onCloseRequested;
    private readonly Action<LinuxTerminalPane> onFocused;
    private readonly Action<LinuxTerminalPane> onMetadataChanged;
    private readonly Action<LinuxTerminalPane, ChatableOscPayload>? onOpenChatable;
    private readonly bool canClosePane;

    private readonly TerminalEngine engine;
    private readonly LinuxTerminalCanvas canvas;
    private readonly nint lazyCard;
    private readonly nint lazyDirLabel;
    private readonly nint statusBanner;
    private readonly nint statusBannerLabel;
    private readonly ConcurrentQueue<byte[]> outputChunks = new();
    private readonly StringBuilder recentOutputTail = new();

    private PosixPtyProcess? pty;
    private int pumpScheduled;
    private uint syncFlushTimerId;
    private uint inspectTimerId;
    private uint reconnectTimerId;
    private bool activated;
    private bool starting;
    private bool disposed;
    private bool userDisconnected;
    private bool sawAgentInRun;
    private int reconnectAttempt;
    private int discoveryInFlight;
    private DateTimeOffset lastDiscoveryUtc = DateTimeOffset.MinValue;
    private DateTimeOffset activitySince = DateTimeOffset.UtcNow;

    private string lastTitle = "";
    private string lastProgramApp = "";
    private string lastProgramState = "";
    private string lastTtyDevice = "";
    private string? liveWorkingDirectory;
    private SessionAgentKind? currentAgentKind;
    private AgentProgramState currentAgentState = AgentProgramState.Idle;
    private string? discoveredTitle;
    private string? browserToken;

    public PaneState Model => model;
    public Guid Id => model.Id;
    public nint RootWidget { get; }
    public bool IsActivated => activated;
    public bool IsRunning => pty is not null && !disposed;
    public string StateName => IsRunning ? "running" : (starting ? "starting" : (activated ? "exited" : "saved"));

    public string CurrentDirectory =>
        !string.IsNullOrWhiteSpace(liveWorkingDirectory)
            ? liveWorkingDirectory
            : !string.IsNullOrWhiteSpace(model.Directory)
                ? model.Directory
                : sessionLocation.Directory;

    public string? ProgramApplication => currentAgentKind?.ToProgramApplication();

    public LivePaneAgentInfo? LiveAgentInfo =>
        currentAgentKind is { } kind && IsRunning
            ? new LivePaneAgentInfo(
                PaneId: model.Id,
                Agent: kind,
                State: currentAgentState,
                ConversationTitle: FirstNonEmpty(discoveredTitle, CleanFallbackTitle(lastTitle)),
                ActivitySince: activitySince)
            : null;

    public LinuxTerminalPane(
        PaneState model,
        ExecutionLocation sessionLocation,
        LinuxTerminalHostContext host,
        Action<LinuxTerminalPane, bool>? onSplitRequested,
        Action<LinuxTerminalPane>? onCloseRequested,
        Action<LinuxTerminalPane> onFocused,
        Action<LinuxTerminalPane> onMetadataChanged,
        Action<LinuxTerminalPane, ChatableOscPayload>? onOpenChatable,
        bool canClosePane)
    {
        this.model = model;
        this.sessionLocation = sessionLocation;
        this.host = host;
        this.onSplitRequested = onSplitRequested;
        this.onCloseRequested = onCloseRequested;
        this.onFocused = onFocused;
        this.onMetadataChanged = onMetadataChanged;
        this.onOpenChatable = onOpenChatable;
        this.canClosePane = canClosePane;

        var historyLimit = Math.Clamp(host.PreferencesProvider().History, 500, 50_000);
        engine = new TerminalEngine(80, 24, historyLimit);
        liveWorkingDirectory = model.Directory ?? sessionLocation.Directory;

        RootWidget = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(RootWidget, 1, 1);

        // Reconnect / error status banner
        statusBanner = GtkUi.Box(vertical: false, spacing: 8, cssClass: "tl-toolbar");
        statusBannerLabel = GtkUi.Label("", cssClass: "tl-small tl-attention", wrap: true);
        LinuxNative.tl_gtk_widget_set_expand(statusBannerLabel, 1, 0);
        var reconnectNowBtn = GtkUi.Button("Reconnect now", () =>
        {
            CancelReconnectTimer();
            _ = LaunchProcessAsync(skipResume: false);
        }, cssClass: "tl-btn-primary");
        LinuxNative.tl_gtk_box_append(statusBanner, statusBannerLabel);
        LinuxNative.tl_gtk_box_append(statusBanner, reconnectNowBtn);
        LinuxNative.tl_gtk_widget_set_visible(statusBanner, 0);
        LinuxNative.tl_gtk_box_append(RootWidget, statusBanner);

        // Lazy activation card ("Open terminal" button until selected/visible)
        lazyCard = GtkUi.Box(vertical: true, spacing: 10, cssClass: "tl-canvas");
        LinuxNative.tl_gtk_widget_set_expand(lazyCard, 1, 1);
        LinuxNative.tl_gtk_widget_set_align(lazyCard, 3, 3);
        var innerCard = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-card");
        LinuxNative.tl_gtk_widget_set_margins(innerCard, 16, 16, 16, 16);
        LinuxNative.tl_gtk_box_append(innerCard, GtkUi.Label("Saved terminal", cssClass: "tl-bold", xalign: 0.5f));
        lazyDirLabel = GtkUi.Label(CurrentDirectory, cssClass: "tl-muted tl-mono tl-small", xalign: 0.5f, ellipsize: true);
        LinuxNative.tl_gtk_box_append(innerCard, lazyDirLabel);
        var openBtn = GtkUi.Button("Open terminal", () => Activate(focus: true), cssClass: "tl-btn-primary");
        LinuxNative.tl_gtk_widget_set_align(openBtn, 3, 3);
        LinuxNative.tl_gtk_box_append(innerCard, openBtn);
        LinuxNative.tl_gtk_box_append(lazyCard, innerCard);
        LinuxNative.tl_gtk_box_append(RootWidget, lazyCard);

        canvas = new LinuxTerminalCanvas(
            engine,
            host.PaletteProvider,
            () => host.PreferencesProvider().FontSize,
            SendBytesToPty,
            GtkUi.OpenExternally,
            ShowContextMenu,
            () => this.onFocused(this));
        canvas.GridResized += OnCanvasResized;
        LinuxNative.tl_gtk_widget_set_visible(canvas.Widget, 0);
        LinuxNative.tl_gtk_box_append(RootWidget, canvas.Widget);

        host.ReconnectMonitor.WakeOrNetworkChanged += OnWakeOrNetworkChanged;
    }

    public void Activate(bool focus = false)
    {
        if (disposed) return;
        if (!activated)
        {
            activated = true;
            LinuxNative.tl_gtk_widget_set_visible(lazyCard, 0);
            LinuxNative.tl_gtk_widget_set_visible(canvas.Widget, 1);
            StartInspectTimer();
            _ = LaunchProcessAsync(skipResume: false);
        }
        if (focus)
            canvas.Focus();
    }

    public void Focus()
    {
        if (!activated)
            Activate(focus: true);
        else
            canvas.Focus();
    }

    public void SyncTheme() => canvas.SyncTheme();

    public string ReadText(int lines) => engine.Text(Math.Clamp(lines, 1, 500));

    public bool SendInput(string text)
    {
        if (!IsRunning || string.IsNullOrEmpty(text))
            return false;
        SendBytesToPty(Encoding.UTF8.GetBytes(text));
        return true;
    }

    public async Task<string> QueryLiveSplitDirectoryAsync()
    {
        if (sessionLocation.Kind == HostKind.Ssh)
        {
            var remoteDir = await SshSessions.TryGetPaneDirectory(sessionLocation, host.ConnectionsProvider(), model.Id);
            if (!string.IsNullOrWhiteSpace(remoteDir))
                return remoteDir;
            return CurrentDirectory;
        }

        if (pty?.TryGetForegroundDirectory() is { Length: > 0 } fgDir)
        {
            liveWorkingDirectory = fgDir;
            model.Directory = fgDir;
            return fgDir;
        }
        return CurrentDirectory;
    }

    public void RestartPane()
    {
        if (disposed) return;
        userDisconnected = true;
        CancelReconnectTimer();
        var old = Interlocked.Exchange(ref pty, null);
        old?.Dispose();
        engine.ResetInputModes();
        canvas.ResetScrollback();
        currentAgentKind = null;
        currentAgentState = AgentProgramState.Idle;
        discoveredTitle = null;
        onMetadataChanged(this);

        if (!activated)
        {
            Activate(focus: true);
            return;
        }

        _ = LaunchProcessAsync(skipResume: true);
        canvas.Focus();
    }

    private void SendBytesToPty(byte[] bytes)
    {
        if (disposed || bytes.Length == 0) return;
        var current = pty;
        if (current is not null)
        {
            current.Send(bytes);
            return;
        }

        // Manual Enter while disconnected triggers immediate reconnect!
        if (activated && !starting && RemoteReconnectPolicy.IsReconnectKeyInput(bytes))
        {
            CancelReconnectTimer();
            _ = LaunchProcessAsync(skipResume: false);
        }
    }

    private void OnCanvasResized(int cols, int rows, int pixelW, int pixelH)
    {
        if (disposed) return;
        engine.Resize(cols, rows);
        pty?.Resize((short)cols, (short)rows, (short)pixelW, (short)pixelH);
        canvas.QueueRedraw();
    }

    private async Task LaunchProcessAsync(bool skipResume)
    {
        if (disposed || starting || pty is not null)
            return;

        starting = true;
        userDisconnected = false;
        sawAgentInRun = false;
        recentOutputTail.Clear();
        LinuxNative.tl_gtk_widget_set_visible(statusBanner, 0);
        onMetadataChanged(this);

        try
        {
            var connections = host.ConnectionsProvider();
            var prefs = host.PreferencesProvider();
            var startDir = CurrentDirectory;
            var targetLoc = sessionLocation with { Directory = startDir };

            ConsoleCommand command;
            if (targetLoc.Kind == HostKind.Ssh)
            {
                var conn = targetLoc.Connection(connections);
                ShowBanner($"Connecting to {conn.Name} ({conn.Host})…");
                await SshSessions.Prepare(conn);
                command = targetLoc.Shell(connections, model.Id);
            }
            else
            {
                var expandedDir = AppChannel.ExpandHome(startDir);
                if (!Directory.Exists(expandedDir))
                    expandedDir = ExecutionLocation.Home.Directory;

                var env = new Dictionary<string, string?>(StringComparer.Ordinal)
                {
                    ["MIMPLI_PANE_ID"] = model.Id.ToString("D"),
                    ["MIMPLI_CONTROL_EXE"] = ControlServer.ResolveControlExecutable(),
                    ["MIMPLI_CONTROL_CONFIG"] = host.ControlConfigPath
                };

                var linuxRunScript = LocateLinuxRunScript();
                if (linuxRunScript is not null)
                    env["MIMPLI_SHELL_ROOT"] = Path.GetDirectoryName(linuxRunScript)!;

                if (prefs.AgentBrowser)
                {
                    browserToken ??= Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(32));
                    host.RegisterBrowserToken(model.Id, browserToken);
                    var prepared = BrowserAgentLaunch.PreparePane(
                        host.ProfileDirectory,
                        model.Id,
                        ControlServer.ResolveControlExecutable(),
                        host.ControlConfigPath,
                        browserToken,
                        forWsl: false);
                    env["MIMPLI_BROWSER_TOKEN"] = browserToken;
                    env["MIMPLI_AGY_BROWSER_DIR"] = prepared.ShellAgyWorkspaceDir;
                    env["MIMPLI_PI_BROWSER_EXT"] = prepared.ShellPiExtensionPath;
                }
                else
                {
                    host.RegisterBrowserToken(model.Id, null);
                }

                if (!skipResume && model.EffectiveConversation is { } savedConv)
                {
                    var canResume = await AgentProcessIdentity.CanResumeAsync(
                        targetLoc with { Directory = expandedDir },
                        savedConv,
                        connections);
                    if (canResume)
                    {
                        env["MIMPLI_RESUME_AGENT"] = savedConv.Agent;
                        env["MIMPLI_RESUME_ID"] = savedConv.Id;
                    }
                    else
                    {
                        model.EffectiveConversation = null;
                    }
                }

                command = linuxRunScript is not null
                    ? new ConsoleCommand("/bin/sh", [linuxRunScript], expandedDir, env)
                    : new ConsoleCommand(ExecutionLocation.ResolvePosixUserShell(), ["-l"], expandedDir, env);
            }

            if (disposed) return;

            var cols = (short)Math.Clamp(canvas.Columns, 8, 512);
            var rows = (short)Math.Clamp(canvas.Rows, 2, 512);
            var pw = (short)Math.Clamp(cols * canvas.CellPixelWidth, 0, short.MaxValue);
            var ph = (short)Math.Clamp(rows * canvas.CellPixelHeight, 0, short.MaxValue);

            GtkUi.Dispatch(() =>
            {
                if (disposed) return;
                try
                {
                    engine.Resize(cols, rows);
                    pty = PosixPtyProcess.Start(
                        command,
                        cols,
                        rows,
                        pw,
                        ph,
                        OnPtyOutputFromThread,
                        OnPtyExitFromThread);
                    LinuxNative.tl_gtk_widget_set_visible(statusBanner, 0);
                    canvas.SyncTheme();
                }
                catch (Exception ex)
                {
                    ShowBanner($"Terminal launch failed: {ex.Message}");
                }
                finally
                {
                    starting = false;
                    onMetadataChanged(this);
                }
            });
        }
        catch (Exception ex)
        {
            GtkUi.Dispatch(() =>
            {
                starting = false;
                if (disposed) return;
                if (sessionLocation.Kind == HostKind.Ssh &&
                    RemoteReconnectPolicy.ShouldAutoReconnect(255, ex.Message, userDisconnected))
                {
                    ScheduleSshReconnect(255, ex.Message);
                }
                else
                {
                    ShowBanner(ex.Message);
                }
                onMetadataChanged(this);
            });
        }
    }

    private static string? LocateLinuxRunScript()
    {
        var bundled = Path.Combine(AppContext.BaseDirectory, "Shell", "linux-run.sh");
        if (File.Exists(bundled))
            return bundled;

        var dir = AppContext.BaseDirectory;
        for (var i = 0; i < 8 && dir is not null; i++, dir = Path.GetDirectoryName(dir))
        {
            var repo = Path.Combine(dir, "scripts", "linux-shell", "linux-run.sh");
            if (File.Exists(repo))
                return repo;
        }
        return null;
    }

    private void OnPtyOutputFromThread(ReadOnlyMemory<byte> data)
    {
        if (disposed || data.IsEmpty) return;
        outputChunks.Enqueue(data.ToArray());
        if (Interlocked.Exchange(ref pumpScheduled, 1) == 0)
            GtkUi.Dispatch(DrainPtyOutputOnUiThread);
    }

    private void DrainPtyOutputOnUiThread()
    {
        Interlocked.Exchange(ref pumpScheduled, 0);
        if (disposed) return;

        var fedAny = false;
        while (outputChunks.TryDequeue(out var chunk))
        {
            fedAny = true;
            var reply = engine.Feed(chunk);
            if (reply is { Length: > 0 })
                pty?.Send(reply);

            AppendRecentTail(chunk);
        }

        if (!fedAny) return;

        // Drain OSC 52 clipboard copies
        while (engine.PopClipboard() is { } clip)
            LinuxNative.tl_gtk_clipboard_set_text(clip);

        // Drain OSC 7503 Chatable open requests (from `cta`)
        while (engine.PopChatable() is { } oscRaw)
        {
            if (ChatableOscPayload.Parse(oscRaw) is { } payload)
                onOpenChatable?.Invoke(this, payload);
        }

        SyncMetadataFromEngine();

        // DEC 2026 Synchronized Output batching (defer redraw up to 150ms while mode 2026 is active)
        var modes = engine.State().Modes;
        if (modes.HasFlag(TerminalModes.SynchronizedOutput))
        {
            if (syncFlushTimerId == 0)
            {
                syncFlushTimerId = GtkUi.StartTimer(150, () =>
                {
                    syncFlushTimerId = 0;
                    if (!disposed)
                        canvas.QueueRedraw();
                    return false;
                });
            }
        }
        else
        {
            GtkUi.StopTimer(ref syncFlushTimerId);
            canvas.QueueRedraw();
        }

        if (!outputChunks.IsEmpty && Interlocked.Exchange(ref pumpScheduled, 1) == 0)
            GtkUi.Dispatch(DrainPtyOutputOnUiThread);
    }

    private void AppendRecentTail(byte[] chunk)
    {
        if (sessionLocation.Kind != HostKind.Ssh) return;
        var text = Encoding.UTF8.GetString(chunk);
        if (text.Contains("Mimpli remote ready", StringComparison.Ordinal))
            reconnectAttempt = 0;

        recentOutputTail.Append(text);
        if (recentOutputTail.Length > 2048)
            recentOutputTail.Remove(0, recentOutputTail.Length - 1024);
    }

    private void OnPtyExitFromThread(TerminalExitInfo info)
    {
        GtkUi.Dispatch(() =>
        {
            if (disposed) return;
            pty = null;
            currentAgentKind = null;
            currentAgentState = AgentProgramState.Idle;
            GtkUi.StopTimer(ref syncFlushTimerId);

            if (sessionLocation.Kind == HostKind.Ssh)
            {
                var tail = recentOutputTail.ToString();
                if (RemoteReconnectPolicy.ShouldAutoReconnect(info.ExitCode, tail, userDisconnected))
                {
                    ScheduleSshReconnect(info.ExitCode, tail);
                    onMetadataChanged(this);
                    return;
                }
            }

            var notice = Encoding.UTF8.GetBytes($"\r\n\u001b[90m[Process exited with code {info.ExitCode}. Press Enter to restart.]\u001b[0m\r\n");
            _ = engine.Feed(notice);
            canvas.QueueRedraw();
            onMetadataChanged(this);
        });
    }

    private void ScheduleSshReconnect(int exitCode, string? diagnostic)
    {
        CancelReconnectTimer();
        var delaySec = RemoteReconnectPolicy.DelaySeconds(reconnectAttempt++);
        var detail = string.IsNullOrWhiteSpace(diagnostic) ? "" : $" ({FirstLine(diagnostic)})";
        ShowBanner($"SSH disconnected (code {exitCode}){detail}. Reconnecting in {delaySec}s… (Press Enter to reconnect now)");
        reconnectTimerId = GtkUi.StartTimer((uint)(delaySec * 1000), () =>
        {
            reconnectTimerId = 0;
            if (!disposed && !userDisconnected && pty is null && !starting)
                _ = LaunchProcessAsync(skipResume: false);
            return false;
        });
    }

    private static string FirstLine(string text)
    {
        var line = text.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries).LastOrDefault()?.Trim() ?? "";
        return line.Length > 80 ? line[..77] + "…" : line;
    }

    private void CancelReconnectTimer() => GtkUi.StopTimer(ref reconnectTimerId);

    private void OnWakeOrNetworkChanged(bool wokeFromSleep)
    {
        if (disposed || sessionLocation.Kind != HostKind.Ssh || !activated || userDisconnected)
            return;

        GtkUi.Dispatch(() =>
        {
            if (disposed) return;
            if (wokeFromSleep && pty is { } runningPty)
            {
                // Recycle potentially half-open SSH socket immediately after system sleep/wake
                pty = null;
                runningPty.Dispose();
            }
            if (pty is null && !starting)
            {
                reconnectAttempt = 0;
                CancelReconnectTimer();
                _ = LaunchProcessAsync(skipResume: false);
            }
        });
    }

    private void ShowBanner(string message)
    {
        LinuxNative.tl_gtk_label_set_text(statusBannerLabel, message);
        LinuxNative.tl_gtk_widget_set_visible(statusBanner, 1);
    }

    private void SyncMetadataFromEngine()
    {
        var changed = false;
        var title = engine.Metadata(0);
        var app = engine.Metadata(1);
        var stateRaw = engine.Metadata(2);
        var osc7Dir = NormalizeOsc7Directory(engine.Metadata(3));
        var ttyDev = engine.Metadata(4);

        if (!string.IsNullOrEmpty(ttyDev) && ttyDev != lastTtyDevice)
            lastTtyDevice = ttyDev;

        if (!string.IsNullOrEmpty(osc7Dir) && osc7Dir != liveWorkingDirectory)
        {
            liveWorkingDirectory = osc7Dir;
            if (sessionLocation.Kind == HostKind.Local)
                model.Directory = osc7Dir;
            LinuxNative.tl_gtk_label_set_text(lazyDirLabel, osc7Dir);
            changed = true;
        }

        if (title != lastTitle || app != lastProgramApp || stateRaw != lastProgramState)
        {
            lastTitle = title;
            lastProgramApp = app;
            lastProgramState = stateRaw;
            if (UpdateLiveAgentFromMetadata(title, app, stateRaw))
                changed = true;
        }

        if (changed)
            onMetadataChanged(this);
    }

    private bool UpdateLiveAgentFromMetadata(string title, string app, string stateRaw)
    {
        SessionAgentKind? nextKind = SessionAgentKindExtensions.ParseOrNull(app);
        if (nextKind is null)
        {
            var projNames = CodexTerminalTitle.ProjectNames(CurrentDirectory);
            if (CodexTerminalTitle.Parse(title, projNames) is not null ||
                title.StartsWith("codex | ", StringComparison.OrdinalIgnoreCase))
            {
                nextKind = SessionAgentKind.Codex;
            }
            else if (AgentProcessIdentity.CleanClaudeTitle(title, reportedStatus: false) is not null)
            {
                nextKind = SessionAgentKind.Claude;
            }
        }

        var nextState = nextKind.HasValue
            ? (string.IsNullOrEmpty(stateRaw) ? AgentProgramState.Working : AgentProgramStateExtensions.Parse(stateRaw))
            : AgentProgramState.Idle;

        var changed = nextKind != currentAgentKind || nextState != currentAgentState;
        if (nextKind != currentAgentKind || (nextKind.HasValue && nextState != currentAgentState))
            activitySince = DateTimeOffset.UtcNow;

        currentAgentKind = nextKind;
        currentAgentState = nextState;

        if (nextKind.HasValue)
        {
            sawAgentInRun = true;
            TriggerAgentIdentityDiscovery(force: changed);
        }
        else
        {
            discoveredTitle = null;
        }

        return changed;
    }

    private void StartInspectTimer()
    {
        if (inspectTimerId != 0) return;
        inspectTimerId = GtkUi.StartTimer(1800, () =>
        {
            if (disposed) return false;
            InspectForegroundProcess();
            return true;
        });
    }

    private void InspectForegroundProcess()
    {
        if (pty is not { } activePty || disposed)
            return;

        var changed = false;

        if (sessionLocation.Kind == HostKind.Local)
        {
            if (activePty.TryGetForegroundDirectory() is { Length: > 0 } fgDir &&
                !string.Equals(fgDir, liveWorkingDirectory, StringComparison.Ordinal))
            {
                liveWorkingDirectory = fgDir;
                model.Directory = fgDir;
                changed = true;
            }

            if (activePty.IsForegroundShell())
            {
                if (currentAgentKind.HasValue)
                {
                    currentAgentKind = null;
                    currentAgentState = AgentProgramState.Idle;
                    discoveredTitle = null;
                    changed = true;
                }
                if (sawAgentInRun && model.EffectiveConversation is not null)
                {
                    // User exited the agent cleanly back to the interactive shell
                    model.EffectiveConversation = null;
                    sawAgentInRun = false;
                    changed = true;
                }
            }
            else
            {
                // Fast foreground open-file probe even if the agent hasn't emitted OSC 7501 yet (e.g. AGY/Codex)
                if (currentAgentKind is null)
                {
                    var openFiles = activePty.GetForegroundOpenFiles();
                    if (AgentProcessIdentity.CodexThreadFromOpenFiles(openFiles) is { } codexId)
                    {
                        currentAgentKind = SessionAgentKind.Codex;
                        currentAgentState = AgentProgramState.Working;
                        activitySince = DateTimeOffset.UtcNow;
                        sawAgentInRun = true;
                        model.EffectiveConversation = new SavedAgentConversation("codex", codexId.ToString("D").ToLowerInvariant());
                        changed = true;
                    }
                    else if (AgentProcessIdentity.AgyConversationFromOpenFiles(openFiles) is { } agyId)
                    {
                        currentAgentKind = SessionAgentKind.Agy;
                        currentAgentState = AgentProgramState.Working;
                        activitySince = DateTimeOffset.UtcNow;
                        sawAgentInRun = true;
                        model.EffectiveConversation = new SavedAgentConversation("agy", agyId.ToString("D").ToLowerInvariant());
                        changed = true;
                    }
                }

                if (currentAgentKind.HasValue)
                    TriggerAgentIdentityDiscovery(force: false);
            }
        }
        else if (sessionLocation.Kind == HostKind.Ssh && currentAgentKind.HasValue)
        {
            TriggerAgentIdentityDiscovery(force: false);
        }

        if (changed)
            onMetadataChanged(this);
    }

    private void TriggerAgentIdentityDiscovery(bool force)
    {
        if (currentAgentKind is not { } kind || pty is not { } activePty)
            return;

        var now = DateTimeOffset.UtcNow;
        if (!force && (now - lastDiscoveryUtc) < TimeSpan.FromSeconds(3.5))
            return;
        if (Interlocked.Exchange(ref discoveryInFlight, 1) != 0)
            return;

        lastDiscoveryUtc = now;
        var loc = sessionLocation with { Directory = CurrentDirectory };
        var connections = host.ConnectionsProvider();
        var titleSnap = lastTitle;
        var shellPid = sessionLocation.Kind == HostKind.Local ? activePty.ProcessId : (int?)null;
        var fgPids = sessionLocation.Kind == HostKind.Local ? activePty.GetForegroundPids() : [];
        var openFiles = sessionLocation.Kind == HostKind.Local ? activePty.GetForegroundOpenFiles() : [];
        var ttySnap = string.IsNullOrEmpty(lastTtyDevice) ? null : lastTtyDevice;
        var knownId = model.EffectiveConversation?.Agent == kind.ToSlug() ? model.EffectiveConversation.Id : null;

        // Fast direct open-file ID hint on Linux
        if (knownId is null && openFiles.Count > 0)
        {
            if (kind == SessionAgentKind.Codex && AgentProcessIdentity.CodexThreadFromOpenFiles(openFiles) is { } cId)
                knownId = cId.ToString("D").ToLowerInvariant();
            else if (kind == SessionAgentKind.Agy && AgentProcessIdentity.AgyConversationFromOpenFiles(openFiles) is { } aId)
                knownId = aId.ToString("D").ToLowerInvariant();
        }
        var effectivePid = fgPids.Count > 0 ? fgPids[0] : shellPid;

        _ = Task.Run(async () =>
        {
            try
            {
                var identity = await AgentProcessIdentity.DiscoverAsync(
                    loc,
                    connections,
                    kind,
                    terminalTitle: titleSnap,
                    shellPid: effectivePid,
                    ttyDevice: ttySnap,
                    paneId: model.Id,
                    knownConversationId: knownId);

                GtkUi.Dispatch(() =>
                {
                    if (disposed || currentAgentKind != kind) return;
                    var changed = false;

                    if (!string.IsNullOrWhiteSpace(identity.ConversationId) && identity.VerifiedOnDisk)
                    {
                        var nextSaved = new SavedAgentConversation(kind.ToSlug(), identity.ConversationId);
                        if (model.EffectiveConversation != nextSaved)
                        {
                            model.EffectiveConversation = nextSaved;
                            changed = true;
                        }
                    }

                    if (!string.IsNullOrWhiteSpace(identity.ConversationTitle) &&
                        !string.Equals(discoveredTitle, identity.ConversationTitle, StringComparison.Ordinal))
                    {
                        discoveredTitle = identity.ConversationTitle;
                        changed = true;
                    }

                    if (changed)
                        onMetadataChanged(this);
                });
            }
            catch
            {
                // Ignore transient discovery errors.
            }
            finally
            {
                Interlocked.Exchange(ref discoveryInFlight, 0);
            }
        });
    }

    private static string? NormalizeOsc7Directory(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var trimmed = raw.Trim();
        if (trimmed.StartsWith("file://", StringComparison.OrdinalIgnoreCase))
        {
            var rest = trimmed["file://".Length..];
            var slash = rest.IndexOf('/');
            if (slash < 0) return null;
            return Uri.UnescapeDataString(rest[slash..]);
        }
        return trimmed.StartsWith('/') || trimmed.StartsWith('~') ? trimmed : null;
    }

    private static string? CleanFallbackTitle(string? title)
    {
        if (string.IsNullOrWhiteSpace(title)) return null;
        var cleaned = AgentProcessIdentity.FormatTitle(title);
        if (cleaned is null or "Termiable" or "Termiable Dev" or "Mimpli")
            return null;
        return cleaned;
    }

    private static string? FirstNonEmpty(params string?[] values) =>
        values.FirstOrDefault(v => !string.IsNullOrWhiteSpace(v));

    private void ShowContextMenu(double x, double y)
    {
        var isLocal = sessionLocation.Kind == HostKind.Local;
        var dir = CurrentDirectory;
        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            ("Copy", canvas.CopySelection, true),
            ("Paste", canvas.PasteClipboard, IsRunning),
            ("---", null, false),
            ("Split Right", () => onSplitRequested?.Invoke(this, false), onSplitRequested is not null),
            ("Split Down", () => onSplitRequested?.Invoke(this, true), onSplitRequested is not null),
            ("Restart Pane", RestartPane, true),
            ("Close Pane", () => onCloseRequested?.Invoke(this), canClosePane && onCloseRequested is not null),
            ("---", null, false),
            ("Open in File Manager", () => GtkUi.OpenInFileManager(dir), isLocal),
            ("Create Project from Folder", () => host.OnCreateProjectFromFolder(dir), true)
        };
        GtkUi.ShowMenu(canvas.Widget, items, x, y);
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        userDisconnected = true;
        host.ReconnectMonitor.WakeOrNetworkChanged -= OnWakeOrNetworkChanged;
        GtkUi.StopTimer(ref syncFlushTimerId);
        GtkUi.StopTimer(ref inspectTimerId);
        GtkUi.StopTimer(ref reconnectTimerId);

        host.RegisterBrowserToken(model.Id, null);
        BrowserAgentLaunch.CleanupPane(host.ProfileDirectory, model.Id);
        host.OnPaneClosed(model.Id);

        var active = Interlocked.Exchange(ref pty, null);
        active?.Dispose();
        canvas.Dispose();
        engine.Dispose();
    }
}
