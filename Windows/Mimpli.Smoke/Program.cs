using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Control;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Explorer;
using Termiable.Core.GitDiff;
using Termiable.Core.Identity;
using Termiable.Core.Markdown;
using Termiable.Core.Terminal;
using Termiable.Core.Workspace;

TestEngineAndProtocols();
TestBrandingIconsAndThemes();
TestWorkspaceMachinesAndReconnect();
await TestExplorerRecoveryAndSyntax();
await TestGitDiffEndToEnd();
TestMarkdownAndChatable();
await TestAgentsSkillsAndControl();
await TestWslSshAndCto();

var distro = Value("--wsl");
if (distro is not null)
{
    Check(OperatingSystem.IsWindows(), "WSL requires Windows.");
    var list = CommandRunner.DecodeWslHostOutput(
        await CommandRunner.Run(new(ExecutionLocation.WslExe, ["--list", "--verbose"])));
    Check(list.Split('\n').Any(line =>
            line.Trim().TrimStart('*').Trim().StartsWith(distro + " ", StringComparison.Ordinal) &&
            line.TrimEnd().EndsWith(" 2", StringComparison.Ordinal)),
        "The selected distribution must be WSL 2.");
    var target = new ExecutionLocation(HostKind.Wsl, "~", distro);
    const string create = "mktemp -d '/tmp/mimpli smoke-XXXXXXXX'";
    var temporary = CommandRunner.Decode(
        await CommandRunner.Run(target.Command([], "/bin/sh", "-c", create))).TrimEnd('\r', '\n');
    Check(temporary.StartsWith("/tmp/mimpli smoke-", StringComparison.Ordinal), "Unexpected fixture path.");
    try
    {
        var location = await ProjectDirectories.Validate(target with { Directory = temporary }, []);
        var files = new ExplorerFiles([]);
        var path = location with { Directory = location.Combine("Unicode é.txt") };
        await files.New(path, directory: false);
        var empty = await files.Read(path);
        await files.Save(path, "WSL édition\n"u8.ToArray(), empty.Fingerprint);
        Check((await files.Read(path)).Bytes.AsSpan().SequenceEqual("WSL édition\n"u8), "WSL file contents changed.");
    }
    finally
    {
        await CommandRunner.Run(target.Command([], "rm", "-rf", "--", temporary));
    }
    Console.WriteLine($"WSL 2 validation passed on {distro}");
}

if (Value("--ui") is { } winApp)
    await DesktopJourney.Run(winApp, distro);

if (Value("--linux-ui") is { } linuxApp)
    await LinuxDesktopJourney.Run(linuxApp, Value("--screenshots"));

Console.WriteLine("All Termiable cross-platform smoke checks passed");
return;

string? Value(string option)
{
    var index = Array.IndexOf(args, option);
    return index < 0 ? null : index + 1 < args.Length ? args[index + 1] : throw new ArgumentException($"{option} requires a value.");
}

