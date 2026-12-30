using System.Diagnostics;
using System.IO;
using System.Text.Json;
using Termiable.Core.Control;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

internal static class LinuxDesktopJourney
{
    internal static async Task Run(string application, string? screenshotDir)
    {
        if (!OperatingSystem.IsLinux())
            throw new InvalidOperationException("The Linux desktop journey requires Linux.");

        var root = Directory.CreateTempSubdirectory("termiable-linux-desktop-");
        try
        {
            var folder = Directory.CreateDirectory(Path.Combine(root.FullName, "Projet é avec espaces"));
            var loc = new ExecutionLocation(HostKind.Local, folder.FullName);
            await CommandRunner.Run(loc.Command([], "git", "init"));
            await CommandRunner.Run(loc.Command([], "git", "config", "user.email", "smoke@termiable.local"));
            await CommandRunner.Run(loc.Command([], "git", "config", "user.name", "Termiable Smoke"));
            await File.WriteAllTextAsync(Path.Combine(folder.FullName, "README.md"), "# Termiable Linux\nInitial line\n");
            await CommandRunner.Run(loc.Command([], "git", "add", "README.md"));
            await CommandRunner.Run(loc.Command([], "git", "commit", "-m", "initial"));
            await File.WriteAllTextAsync(Path.Combine(folder.FullName, "README.md"), "# Termiable Linux\nModified line for GitDiff\n");

            var store = new WorkspaceStore(Path.Combine(root.FullName, "Profile"));
            store.Save(new WorkspaceState { Preferences = new() { AgentBrowser = true } });

            var extraEnv = new Dictionary<string, string>();
            if (!string.IsNullOrWhiteSpace(screenshotDir))
            {
                Directory.CreateDirectory(screenshotDir);
                extraEnv["TERMIABLE_SCREENSHOT_DIR"] = Path.GetFullPath(screenshotDir);
            }

            using var site = new BrowserFixtureServer();
            var marker = Guid.NewGuid().ToString("N")[..12];
            Guid sessionId;
            Guid tabId;

            using (var app = DesktopJourney.Start(application, store.DirectoryPath, extraEnv))
            {
                try
                {
                    var access = await DesktopJourney.Address(store.DirectoryPath, app);
                    if (string.IsNullOrEmpty(access.Socket))
                        throw new InvalidOperationException("Linux control server must use a private Unix domain socket.");

                    // 1. Space, Project, Session & Two POSIX forkpty Split Panes
                    var space = (await DesktopJourney.Call(access, "space_create", new { name = "Espace Linux" })).GetProperty("id").GetGuid();
                    var project = (await DesktopJourney.Call(access, "project_attach", new { path = folder.FullName, space_id = space })).GetProperty("id").GetGuid();
                    var terminal = await DesktopJourney.Call(access, "session_create", new { project_id = project });
                    sessionId = terminal.GetProperty("session_id").GetGuid();
                    var first = terminal.GetProperty("pane_id").GetGuid();

                    await DesktopJourney.ExpectOutput(access, first, $"printf '%s_%s\\n' TERMIABLE_LINUX {marker}", $"TERMIABLE_LINUX_{marker}");

                    // Change CWD in pane 1, split right, and verify pane 2 inherits pane 1's live CWD!
                    var subDir = Directory.CreateDirectory(Path.Combine(folder.FullName, "sub-module"));
                    await DesktopJourney.ExpectOutput(access, first, "cd sub-module && pwd", "sub-module");
                    await Task.Delay(250);
                    var second = (await DesktopJourney.Call(access, "terminal_split", new { pane_id = first, direction = "right" })).GetProperty("pane_id").GetGuid();
                    await DesktopJourney.ExpectOutput(access, second, "pwd && printf '%s_%s\\n' SECOND PANE_OK", "SECOND_PANE_OK");
                    var secondText = (await DesktopJourney.Call(access, "terminal_read", new { pane_id = second, lines = 40 })).GetProperty("text").GetString()!;
                    if (!secondText.Contains("sub-module", StringComparison.Ordinal))
                        throw new InvalidOperationException($"Split pane did not inherit live CWD 'sub-module'. Output:\n{secondText}");

                    // 2. Chatable (`cta` via OSC 7503 AND Control API)
                    await DesktopJourney.Send(access, first, "cta --split agy");
                    await DesktopJourney.Eventually(async () =>
                    {
                        var snap = await DesktopJourney.Call(access, "state", new { });
                        var sess = FindSession(snap, sessionId);
                        return sess.TryGetProperty("chatable_tabs", out var ct) && ct.GetArrayLength() >= 1;
                    }, "Running 'cta --split agy' inside POSIX PTY did not open a Chatable dock tab!", timeoutSeconds: 12);

                    // 3. Embedded WebKitGTK 6.0 Agent Browser MCP from inside POSIX PTY Pane 1
                    var opened = await BrowserPosix(access, first, root.FullName, "browser_open", new { url = site.Address + "/set" });
                    using var openedDoc = JsonDocument.Parse(opened.GetProperty("content")[0].GetProperty("text").GetString()!);
                    tabId = openedDoc.RootElement.GetProperty("id").GetGuid();

                    await DesktopJourney.Eventually(async () =>
                    {
                        var r = await BrowserPosix(access, first, root.FullName, "browser_read", new { tab = tabId });
                        return r.GetRawText().Contains("Mimpli browser fixture", StringComparison.Ordinal);
                    }, "Embedded WebKitGTK 6.0 browser did not render the fixture.");

                    // Cross-pane isolation: Pane 2 must be denied access to Pane 1's tab!
                    var denial = await BrowserPosix(access, second, root.FullName, "browser_read", new { tab = tabId });
                    if (!denial.TryGetProperty("isError", out var errProp) || !errProp.GetBoolean())
                        throw new InvalidOperationException("Security violation: Pane 2 read Pane 1's owned WebKitGTK tab!");

                    // Fill input field + Click button opening deferred JS alert() + Respond via browser_dialog
                    var read = DesktopJourney.ReadText(await BrowserPosix(access, first, root.FullName, "browser_read", new { tab = tabId }));
                    var inputRef = read.GetProperty("elements").EnumerateArray()
                        .First(e => e.GetProperty("name").GetString() == "Fixture input").GetProperty("ref").GetString()!;
                    await BrowserPosix(access, first, root.FullName, "browser_fill", new { tab = tabId, @ref = inputRef, value = "Bonjour Linux" });

                    var btnRef = read.GetProperty("elements").EnumerateArray()
                        .First(e => e.GetProperty("name").GetString() == "Fixture dialog").GetProperty("ref").GetString()!;
                    var clickReply = DesktopJourney.ReadText(await BrowserPosix(access, first, root.FullName, "browser_click", new { tab = tabId, @ref = btnRef }));
                    if (!clickReply.TryGetProperty("dialog", out var modal) || modal.GetProperty("message").GetString() != "mimpli-dialog")
                        throw new InvalidOperationException($"WebKitGTK click did not report deferred JS dialog. Got: {clickReply.GetRawText()}");

                    await BrowserPosix(access, first, root.FullName, "browser_dialog", new { tab = tabId, accept = true });

                    // Capture real PNG viewport screenshot from WebKitGTK 6.0
                    var shot = await BrowserPosix(access, first, root.FullName, "browser_screenshot", new { tab = tabId });
                    var png = Convert.FromBase64String(shot.GetProperty("content")[0].GetProperty("data").GetString()!);
                    if (png.Length < 8 || png[0] != 0x89 || !png.AsSpan(1, 3).SequenceEqual("PNG"u8))
                        throw new InvalidOperationException("WebKitGTK browser_screenshot returned invalid PNG data.");
                    if (!string.IsNullOrWhiteSpace(screenshotDir))
                        await File.WriteAllBytesAsync(Path.Combine(screenshotDir, "webkit-browser-tab.png"), png);

                    await BrowserPosix(access, first, root.FullName, "browser_navigate", new { tab = tabId, url = site.Address + "/keep" });
                    await DesktopJourney.Eventually(async () =>
                    {
                        var snap = await DesktopJourney.Call(access, "state", new { });
                        var page = FindSession(snap, sessionId).GetProperty("chrome_tabs")[0];
                        return page.GetProperty("url").GetString() == site.Address + "/keep";
                    }, "WebKitGTK browser did not finish navigating to /keep.");

                    // 4. Full CTO Mode & RPC Controls (view:cto, cto_state, cto_project_*, cto_worker_list)
                    var ctoState = await DesktopJourney.Call(access, "cto_state", new { limit = 20 });
                    var ctoTabId = ctoState.GetProperty("tab_id").GetGuid();

                    var ctoCreated = await DesktopJourney.Call(access, "cto_project_create", new
                    {
                        tab_id = ctoTabId,
                        name = "cto-blank-smoke",
                        parent_path = root.FullName,
                        enabled = true
                    });
                    var ctoProjId = ctoCreated.GetProperty("target_id").GetGuid();
                    if (!ctoCreated.GetProperty("enabled").GetBoolean())
                        throw new InvalidOperationException("cto_project_create did not enable project in CTO.");

                    var ctoSearch = await DesktopJourney.Call(access, "cto_project_search", new
                    {
                        tab_id = ctoTabId,
                        query = "cto-blank-smoke",
                        source = "local",
                        parent_path = root.FullName,
                        limit = 10
                    });
                    if (ctoSearch.GetProperty("local").GetArrayLength() < 1)
                        throw new InvalidOperationException("cto_project_search did not discover newly created local project.");

                    var ctoToggled = await DesktopJourney.Call(access, "cto_project_set_enabled", new
                    {
                        tab_id = ctoTabId,
                        target_id = ctoProjId,
                        enabled = false
                    });
                    if (ctoToggled.GetProperty("enabled").GetBoolean())
                        throw new InvalidOperationException("cto_project_set_enabled(false) did not disable project.");

                    var ctoArchived = await DesktopJourney.Call(access, "cto_project_archive", new
                    {
                        tab_id = ctoTabId,
                        target_id = ctoProjId,
                        archived = true
                    });
                    if (!ctoArchived.GetProperty("archived").GetBoolean())
                        throw new InvalidOperationException("cto_project_archive(true) did not archive project.");

                    await DesktopJourney.Call(access, "cto_project_archive", new
                    {
                        tab_id = ctoTabId,
                        target_id = ctoProjId,
                        archived = false
                    });
                    await DesktopJourney.Call(access, "cto_project_set_enabled", new
                    {
                        tab_id = ctoTabId,
                        target_id = ctoProjId,
                        enabled = true
                    });

                    var ctoList = await DesktopJourney.Call(access, "cto_project_list", new { tab_id = ctoTabId });
                    if (ctoList.GetProperty("enabled_projects_count").GetInt32() < 1)
                        throw new InvalidOperationException("cto_project_list did not report enabled project.");

                    var ctoWorkers = await DesktopJourney.Call(access, "cto_worker_list", new { tab_id = ctoTabId });
                    if (ctoWorkers.GetProperty("tab_id").GetGuid() != ctoTabId)
                        throw new InvalidOperationException("cto_worker_list returned mismatched tab_id.");

                    // 5. Main Views (CTO, Settings, Projects) with automatic PNG screenshots when configured
                    foreach (var viewName in new[] { "cto", "settings", "projects" })
                    {
                        await DesktopJourney.Call(access, "view", new { view = viewName });
                        await Task.Delay(400);
                    }

                    await DesktopJourney.Call(access, "cto_project_remove", new
                    {
                        tab_id = ctoTabId,
                        target_id = ctoProjId
                    });

                    // Isolate isolated Git worktree creation & archival
                    var wt = await DesktopJourney.Call(access, "session_create", new { project_id = project, isolated = true });
                    var wtSessionId = wt.GetProperty("session_id").GetGuid();
                    var wtPaneId = wt.GetProperty("pane_id").GetGuid();
                    await DesktopJourney.ExpectOutput(access, wtPaneId, "git branch --show-current", "termish/");
                    await DesktopJourney.Call(access, "remove", new { kind = "session", id = wtSessionId });

                    await DesktopJourney.Call(access, "select", new { kind = "pane", id = first });
                    await DesktopJourney.Close(app);

                    // 5. Verify saved workspace & AES-256-GCM encrypted session cookie store on disk
                    var savedState = store.Load();
                    var savedSession = savedState.Sessions.First(s => s.Id == sessionId);
                    if (savedSession.ActiveTab.Root.Panes().Count() != 2 ||
                        savedSession.BrowserTabs.Single().Id != tabId ||
                        savedSession.ChatableTabs.Count < 1 ||
                        savedState.Archives.Count != 1)
                    {
                        throw new InvalidOperationException("Saved Linux workspace lost split panes, Chatable tab, Browser tab or Archived worktree.");
                    }

                    var encCookies = Path.Combine(store.DirectoryPath, "Browser", "session.enc");
                    var encrypted = await File.ReadAllBytesAsync(encCookies);
                    if (encrypted.Length <= 30 || encrypted.AsSpan().IndexOf("mimpli_fixture"u8) >= 0)
                        throw new InvalidOperationException($"Linux browser session cookies were empty or not AES-256-GCM encrypted (len={encrypted.Length})!");
                }
                finally
                {
                    await DesktopJourney.Close(app);
                }
            }

            // 6. Relaunch and prove encrypted HTTP-only session cookie restoration in WebKitGTK 6.0!
            using (var app = DesktopJourney.Start(application, store.DirectoryPath, extraEnv))
            {
                try
                {
                    var access = await DesktopJourney.Address(store.DirectoryPath, app);
                    var snap = await DesktopJourney.Call(access, "state", new { });
                    var sess = FindSession(snap, sessionId);
                    var tab = sess.GetProperty("chrome_tabs")[0];
                    var owner = (tab.TryGetProperty("owner_pane_id", out var op) ? op : tab.GetProperty("owner_id")).GetGuid();
                    await DesktopJourney.Call(access, "select", new { kind = "pane", id = owner });
                    var navRes = await BrowserPosix(access, owner, root.FullName, "browser_navigate", new
                    {
                        tab = tab.GetProperty("id").GetGuid(),
                        url = site.Address + "/verify"
                    });
                    await DesktopJourney.Eventually(() => Task.FromResult(site.CookieFound),
                        $"Encrypted WebKitGTK HTTP-only session cookie was not restored after restart! navRes={navRes.GetRawText()}",
                        timeoutSeconds: 8);
                }
                finally
                {
                    await DesktopJourney.Close(app);
                }
            }

            Console.WriteLine("Linux GTK4 desktop startup, 2 POSIX PTY splits, CWD inheritance, worktree archive, Chatable 'cta', WebKitGTK 6.0 MCP and AES-GCM cookie restore passed!");
        }
        finally
        {
            try { root.Delete(recursive: true); }
            catch (IOException) { Console.WriteLine("Temporary Linux desktop fixture retained: " + root.FullName); }
        }
    }

