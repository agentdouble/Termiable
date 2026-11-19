using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using Mimpli.Windows.Terminal;
using Mimpli.Windows.Workspace;

if (Environment.GetEnvironmentVariable("MIMPLI_TERMINAL_LIBRARY") is { Length: > 0 } library)
    NativeLibrary.SetDllImportResolver(Assembly.GetExecutingAssembly(), (name, _, _) =>
         name == "MimpliTerminalNative" ? NativeLibrary.Load(library) : 0);

TestEngine();
TestWorkspace();
if (OperatingSystem.IsWindows())
{
    await TestConsole(new ConsoleCommand(Path.Combine(Environment.SystemDirectory, "cmd.exe"), ["/d", "/q", "/k"]),
        "echo PTY_N^ATIVE_OK\r", "PTY_NATIVE_OK");
    Console.WriteLine("ConPTY command and resize passed");
}
if (args is ["--wsl", var distro])
{
    Check(OperatingSystem.IsWindows(), "WSL requires Windows.");
    var list = CommandRunner.Decode(await CommandRunner.Run(new(ExecutionLocation.WslExe, ["--list", "--verbose"])));
    Check(list.Split('\n').Any(line => line.Trim().TrimStart('*').Trim().StartsWith(distro + " ", StringComparison.Ordinal) &&
        line.TrimEnd().EndsWith(" 2", StringComparison.Ordinal)), "The selected distribution must be WSL 2.");
    var target = new ExecutionLocation(HostKind.Wsl, "~", distro);
    var location = await ProjectDirectories.Validate(target, []);
    await TestConsole(location.Shell([], Guid.NewGuid(), null),
        "stty size; printf '%s_%s\\n' PTY_WSL OK\r", "PTY_WSL_OK", "31 92");
    Console.WriteLine($"WSL 2 shell and Linux resize passed on {distro}");
}
Console.WriteLine("Mimpli smoke checks passed");
return;

static void TestEngine()
{
    using var engine = new TerminalEngine(16, 4, 6);
    var initial = engine.State();
    Check(initial.Rows == 4 && initial.Columns == 16 && initial.LastDamage == 3, "Invalid initial geometry.");
    Feed("\u001b[1;2;38;2;20;30;40m");
    Feed("é界");
    var row = engine.Row(0, 0, 16);
    Check(row[0].Text == "é" && row[0].Flags.HasFlag(CellFlags.Dim) &&
        row[0].Foreground == 0x01141e28 && row[1].Width == 2 && row[2].Width == 0, "Styled Unicode cells changed.");
    Feed("\u001b]8;;https://example.com\aX\u001b]8;;\a");
    Check(engine.Link(0, 3, 0) == "https://example.com", "OSC 8 link lost.");
    Feed("\u001b]0;Mimpli\a\u001b[?2004h");
    Check(engine.Metadata(0) == "Mimpli" && engine.State().Modes.HasFlag(TerminalModes.BracketedPaste), "Modes lost.");
    Check(Feed("\u001b[6n") is { Length: > 0 }, "VT reply missing.");
    Feed("\u001b[?1049hAlternate");
    Check(engine.State().Modes.HasFlag(TerminalModes.AlternateScreen), "Alternate screen unavailable.");
    Feed("\u001b[?1049l");
    Check(engine.Text(4).Contains("é界X", StringComparison.Ordinal), "Main screen was not restored.");
    engine.Resize(20, 5);
    Check(engine.State().Columns == 20, "Engine resize failed.");
    Console.WriteLine("Shared Swift engine ABI passed");

    byte[]? Feed(string text) => engine.Feed(Encoding.UTF8.GetBytes(text));
}

static void TestWorkspace()
{
    var path = Path.Combine(Path.GetTempPath(), "mimpli-smoke-" + Guid.NewGuid().ToString("N"));
    try
    {
        var state = new WorkspaceState();
        var session = new SessionState { Location = new(HostKind.Wsl, "/home/test/file's name", "Ubuntu test") };
        var tab = session.ActiveTab;
        var first = tab.ActivePane;
        first.CodexThread = Guid.NewGuid();
        var second = new PaneState { Directory = "/home/test/another" };
        Check(tab.Root.Divide(first.Id, true, second), "Could not split the first pane.");
        tab.Root.Split!.Fraction = .37;
        tab.SelectedPane = second.Id;
        state.Sessions.Add(session);
        state.SelectedSession = session.Id;
        var store = new WorkspaceStore(path);
        store.Save(state);
        var restored = store.Load().Sessions.Single();
        Check(restored.Location == session.Location && restored.ActiveTab.ActivePane.Id == second.Id, "WSL identity or pane selection changed.");
        Check(restored.ActiveTab.Root.Panes().First().CodexThread == first.CodexThread &&
            restored.ActiveTab.Root.Split?.Fraction == .37, "Resume identifier or split proportions changed.");
        Check(restored.ActiveTab.Root.Remove(first.Id) && restored.ActiveTab.Root.Panes().Single().Id == second.Id, "Closing pane changed its sibling.");

        var command = new ConsoleCommand("C:\\a b\\program.exe", ["", "a\"b", "end\\"]);
        Check(command.CommandLine().ToString() == "\"C:\\a b\\program.exe\" \"\" \"a\\\"b\" \"end\\\\\"", "Windows argument quoting changed.");
        Check(Posix.Quote("a'b") == "'a'\\''b'", "POSIX argument quoting changed.");
        Check(CommandRunner.Decode(Encoding.Unicode.GetBytes("Ubuntu\r\n")) == "Ubuntu\r\n", "WSL command output encoding changed.");
    }
    finally
    {
        if (Directory.Exists(path)) Directory.Delete(path, recursive: true);
    }
    Console.WriteLine("Workspace, launch context and quoting passed");
}

static async Task TestConsole(ConsoleCommand command, string line, params string[] expected)
{
    using var engine = new TerminalEngine(80, 24, 20);
    var gate = new object();
    var passed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var exited = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    using var process = ConsoleProcess.Start(command, 80, 24, data =>
    {
        lock (gate)
        {
            engine.Feed(data.Span);
            var output = engine.Text(40);
            if (expected.All(value => output.Contains(value, StringComparison.Ordinal))) passed.TrySetResult();
        }
    }, error =>
    {
        if (error is not null) passed.TrySetException(error);
        exited.TrySetResult();
    });
    try
    {
        lock (gate)
        {
            engine.Resize(92, 31);
            process.Resize(92, 31);
        }
        Check(process.Send(Encoding.UTF8.GetBytes(line)), "Could not enqueue terminal input.");
        await passed.Task.WaitAsync(TimeSpan.FromSeconds(25));
    }
    finally
    {
        process.Dispose();
        await exited.Task.WaitAsync(TimeSpan.FromSeconds(10));
    }
}

static void Check(bool value, string message)
{
    if (!value) throw new InvalidOperationException(message);
}