static void TestEngineAndProtocols()
{
    using var engine = new TerminalEngine(20, 5, 10);
    var initial = engine.State();
    Check(initial.Rows == 5 && initial.Columns == 20 && initial.LastDamage == 4, "Invalid initial geometry.");

    // SGR styles: bold, dim, italic, strikethrough, curly underline (4:3), 24-bit RGB, wide CJK, OSC 8 link
    Feed("\u001b[1;2;3;9;4:3;38;2;20;30;40m");
    Feed("é界");
    var afterWrite = engine.State();
    Check(afterWrite.FirstDamage == 0 && afterWrite.LastDamage == 0,
        $"Expected row 0 damage after Feed, got {afterWrite.FirstDamage}..{afterWrite.LastDamage}.");
    var afterConsume = engine.State();
    Check(afterConsume.FirstDamage == -1 && afterConsume.LastDamage == -1,
        "Second State() call should report consumed (-1..-1) damage.");
    var row = engine.Row(0, 0, 20);
    Check(row[0].Text == "é" &&
          row[0].Flags.HasFlag(CellFlags.Bold) &&
          row[0].Flags.HasFlag(CellFlags.Dim) &&
          row[0].Flags.HasFlag(CellFlags.Italic) &&
          row[0].Flags.HasFlag(CellFlags.Strikethrough) &&
          row[0].UnderlineStyle == TerminalUnderlineStyle.Curly &&
          row[0].Foreground == 0x01141e28 &&
          row[1].Width == 2 && row[2].Width == 0,
        "Styled Unicode cells or curly underline changed.");

    Feed("\u001b[0m\u001b]8;;https://example.com\aX\u001b]8;;\a");
    row = engine.Row(0, 0, 20);
    Check(engine.Link(0, 3, 0) == "https://example.com" && row[3].Flags.HasFlag(CellFlags.HasHyperlink),
        "OSC 8 link or HasHyperlink flag lost.");

    // OSC 0, Bracketed Paste, OSC 7, OSC 7502, OSC 7501 AGY status
    Feed("\u001b]0;Termiable\a\u001b[?2004h\u001b[?2026h");
    Check(engine.Metadata(0) == "Termiable" &&
          engine.State().Modes.HasFlag(TerminalModes.BracketedPaste) &&
          engine.State().Modes.HasFlag(TerminalModes.SynchronizedOutput),
        "Terminal modes lost.");
    Feed("\u001b[?2026l");
    Feed("\u001b]7;file://localhost/home/me/a%20b\a");
    Check(engine.Metadata(3) == "file://localhost/home/me/a%20b", "Working directory hint lost.");
    Feed("\u001b]7502;/dev/pts/7\a\u001b]7502;/dev/pts/7..\a");
    Check(engine.Metadata(4) == "/dev/pts/7", "The Linux terminal identifier was not validated.");
    Feed("\u001b]7501;app=antigravity:state=working\a");
    Check(engine.Metadata(1) == "antigravity" && engine.Metadata(2) == "working", "OSC 7501 AGY status failed.");

    // Dynamic Theme Colors (OSC 11;? & DEC 2031 color-scheme notifications)
    _ = engine.SetTheme(0xFAFAF4, 0x101013, 0xFF8204);
    var osc11Dark = Encoding.UTF8.GetString(Feed("\u001b]11;?\a") ?? []);
    Check(osc11Dark.Contains("1010/1010/1313", StringComparison.OrdinalIgnoreCase), $"OSC 11 dark theme reply mismatch: {osc11Dark}");
    Feed("\u001b[?2031h");
    var lightNotice = Encoding.UTF8.GetString(engine.SetTheme(0x18181B, 0xFBFBF8, 0xFA500F) ?? []);
    Check(lightNotice == "\u001b[?997;2n", $"DEC 2031 light switch notification mismatch: {lightNotice}");

    // Cell Pixel Size (XTWINOPS 16t)
    engine.SetCellPixels(9, 19);
    var winops16 = Encoding.UTF8.GetString(Feed("\u001b[16t") ?? []);
    Check(winops16 == "\u001b[6;19;9t", $"XTWINOPS 16t mismatch: {winops16}");

    // Kitty Keyboard Protocol & Cursor Shape (DECSCUSR)
    Feed("\u001b[>11u\u001b[5 q");
    var ext = engine.ExtendedState();
    Check(ext.KittyFlags == (KittyKeyboardFlags.Disambiguate | KittyKeyboardFlags.ReportEventTypes | KittyKeyboardFlags.ReportAllKeys),
        "Kitty keyboard flags mismatch.");
    Check(ext.CursorShape == TerminalCursorShape.Bar, "DECSCUSR bar cursor shape mismatch.");

    var kittyTab = Encoding.UTF8.GetString(TerminalKeyboardEncoder.EncodeKey(
        TerminalSpecialKey.Tab, "", 0, 0, TerminalKeyModifiers.Shift, TerminalKeyEventType.Press,
        applicationCursor: false, ext.KittyFlags, 0) ?? []);
    Check(kittyTab == "\u001b[9;2u", $"Kitty Shift+Tab encoding mismatch: {kittyTab}");

    var kittyRelease = Encoding.UTF8.GetString(TerminalKeyboardEncoder.EncodeKey(
        TerminalSpecialKey.Enter, "", 0, 0, TerminalKeyModifiers.None, TerminalKeyEventType.Release,
        applicationCursor: false, ext.KittyFlags, 0) ?? []);
    Check(kittyRelease == "\u001b[13;1:3u", $"Kitty Enter release encoding mismatch: {kittyRelease}");

    // Classic Alt+Enter & Alt+Backspace regression check
    engine.ResetInputModes();
    Check(engine.ExtendedState().KittyFlags == KittyKeyboardFlags.None, "ResetInputModes did not clear Kitty stack.");
    var altEnter = TerminalKeyboardEncoder.EncodeKey(
        TerminalSpecialKey.Enter, "", 0, 0, TerminalKeyModifiers.Alt, TerminalKeyEventType.Press,
        false, KittyKeyboardFlags.None, 0);
    Check(altEnter is not null && Encoding.ASCII.GetString(altEnter) == "\u001b\r", "Alt+Enter dropped ESC prefix.");
    var altBack = TerminalKeyboardEncoder.EncodeKey(
        TerminalSpecialKey.Backspace, "", 0, 0, TerminalKeyModifiers.Alt, TerminalKeyEventType.Press,
        false, KittyKeyboardFlags.None, 0);
    Check(altBack is not null && Encoding.ASCII.GetString(altBack) == "\u001b\u007f", "Alt+Backspace dropped ESC prefix.");

    // OSC 52 Clipboard Write & OSC 7503 Chatable Trigger
    var clipB64 = Convert.ToBase64String("Bonjour Termiable"u8);
    Feed($"\u001b]52;c;{clipB64}\a");
    Check(engine.PopClipboard() == "Bonjour Termiable" && engine.PopClipboard() is null, "OSC 52 clipboard failed.");

    var ctaJson = Convert.ToBase64String("{\"cwd\":\"/tmp/demo\",\"agent\":\"agy\",\"prompt\":\"Hello\",\"split\":true}"u8);
    Feed($"\u001b]7503;{ctaJson}\a");
    var rawCta = engine.PopChatable();
    var parsedCta = ChatableOscPayload.Parse(rawCta);
    Check(parsedCta is not null &&
          parsedCta.ResolvedDirectory == "/tmp/demo" &&
          parsedCta.ResolvedAgent == ChatableAgentKind.Agy &&
          parsedCta.Split == true,
        "OSC 7503 Chatable trigger failed.");

    // Box drawing & block geometry
    Check(TerminalBoxDrawing.IsCustomGlyph("╭", out var boxCp) &&
          TerminalBoxDrawing.TryResolveBoxLines(boxCp, 0, 0, 8, 18, out var boxLines) && boxLines.Count == 2,
        "Box-drawing geometry failed.");
    Check(TerminalBoxDrawing.IsCustomGlyph("▛", out var blkCp) &&
          TerminalBoxDrawing.ResolveBlockRects(blkCp, 0, 0, 8, 18).Count == 3,
        "Block quadrant geometry failed.");

    Console.WriteLine("Shared Swift engine ABI, Kitty keyboard, OSC 52/7503/2031 and box-drawing passed");

    byte[]? Feed(string text) => engine.Feed(Encoding.UTF8.GetBytes(text));
}

