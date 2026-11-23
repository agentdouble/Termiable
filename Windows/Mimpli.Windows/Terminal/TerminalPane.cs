using System.ComponentModel;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using Mimpli.Windows.Workspace;

namespace Mimpli.Windows.Terminal;

internal sealed class TerminalPane : IDisposable
{
    private readonly PaneState model;
    private readonly SessionState session;
    private readonly WorkspaceState workspace;
    private TerminalCanvas? canvas;
    private ConsoleProcess? process;
    private int generation;
    private bool disposed;
    private bool starting;
    private DateTime startedAt;
    private string previousTitle = "";
    private string previousDirectory = "";
    private string? pendingMetadata;
    private DateTime metadataAt;
    private readonly ContentControl content = new();
    private readonly TextBlock status = new() { Margin = new Thickness(8, 4, 8, 4), TextWrapping = TextWrapping.Wrap };

    internal DockPanel View { get; } = new() { LastChildFill = true };
    internal Action? Changed { get; set; }
    internal Action? Focused { get; set; }
    internal Action<string>? Link { get; set; }
    internal Func<ExecutionLocation, ConsoleCommand, ConsoleCommand>? ConfigureLaunch { get; set; }
    internal string Agent { get; private set; } = "";
    internal string AgentState { get; private set; } = "";
    internal string Title { get; private set; } = "";
    internal bool Running => process is not null;
    internal string Device => canvas?.Engine.Metadata(4) ?? "";
    internal string Text(int lines) => canvas?.Engine.Text(lines) ?? "";

    internal TerminalPane(PaneState model, SessionState session, WorkspaceState workspace)
    {
        this.model = model;
        this.session = session;
        this.workspace = workspace;
        DockPanel.SetDock(status, Dock.Bottom);
        View.Children.Add(status);
        View.Children.Add(content);
        status.Visibility = Visibility.Collapsed;
        ShowOpen();
    }

    private void ShowOpen()
    {
        var open = new Button { Content = "Open terminal", HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center };
        open.Click += (_, _) => Activate();
        content.Content = open;
    }

    internal void Activate()
    {
        if (disposed) return;
        if (process is null && !starting) Start();
        else canvas?.Focus();
    }

    internal async void Start()
    {
        if (disposed || starting || process is not null) return;
        starting = true;
        var request = ++generation;
        var restored = session.Location with { Directory = model.Directory ?? session.Location.Directory };
        try
        {
            Report("");
            if (restored.Kind == HostKind.Ssh)
                await SshSessions.Prepare(restored.Connection(workspace.Connections));
            if (disposed || request != generation) return;
            canvas?.Engine.Dispose();
            previousTitle = "";
            previousDirectory = "";
            var engine = new TerminalEngine(80, 24, workspace.Preferences.History);
            var surface = new TerminalCanvas(engine);
            canvas = surface;
            surface.SetAppearance(Palette(), workspace.Preferences.FontSize);
            surface.Input += Send;
            surface.GridResized += Resize;
            surface.OpenLink += address => Link?.Invoke(address);
            surface.Activated += () => Focused?.Invoke();
            content.Content = surface;
            var size = engine.State();
            var command = restored.Shell(workspace.Connections, model.Id, model.CodexThread);
            process = ConsoleProcess.Start(ConfigureLaunch?.Invoke(restored, command) ?? command,
                size.Columns, size.Rows, bytes =>
                {
                    View.Dispatcher.Invoke(() => Receive(request, bytes), DispatcherPriority.Background);
                }, failure =>
                {
                    _ = View.Dispatcher.InvokeAsync(() => Exited(request, failure), DispatcherPriority.Background);
                });
            startedAt = DateTime.UtcNow;
            surface.Focus();
            Changed?.Invoke();
        }
        catch (Exception error) when (error is InvalidOperationException or IOException or Win32Exception or
                                           DllNotFoundException or System.Runtime.InteropServices.ExternalException or TimeoutException)
        {
            Report(error.Message);
            ShowOpen();
        }
        finally
        {
            if (request == generation) starting = false;
        }
    }