    private static JsonElement FindSession(JsonElement snap, Guid sessionId) =>
        snap.GetProperty("projects")[0].GetProperty("sessions").EnumerateArray()
            .First(s => s.GetProperty("id").GetGuid() == sessionId);

    private static async Task<JsonElement> BrowserPosix(ControlAddress access, Guid owner, string directory, string name, object args)
    {
        var resultFile = Path.Combine(directory, Guid.NewGuid().ToString("N") + ".json");
        var message = JsonSerializer.Serialize(new
        {
            jsonrpc = "2.0",
            id = 1,
            method = "tools/call",
            @params = new { name, arguments = args }
        });
        var cmd = $"printf '%s\\n' {Posix.Quote(message)} | \"$MIMPLI_CONTROL_EXE\" --config \"$MIMPLI_CONTROL_CONFIG\" browser-mcp > {Posix.Quote(resultFile)}.tmp && mv {Posix.Quote(resultFile)}.tmp {Posix.Quote(resultFile)}";
        await DesktopJourney.Send(access, owner, cmd);

        JsonElement data = default;
        await DesktopJourney.Eventually(async () =>
        {
            if (!File.Exists(resultFile)) return false;
            try
            {
                var raw = await File.ReadAllBytesAsync(resultFile);
                if (raw.Length == 0) return false;
                data = JsonSerializer.Deserialize<JsonElement>(raw);
                return data.ValueKind == JsonValueKind.Object && data.TryGetProperty("result", out _);
            }
            catch (JsonException) { return false; }
            catch (IOException) { return false; }
        }, $"WebKitGTK agent browser tool '{name}' did not answer.");
        return data.GetProperty("result");
    }
}