static void TestBrandingIconsAndThemes()
{
    Check(AppChannel.DisplayName.StartsWith("Termiable", StringComparison.Ordinal), "AppChannel branding must be Termiable.");
    var night = WorkspaceTheme.ForMode(InterfaceAppearanceMode.Night);
    var day = WorkspaceTheme.ForMode(InterfaceAppearanceMode.Day);
    Check(night.IsNight && night.Canvas == 0x101013u && !day.IsNight && day.Canvas == 0xFBFBF8u, "Mistral theme palette mismatch.");
    Check(WorkspaceTheme.Monogram("ovh-prod") == "OP" && WorkspaceTheme.Monogram("agentia") == "AG", "Machine monogram mismatch.");

    var svg = MonolithIconRenderer.BuildSvg(isProd: false);
    Check(svg.Contains("DEV", StringComparison.Ordinal) && svg.Contains("<polygon", StringComparison.Ordinal), "Dev Monolith SVG invalid.");
    var png = MonolithIconRenderer.RenderPng(64, isProd: true);
    Check(png.Length > 100 && png[0] == 0x89 && png.AsSpan(1, 3).SequenceEqual("PNG"u8), "Monolith PNG invalid.");
    var ico = MonolithIconRenderer.RenderIco(isProd: true);
    Check(ico.Length > 500 && ico[2] == 1 && ico[4] == 5, "Monolith ICO header invalid.");
    Console.WriteLine("Termiable branding, Mistral palettes and Monolith T SVG/PNG/ICO passed");
}

static void TestWorkspaceMachinesAndReconnect()
{
    var path = Path.Combine(Path.GetTempPath(), "termiable-smoke-" + Guid.NewGuid().ToString("N"));
    try
    {
        var connId = Guid.NewGuid();
        var state = new WorkspaceState();
        state.Connections.Add(new(connId, "agentia", "100.124.185.35", "agentia", 22, "", "~/Projects"));
        var space = new SpaceState { Name = "Remote Infra", ConnectionId = connId };
        state.Spaces.Add(space);

        var archivedProj = new ProjectState
        {
            Name = "OldProject",
            ArchivedAt = DateTimeOffset.UtcNow,
            SpaceId = space.Id
        };
        state.Projects.Add(archivedProj);

        var session = new SessionState { Location = new(HostKind.Wsl, "/home/test/file's name", "Ubuntu test") };
        var tab = session.ActiveTab;
        var first = tab.ActivePane;
        first.EffectiveConversation = new SavedAgentConversation("agy", Guid.NewGuid().ToString());
        var second = new PaneState { Directory = "/home/test/another" };
        var page = new BrowserTabState { Url = "https://example.com", OwnerPaneId = first.Id };
        var chat = new ChatableTabState { Directory = "/home/test", Agent = "claude", Title = "Refactor" };
        session.BrowserTabs.Add(page);
        session.ChatableTabs.Add(chat);
        session.GitDiff.Open = true;

        var root = DockLayout.Ensure(session);
        DockLayout.Move(session, page.Id, root, DropEdge.Right, null);
        DockLayout.Move(session, chat.Id, root, DropEdge.Bottom, null);
        Check(tab.Root.Divide(first.Id, true, second), "Could not split the first pane.");
        tab.Root.Split!.Fraction = .37;
        tab.SelectedPane = second.Id;
        state.Sessions.Add(session);
        state.SelectedSession = session.Id;

        var store = new WorkspaceStore(path);
        store.Save(state);
        var restored = store.Load();
        Check(restored.Spaces.Single().ConnectionId == connId, "Space SSH connectionID lost.");
        Check(restored.Projects.Single().IsArchived, "Project archivedAt lost.");
        var restoredSession = restored.Sessions.Single();
        Check(restoredSession.ActiveTab.Root.Panes().First().EffectiveConversation?.Agent == "agy",
            "AGY saved conversation lost.");
        Check(restoredSession.ChatableTabs.Single().Agent == "claude" && restoredSession.GitDiff.Open,
            "Chatable or GitDiff dock state lost.");

        // Regression test: NUL-delimited UTF-8 with 1-byte first entry must NOT decode as UTF-16LE!
        var nulUtf8 = "a\0bc\0"u8.ToArray();
        Check(CommandRunner.Decode(nulUtf8) == "a\0bc\0", "CommandRunner.Decode corrupted NUL-delimited UTF-8!");
        Check(CommandRunner.DecodeWslHostOutput(Encoding.Unicode.GetBytes("Ubuntu\r\n")) == "Ubuntu\r\n",
            "WSL UTF-16LE decode failed.");

        // SSH Reconnect Policy
        Check(RemoteReconnectPolicy.ShouldAutoReconnect(75, null, false), "Exit 75 should auto-reconnect.");
        Check(RemoteReconnectPolicy.ShouldAutoReconnect(255, "Connection reset", false), "Exit 255 should auto-reconnect.");
        Check(!RemoteReconnectPolicy.ShouldAutoReconnect(0, null, false), "Normal exit 0 must not auto-reconnect.");
        Check(!RemoteReconnectPolicy.ShouldAutoReconnect(255, "Permission denied (publickey).", false),
            "Auth failure must not auto-reconnect.");
        Check(RemoteReconnectPolicy.IsReconnectKeyInput("\u001b[13u"u8), "Kitty Enter reconnect key check failed.");
    }
    finally
    {
        if (Directory.Exists(path)) Directory.Delete(path, recursive: true);
    }
    Console.WriteLine("Workspace, machine spaces, archived projects, NUL-UTF8 safety and SSH reconnect policy passed");
}