    private void Receive(int request, ReadOnlyMemory<byte> bytes)
    {
        if (disposed || request != generation || canvas is not { } surface) return;
        var reply = surface.Engine.Feed(bytes.Span);
        if (reply is not null) process?.Send(reply);
        surface.Refresh();
        var engine = surface.Engine;
        var title = engine.Metadata(0);
        var agent = engine.Metadata(1);
        agent = agent switch { "claude-code" => "claude", "antigravity" => "AGY", _ => agent };
        var state = engine.Metadata(2);
        var working = engine.Metadata(3);
        var moved = working != previousDirectory && Uri.TryCreate(working, UriKind.Absolute, out var directory) && directory.IsFile;
        previousDirectory = working;
        if (moved && Uri.TryCreate(working, UriKind.Absolute, out var reported))
        {
            var path = session.Location.Kind == HostKind.Windows ? reported.LocalPath : Uri.UnescapeDataString(reported.AbsolutePath);
            if (!path.Any(char.IsControl) &&
                (session.Location.Kind == HostKind.Windows ? Path.IsPathFullyQualified(path) : path.StartsWith('/')))
                model.Directory = path;
        }
        var identity = (agent == "codex" || agent.Length == 0) && title.StartsWith("codex | ", StringComparison.Ordinal)
            ? title[8..].Trim() : null;
        if (identity is not null && agent.Length == 0) agent = "codex";
        if (!moved && title == previousTitle && agent == Agent && state == AgentState) return;
        previousTitle = title;
        Agent = agent;
        AgentState = state;
        if (identity is { } value)
        {
            if (Guid.TryParse(value, out var thread))
            {
                model.CodexThread = thread;
                _ = ResolveThread(request, value, prefix: false);
            }
            else if (Regex.IsMatch(value, "^[0-9a-fA-F-]{24,35}\\.\\.\\.$"))
            {
                _ = ResolveThread(request, value[..^3], prefix: true);
            }
            else Title = value;
        }
        else if (agent == "codex" || agent == "claude") Title = title;
        else
        {
            model.CodexThread = null;
            Title = "";
        }
        Changed?.Invoke();
    }

    private async Task ResolveThread(int request, string id, bool prefix)
    {
        if (pendingMetadata == id || pendingMetadata is null && metadataAt > DateTime.UtcNow.AddSeconds(-3)) return;
        pendingMetadata = id;
        var target = session.Location with { Directory = model.Directory ?? session.Location.Directory };
        try
        {
            var matches = await CodexMetadata.Query(target, workspace.Connections, id, prefix);
            if (matches.Length > 1) return;
            var identity = matches.FirstOrDefault();
            var thread = identity?.Id;
            if (prefix && thread is null) thread = await CodexThreads.Resolve(target, workspace.Connections, id);
            if (disposed || request != generation || previousTitle != $"codex | {id}{(prefix ? "..." : "")}") return;
            if (thread.HasValue) model.CodexThread = thread;
            Title = CodexMetadata.Format(identity?.Title) ?? "";
            Changed?.Invoke();
        }
        finally
        {
            if (pendingMetadata == id) pendingMetadata = null;
            metadataAt = DateTime.UtcNow;
        }
    }

    private void Exited(int request, Exception? error)
    {
        if (request != generation || disposed) return;
        process = null;
        starting = false;
        model.CodexThread = null;
        Agent = AgentState = Title = "";
        Report(error?.Message ?? "Terminal closed.");
        ShowOpen();
        Changed?.Invoke();
        if (error is null && session.Location.Kind != HostKind.Ssh && View.IsVisible &&
            DateTime.UtcNow - startedAt > TimeSpan.FromSeconds(2))
        {
            _ = View.Dispatcher.InvokeAsync(() =>
            {
                if (View.IsVisible && request == generation && !disposed) Activate();
            }, DispatcherPriority.Background);
        }
    }

    internal void Send(string text)
    {
        if (process is null) return;
        if (!TrySend(text)) Report("The terminal input buffer is full.");
    }

    internal bool TrySend(string text) => process?.Send(Encoding.UTF8.GetBytes(text)) == true;

    internal void Copy() => canvas?.CopySelection();
    internal void Paste() => canvas?.Paste();
    internal void Appearance() => canvas?.SetAppearance(Palette(), workspace.Preferences.FontSize);

    private TerminalPalette Palette() => TerminalPalette.Create(workspace.Preferences.TerminalTheme,
        workspace.Preferences.Dark, workspace.Preferences.CustomColors);

    private void Resize(int columns, int rows)
    {
        try { process?.Resize(columns, rows); }
        catch (System.Runtime.InteropServices.ExternalException error) { Report(error.Message); }
    }

    private void Report(string message)
    {
        status.Text = message;
        status.Visibility = message.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    internal void Stop(bool preserveConversation = false)
    {
        generation++;
        starting = false;
        process?.Dispose();
        process = null;
        if (!preserveConversation) model.CodexThread = null;
        Agent = AgentState = Title = "";
        canvas?.Engine.Dispose();
        canvas = null;
        Report("");
        ShowOpen();
        Changed?.Invoke();
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        Stop(preserveConversation: true);
    }
}