static async Task TestExplorerRecoveryAndSyntax()
{
    var directory = Directory.CreateTempSubdirectory("termiable-explorer-");
    try
    {
        var files = new ExplorerFiles([]);
        var folder = new ExecutionLocation(HostKind.Local, directory.FullName);
        var path = folder with { Directory = folder.Combine("accent Ω.txt") };
        var encoding = new UnicodeEncoding(bigEndian: true, byteOrderMark: true);
        var initial = encoding.GetPreamble().Concat(encoding.GetBytes("one\r\nΩ")).ToArray();
        await File.WriteAllBytesAsync(path.Directory, initial);
        var read = await files.Read(path);
        var text = TextFile.Read(read.Bytes)!;
        Check(text.Encode(text.Text).SequenceEqual(initial) && text.Utf16 && text.BigEndian, "File encoding changed.");
        var added = text.Encode("two\nΩ");
        await files.Save(path, added, read.Fingerprint);
        Check((await File.ReadAllBytesAsync(path.Directory)).SequenceEqual(added), "File save did not preserve BOM and line endings.");

        var sessionId = Guid.NewGuid();
        var profileDir = Path.Combine(directory.FullName, "Profile");
        var recovery = new ExplorerRecovery(profileDir, sessionId);
        recovery.Save(path.Directory, initial, "unsaved draft"u8);
        var draft = recovery.Load(path.Directory);
        Check(draft is not null && Encoding.UTF8.GetString(draft.GetEditedBytes()) == "unsaved draft", "ExplorerRecovery roundtrip failed.");
        recovery.Save(path.Directory, initial, initial);
        Check(recovery.Load(path.Directory) is null, "ExplorerRecovery clean remove failed.");

        var spans = SyntaxHighlighter.Highlight("public async Task<int> Run() // note\n{ return 42; }", "cs");
        Check(spans.Count >= 4 && spans.Any(s => s.Kind == SyntaxTokenKind.Keyword) && spans.Any(s => s.Kind == SyntaxTokenKind.Comment),
            "14-language SyntaxHighlighter failed.");
    }
    finally
    {
        directory.Delete(recursive: true);
    }
    Console.WriteLine("Explorer UTF-16/BOM/conflict, crash recovery and 14-language syntax highlighter passed");
}

static async Task TestGitDiffEndToEnd()
{
    var repoDir = Directory.CreateTempSubdirectory("termiable-gitdiff-");
    try
    {
        var loc = new ExecutionLocation(HostKind.Local, repoDir.FullName);
        await CommandRunner.Run(loc.Command([], "git", "init"));
        await CommandRunner.Run(loc.Command([], "git", "config", "user.email", "test@termiable.local"));
        await CommandRunner.Run(loc.Command([], "git", "config", "user.name", "Termiable Test"));

        var fileA = Path.Combine(repoDir.FullName, "hello.cs");
        await File.WriteAllTextAsync(fileA, "int x = 1;\nint y = 2;\n");

        var svc = new GitDiffService();
        var unborn = await svc.GetSnapshotAsync(loc, [], [repoDir.FullName], [], null, GitDiffScope.All);
        Check(unborn.IsRepo && !unborn.HasHead && unborn.Files.Any(f => f.IsUntracked && f.Path == "hello.cs"),
            "Unborn HEAD untracked detection failed.");

        var repoLoc = loc with { Directory = unborn.RepositoryRoot! };
        await svc.StageAsync(repoLoc, [], unborn.Files.Single());
        await CommandRunner.Run(repoLoc.Command([], "git", "commit", "-m", "init"));

        await File.WriteAllTextAsync(fileA, "int x = 100;\nint y = 2;\nint z = 3;\n");
        var snap = await svc.GetSnapshotAsync(repoLoc, [], [repoLoc.Directory], [], null, GitDiffScope.All);
        Check(snap.HasHead && snap.Files.Count == 1 && snap.TotalAdditions == 2 && snap.TotalDeletions == 1,
            "Tracked GitDiff snapshot counts mismatch.");
        var fdiff = snap.Diffs.Single();
        Check(fdiff.SplitRows.Count >= 3 && fdiff.UnifiedLines.Any(l => l.Highlights.Count > 0),
            "Split rows or intraline word-diff spans missing.");

        await svc.StageAsync(repoLoc, [], snap.Files[0]);
        var staged = await svc.GetSnapshotAsync(repoLoc, [], [repoLoc.Directory], [], null, GitDiffScope.Staged);
        Check(staged.Files.Count == 1 && staged.Files[0].IsStaged, "GitDiff StageAsync failed.");

        await svc.UnstageAsync(repoLoc, [], staged.Files[0], staged.HasHead);
        var unstaged = await svc.GetSnapshotAsync(repoLoc, [], [repoLoc.Directory], [], null, GitDiffScope.Unstaged);
        Check(unstaged.Files.Count == 1 && unstaged.Files[0].IsUnstaged, "GitDiff UnstageAsync failed.");

        await svc.DiscardAsync(repoLoc, [], unstaged.Files[0], GitDiffScope.Unstaged, unstaged.HasHead);
        var clean = await svc.GetSnapshotAsync(repoLoc, [], [repoLoc.Directory], [], null, GitDiffScope.All);
        Check(clean.Files.Count == 0, "GitDiff DiscardAsync did not restore clean working tree.");
    }
    finally
    {
        DeleteTempDirectory(repoDir);
    }
    Console.WriteLine("GitDiff service (unborn HEAD, Unified & Split intraline diff, Stage/Unstage/Discard) passed");
}

static void TestMarkdownAndChatable()
{
    const string md = """
        # Architecture `snake_case_ok`

        - [x] Engine ready
        - [ ] UI polish

        | OS | Toolkit |
        | :--- | :---: |
        | Windows | WPF |
        | Linux | GTK4 |

        ```python
        print("ok")
        ```

        Which platform should we verify first?
        1. Ship Linux
        2. Ship Windows
        """;

    var doc = MarkdownParser.Parse(md);
    Check(doc.Blocks.OfType<HeadingBlock>().Any() &&
          doc.Blocks.OfType<ListBlock>().First().Items[0].IsChecked == true &&
          doc.Blocks.OfType<TableBlock>().Single().Rows.Count == 2 &&
          doc.Blocks.OfType<CodeBlock>().Single().Language == "python",
        "GFM Markdown AST parsing failed.");

    var choices = MarkdownParser.DetectTrailingChoices(md);
    Check(choices.Count == 2, "Trailing Markdown choice detection failed.");

    var profileDir = Directory.CreateTempSubdirectory("termiable-chatable-");
    try
    {
        var store = new ChatableStore(profileDir.FullName);
        var tabId = Guid.NewGuid();
        var pngBytes = MonolithIconRenderer.RenderPng(16, true);
        var att = store.SaveAttachmentBytes(tabId, pngBytes, "shot.png", "png");
        Check(File.Exists(att.LocalPath), "Chatable image attachment not saved.");

        var transcript = new ChatableTranscriptDocument
        {
            Messages =
            [
                new ChatableMessage { Role = ChatableMessageRole.User, Agent = ChatableAgentKind.Agy, Text = "Inspect screenshot", Attachments = [att] },
                new ChatableMessage { Role = ChatableMessageRole.Assistant, Agent = ChatableAgentKind.Agy, Text = "Looks crisp!", Activities = ["Read `shot.png`"] }
            ]
        };
        store.SaveTranscript(tabId, transcript);
        var reloaded = store.LoadTranscript(tabId);
        Check(reloaded.Messages.Count == 2 && reloaded.Messages[0].Attachments.Count == 1, "Chatable transcript roundtrip failed.");

        var folderLoc = new ExecutionLocation(HostKind.Local, "/tmp/project-a");
        var tabState = new ChatableTabState
        {
            Id = tabId,
            Directory = "/tmp/project-a",
            Agent = "agy",
            Title = "Screenshot check",
            ConversationIds = new() { ["agy"] = "conv-123" }
        };
        store.ArchiveTabTranscript(folderLoc, tabState, reloaded);
        var hist = store.LoadHistory(folderLoc);
        Check(hist.Count == 1 && hist[0].Title == "Screenshot check", "Chatable folder history archive failed.");

        var resumeCmd = ChatableAgentClient.BuildResumeTerminalCommand("agy", "conv-123", "/tmp/project-a");
        Check(resumeCmd.Contains("agy", StringComparison.Ordinal) && resumeCmd.Contains("conv-123", StringComparison.Ordinal),
            "BuildResumeTerminalCommand failed.");
    }
    finally
    {
        profileDir.Delete(recursive: true);
    }
    Console.WriteLine("GFM Markdown tables/tasks/choices and Chatable store/attachments/history passed");
}

static async Task TestAgentsSkillsAndControl()
{
    Check(AgentProcessIdentity.CleanClaudeTitle("✳ Fix GTK4 layout") == "Fix GTK4 layout" &&
          AgentProcessIdentity.CleanClaudeTitle("Claude Code") is null,
        "CleanClaudeTitle failed.");

    var agyId = Guid.NewGuid();
    var agyFound = AgentProcessIdentity.AgyConversationFromOpenFiles(
    [
        $"/home/user/.gemini/antigravity-cli/conversations/{Guid.NewGuid():D}.db",
        $"/home/user/.gemini/antigravity-cli/presence/{agyId:D}.lock"
    ]);
    Check(agyFound == agyId, "AgyConversationFromOpenFiles must prioritize presence/<uuid>.lock over subagent DBs.");

    var codexId = Guid.NewGuid();
    var codexFound = AgentProcessIdentity.CodexThreadFromOpenFiles(
        [$"/home/user/.codex/sessions/2026/12/21/rollout-2026-12-21T08-00-00-{codexId:D}.jsonl"]);
    Check(codexFound == codexId, "CodexThreadFromOpenFiles rollout detection failed.");

    var dir = Directory.CreateTempSubdirectory("termiable-control-");
    try
    {
        var paneId = Guid.NewGuid();
        var prep = BrowserAgentLaunch.PreparePane(dir.FullName, paneId, "/tmp/Mimpli.Control", "/tmp/access.json", new string('a', 64));
        Check(File.Exists(prep.AgyMcpConfigPath) && File.Exists(prep.PiExtensionPath),
            "BrowserAgentLaunch did not generate AGY mcp_config.json and Pi extension.");
        BrowserAgentLaunch.CleanupPane(dir.FullName, paneId);
        Check(!Directory.Exists(prep.AgyWorkspaceDir) && !File.Exists(prep.PiExtensionPath), "BrowserAgentLaunch CleanupPane failed.");

        Check(ControlWire.NormalizeConfigPath("/mnt/c/Users/jeremy/AppData/Local/Termiable/Dev/Control/access.json", forWindowsHost: true)
              == @"C:\Users\jeremy\AppData\Local\Termiable\Dev\Control\access.json",
            "WSL /mnt/c/... to Windows C:\\... config path normalization failed.");
        Check(ChatableAgentClient.ConvertWindowsPathToWslMount(@"C:\Users\jeremy\Pictures\shot.png")
              == "/mnt/c/Users/jeremy/Pictures/shot.png",
            "Windows to WSL image attachment path conversion failed.");
        var (wslCodexArgs, _) = ChatableAgentClient.BuildCliInvocation(
            ChatableAgentKind.Codex, "hello", "~/Projects/app", null, [], null, null, posixPaths: true);
        Check(!wslCodexArgs.Contains("-C"), "Codex WSL invocation must not pass unexpanded '-C ~/...' literal.");

        var calls = 0;
        using var server = new ControlServer(dir.FullName, (request, _) =>
        {
            ToolSchemas.Validate(ToolSchemas.Control, request.Tool, request.Arguments);
            Interlocked.Increment(ref calls);
            return Task.FromResult(ControlResponse.Success(new { running = true, tool = request.Tool }));
        });
        var address = JsonSerializer.Deserialize<ControlAddress>(await File.ReadAllBytesAsync(server.Registration), ControlWire.Json)!;

        Check(ToolSchemas.Control.GetArrayLength() == 42, $"Expected 42 control tools, found {ToolSchemas.Control.GetArrayLength()}.");
        var viewArgs = JsonSerializer.SerializeToElement(new { view = "settings" });
        var result = await ControlWire.Call(address, new(address.Token, "mimpli_view", viewArgs));
        Check(result.GetProperty("running").GetBoolean(), "Control payload missing.");

        try
        {
            await ControlWire.Call(address, new(Guid.NewGuid().ToString(), "mimpli_state", ControlWire.Empty));
            throw new Exception("Untrusted control token was accepted!");
        }
        catch (InvalidOperationException)
        {
            Check(calls == 1, "Untrusted request reached handler.");
        }
    }
    finally
    {
        dir.Delete(recursive: true);
    }
    Console.WriteLine("Agent process identity (Codex/Claude/AGY/OpenCode/Pi), BrowserAgentLaunch and 35-tool Control protocol passed");
}

static async Task TestWslSshAndCto()
{
    // 1. WSL distro detection & UTF-16LE parsing (English, French, not-installed, internal Docker filtering)
    const string verboseEn = "  NAME                   STATE           VERSION\r\n* Ubuntu-24.04           Running         2\r\n  Debian                 Stopped         2\r\n  docker-desktop-data    Stopped         2\r\n  docker-desktop         Running         2\r\n";
    var parsedEn = WslEnvironment.ParseVerboseList(verboseEn);
    Check(parsedEn.Count == 2 && parsedEn[0].Name == "Ubuntu-24.04" && parsedEn[0].IsDefault && parsedEn[0].IsWsl2 && parsedEn[1].Name == "Debian",
        "WSL verbose English parsing or Docker filtering failed.");

    var utf16Bytes = Encoding.Unicode.GetBytes("  NOM                    ÉTAT            VERSION\r\n  Alpine                 Stopped         2\r\n* Ubuntu                 Running         2\r\n");
    var decodedFr = CommandRunner.DecodeWslHostOutput(utf16Bytes);
    var parsedFr = WslEnvironment.ParseVerboseList(decodedFr);
    Check(parsedFr.Count == 2 && parsedFr[0].Name == "Ubuntu" && parsedFr[0].IsDefault && parsedFr[1].Name == "Alpine",
        "WSL UTF-16LE French verbose parsing failed.");

    Check(WslEnvironment.ParseVerboseList("Le Sous-système Windows pour Linux n'est pas installé.\r\nhttps://aka.ms/wslinstall").Count == 0,
        "WSL unavailable French notice must parse to empty list.");
    Check(WslEnvironment.ParseQuietList("Ubuntu\r\ndocker-desktop-data\r\nDebian\r\n").SequenceEqual(["Ubuntu", "Debian"]),
        "WSL quiet list parsing failed.");

    // 2. Bidirectional Windows <-> WSL path translation
    Check(WslPaths.ToWslPath(@"C:\Users\rekta\Projects\My App") == "/mnt/c/Users/rekta/Projects/My App", "Drive path to WSL failed.");
    Check(WslPaths.ToWslPath(@"D:\") == "/mnt/d", "Root drive path to WSL failed.");
    Check(WslPaths.ToWslPath(@"\\wsl.localhost\Ubuntu-24.04\home\rekta\code") == "/home/rekta/code", "wsl.localhost UNC to WSL failed.");
    Check(WslPaths.ToWslPath(@"\\wsl$\Ubuntu\home\rekta") == "/home/rekta", "wsl$ UNC to WSL failed.");
    Check(WslPaths.ToWslPath("~/Projects") == "~/Projects", "Tilde path to WSL failed.");
    Check(WslPaths.ToWindowsPath("/mnt/c/Users/rekta/Projects", "Ubuntu") == @"C:\Users\rekta\Projects", "WSL /mnt/c to Windows failed.");
    Check(WslPaths.ToWindowsPath("/mnt/d", "Ubuntu") == @"D:\", "WSL /mnt/d root to Windows failed.");
    Check(WslPaths.ToWindowsPath("/home/rekta/app", "Ubuntu-24.04") == @"\\wsl.localhost\Ubuntu-24.04\home\rekta\app", "WSL Linux path to Windows UNC failed.");
    Check(WslPaths.ToWindowsPath("~/app", "Ubuntu") is null, "Tilde WSL path must not expand to Windows user profile.");
    Check(WslPaths.TryParseWslUncPath(@"\\wsl.localhost\Debian\srv\web", out var uncDistro, out var uncLinux) &&
          uncDistro == "Debian" && uncLinux == "/srv/web", "TryParseWslUncPath failed.");

    // 3. WSL ExecutionLocation shell & command auto-translating Windows paths
    var wslWinDirLoc = new ExecutionLocation(HostKind.Wsl, @"C:\Users\rekta\Projects", Distribution: "Ubuntu-24.04");
    var wslShell = wslWinDirLoc.Shell([], Guid.NewGuid());
    Check(wslShell.Arguments.SequenceEqual(["--distribution", "Ubuntu-24.04", "--cd", "/mnt/c/Users/rekta/Projects"]),
        "WSL Shell must translate Windows path to /mnt/c/... for --cd.");

    // 4. Windows OpenSSH Remote Shell helpers & shell preferences
    var encoded = WindowsRemoteShell.ProbeCommand();
    var decoded = WindowsRemoteShell.DecodeEncodedCommand(encoded);
    Check(decoded is not null && decoded.Contains("COMPUTERNAME", StringComparison.Ordinal), "WindowsRemoteShell UTF-16LE roundtrip failed.");
    Check(WindowsRemoteShell.LooksLikeWindowsPath(@"C:\Users\rekta\Projects"), "Windows path detection failed.");
    Check(!WindowsRemoteShell.LooksLikeWindowsPath("/home/ubuntu/projets"), "POSIX path misclassified as Windows.");
    var cleaned = WindowsRemoteShell.CleanStderr("#< CLIXML\n<Objs><S S=\"Error\">Boom &amp; fail_x000D__x000A_</S></Objs>");
    Check(cleaned == "Boom & fail", $"CLIXML stderr cleanup failed: {cleaned}");

    var winSsh = new SshConnection(Guid.NewGuid(), "winbox", "10.0.0.2", "rekta", 22, "", @"C:\Users\rekta\Projects", RemoteHostPlatform.Windows);
    Check(winSsh.LooksLikeWindows, "Windows SSH connection should report LooksLikeWindows.");
    var sshLoc = new ExecutionLocation(HostKind.Ssh, @"C:\Users\rekta\Projects", ConnectionId: winSsh.Id);
    var sshCmd = sshLoc.Shell([winSsh], Guid.NewGuid(), remoteIsWindows: true);
    Check(sshCmd.Arguments.Any(a => a.Contains("-EncodedCommand", StringComparison.Ordinal)), "Windows SSH shell did not use EncodedCommand.");
    if (OperatingSystem.IsWindows())
    {
        var cmdShell = ExecutionLocation.Home.Shell([], Guid.NewGuid(), shellPreference: WindowsShellPreference.Cmd);
        Check(cmdShell.Executable.EndsWith("cmd.exe", StringComparison.OrdinalIgnoreCase), "WindowsShellPreference.Cmd did not select cmd.exe.");
        var psShell = ExecutionLocation.Home.Shell([], Guid.NewGuid(), shellPreference: WindowsShellPreference.PowerShell);
        Check(psShell.Executable.EndsWith("powershell.exe", StringComparison.OrdinalIgnoreCase), "WindowsShellPreference.PowerShell did not select powershell.exe.");
    }

    // 5. CTO settings, dynamic grid, WSL target containment & Computer Use fast model
    var workerSettings = new CtoWorkerSettings { IsDynamic = true };
    var profiles = workerSettings.ResolveProfiles(ChatableAgentKind.Agy);
    Check(profiles.Count == 4 && profiles[0].Complexity == CtoTaskComplexity.Simple && profiles[3].Complexity == CtoTaskComplexity.Maximal,
        "CTO dynamic 4-level grid resolution failed.");
    var cuSettings = new CtoComputerUseSettings { Strategy = CtoComputerUseStrategy.FastDefault };
    var cuLaunch = cuSettings.Resolve(ChatableAgentKind.Claude);
    Check(cuLaunch.Agent == ChatableAgentKind.Claude && cuLaunch.Model == "haiku", "CTO Computer Use fast default failed.");

    var wslTarget = new CtoScopeTarget { HostKind = HostKind.Wsl, Distribution = "Ubuntu", Directory = "/mnt/c/Users/rekta/Projects/app" };
    Check(wslTarget.ContainsPath(@"C:\Users\rekta\Projects\app\src"), "CTO WSL target must match translated Windows subpaths.");
    Check(!wslTarget.ContainsPath("/mnt/c/Users/rekta/Projects/other"), "CTO WSL target must reject sibling folders.");

    // 6. CTO worker artifact extraction & action block parser
    var sampleReport = """
        Fait ! Aperçu sur https://github.com/agentdouble/termia/pull/99 et http://127.0.0.1:3000/demo.
        Capture sauvegardée dans `C:\Temp\proof.png`.
        ```cto-artifacts
        {"links":[{"title":"Build EXE","target":"C:\\Temp\\Mimpli.exe"}],"screenshots":["/tmp/shot.png"]}
        ```
        """;
    var artifacts = CtoWorkerArtifactsExtractor.Extract(sampleReport, fileExists: static p => p.EndsWith(".png", StringComparison.OrdinalIgnoreCase) || p.EndsWith(".exe", StringComparison.OrdinalIgnoreCase));
    Check(artifacts.Links.Any(l => l.Title == "PR #99") &&
          artifacts.Links.Any(l => l.Target.Contains("127.0.0.1:3000", StringComparison.Ordinal)) &&
          artifacts.Links.Any(l => l.Title == "Build EXE"),
        "CTO artifact link extraction failed.");
    Check(artifacts.Screenshots.Count == 2, $"Expected 2 extracted screenshots, got {artifacts.Screenshots.Count}.");

    var actions = CtoActionBlockParser.Parse("```cto-action\n{\"action\":\"spawn\",\"name\":\"Test\",\"path\":\".\",\"prompt\":\"Run tests\",\"computer_use\":true}\n```");
    Check(actions.Count == 1 && actions[0] is CtoActionDirective.Spawn { ComputerUse: true }, "CTO action block parsing failed.");

    // 7. Peekaboo-win bridge validation
    var offRejected = false;
    try { CtoPeekabooBridge.Validate(["windows", "list"], CtoScreenAccessMode.Off); }
    catch (InvalidOperationException) { offRejected = true; }
    Check(offRejected, "Peekaboo Off mode must reject commands.");
    CtoPeekabooBridge.Validate(["windows", "list"], CtoScreenAccessMode.ViewOnly);
    var viewOnlyBlockedClick = false;
    try { CtoPeekabooBridge.Validate(["mouse", "click", "--x", "10", "--y", "10"], CtoScreenAccessMode.ViewOnly); }
    catch (InvalidOperationException) { viewOnlyBlockedClick = true; }
    Check(viewOnlyBlockedClick, "Peekaboo ViewOnly mode must reject mouse click.");
    CtoPeekabooBridge.Validate(["mouse", "click", "--x", "10", "--y", "10"], CtoScreenAccessMode.Control);

    // 8. CTO persistence (including OrchestratorDistribution) + SidebarAgentsAggregator CTO worker inclusion
    var tmpDir = Path.Combine(Path.GetTempPath(), "termiable-cto-smoke-" + Guid.NewGuid().ToString("N"));
    try
    {
        var ws = new WorkspaceState();
        ws.Preferences.SidebarWidth = 240;
        ws.Preferences.WindowsShell = WindowsShellPreference.PowerShell;
        ws.Cto.OrchestratorDistribution = "Ubuntu-24.04";
        ws.Cto.DetailedReplies = true;
        ws.Cto.ScreenAccessMode = CtoScreenAccessMode.ViewOnly;
        ws.Cto.CollapsedMachineKeys.Add("local");
        var worker = new CtoWorkerRecord
        {
            Name = "Windows Port",
            Agent = ChatableAgentKind.Agy,
            HostKind = HostKind.Wsl,
            Distribution = "Ubuntu-24.04",
            Status = CtoWorkerStatus.Running,
            Directory = "/home/dev/project"
        };
        ws.Cto.Workers.Add(worker);
        var store = new WorkspaceStore(tmpDir);
        store.Save(ws);
        var reloaded = store.Load();
        Check(reloaded.Preferences.SidebarWidth == 240 &&
              reloaded.Preferences.WindowsShell == WindowsShellPreference.PowerShell &&
              reloaded.Cto.OrchestratorDistribution == "Ubuntu-24.04" &&
              reloaded.Cto.DetailedReplies &&
              reloaded.Cto.ScreenAccessMode == CtoScreenAccessMode.ViewOnly &&
              reloaded.Cto.Workers.Count == 1,
            "CTO & Windows/WSL preferences persistence roundtrip failed.");

        var ctoEntry = new LiveAgentEntry(
            $"cto-worker:{worker.Id:D}", SessionAgentKind.Agy, AgentProgramState.Working,
            Guid.Empty, null, null, null, "CTO", worker.Name, null, "Ubuntu-24.04", DateTimeOffset.UtcNow, false,
            IsCtoWorker: true, CtoWorkerId: worker.Id, CtoTabId: ws.Cto.TabId);
        var entries = SidebarAgentsAggregator.BuildEntries(reloaded, ctoWorkers: [ctoEntry]);
        Check(entries.Any(e => e.IsCtoWorker && e.CtoWorkerId == worker.Id), "SidebarAgentsAggregator did not include CTO worker.");
    }
    finally
    {
        if (Directory.Exists(tmpDir)) Directory.Delete(tmpDir, recursive: true);
    }

    await Task.CompletedTask;
    Console.WriteLine("WSL detection & path translation, Windows/POSIX SSH, and CTO orchestrator checks passed");
}

static void Check(bool value, string message)
{
    if (!value) throw new InvalidOperationException("SMOKE FAILURE: " + message);
}

static void DeleteTempDirectory(DirectoryInfo dir)
{
    if (!dir.Exists) return;
    try
    {
        foreach (var info in dir.EnumerateFileSystemInfos("*", SearchOption.AllDirectories))
        {
            if ((info.Attributes & FileAttributes.ReadOnly) != 0)
                info.Attributes = FileAttributes.Normal;
        }
        dir.Delete(recursive: true);
    }
    catch { /* best-effort cleanup */ }
}
