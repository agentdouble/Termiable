using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using Mimpli.Windows.Control;
using Mimpli.Windows.Workspace;

internal static class DesktopJourney
{
    internal static async Task Run(string application, string? distribution)
    {
        if (!OperatingSystem.IsWindows() || !Environment.UserInteractive)
            throw new InvalidOperationException("The desktop journey requires an interactive Windows desktop.");
        var root = Directory.CreateTempSubdirectory("mimpli-desktop-");
        try
        {
            var folder = Directory.CreateDirectory(Path.Combine(root.FullName, "Project é with spaces"));
            var store = new WorkspaceStore(Path.Combine(root.FullName, "Profile"));
            store.Save(new WorkspaceState { Preferences = new() { AgentBrowser = true } });
            using var site = new BrowserFixture();
            var marker = Guid.NewGuid().ToString("N")[..12];
            using (var app = Start(application, store.DirectoryPath))
            {
                try
                {
                    var access = await Address(store.DirectoryPath, app);
                    var project = (await Call(access, "project_attach", new { path = folder.FullName })).GetProperty("id").GetGuid();
                    var terminal = await Call(access, "session_create", new { project_id = project });
                    var first = terminal.GetProperty("pane_id").GetGuid();
                    var second = (await Call(access, "terminal_split", new { pane_id = first, direction = "right" })).GetProperty("pane_id").GetGuid();
                    await ExpectOutput(access, first, $"Write-Output ('MIMPLI_DESKTOP_' + '{marker}')", $"MIMPLI_DESKTOP_{marker}");
                    await ExpectOutput(access, second, "Write-Output ('MIMPLI_OTHER_' + 'PANE')", "MIMPLI_OTHER_PANE");
                    var tab = await Browser(access, first, root.FullName, "browser_open", new { url = site.Address + "/set" });
                    using var opened = JsonDocument.Parse(tab.GetProperty("content")[0].GetProperty("text").GetString()!);
                    var tabId = opened.RootElement.GetProperty("id").GetGuid();
                    await Eventually(async () =>
                    {
                        var response = await Browser(access, first, root.FullName, "browser_read", new { tab = tabId });
                        return response.GetRawText().Contains("Mimpli browser fixture", StringComparison.Ordinal);
                    }, "The embedded browser did not render the fixture.");
                    var denial = await Browser(access, second, root.FullName, "browser_read", new { tab = tabId });
                    if (!denial.TryGetProperty("isError", out var error) || !error.GetBoolean())
                        throw new InvalidOperationException("Another pane could read the first pane's tab.");
                    var read = ReadText(await Browser(access, first, root.FullName, "browser_read", new { tab = tabId }));
                    var reference = read.GetProperty("elements").EnumerateArray()
                        .First(element => element.GetProperty("name").GetString() == "Fixture dialog").GetProperty("ref").GetString();
                    var reply = ReadText(await Browser(access, first, root.FullName, "browser_click", new { tab = tabId, @ref = reference }));
                    if (!reply.TryGetProperty("dialog", out var modal) || modal.GetProperty("message").GetString() != "mimpli-dialog")
                        throw new InvalidOperationException("The browser click did not report its JavaScript dialog.");
                    await Browser(access, first, root.FullName, "browser_dialog", new { tab = tabId, accept = true });
                    var shot = await Browser(access, first, root.FullName, "browser_screenshot", new { tab = tabId });
                    var png = Convert.FromBase64String(shot.GetProperty("content")[0].GetProperty("data").GetString()!);
                    if (png.Length < 8 || png[0] != 0x89 || !png.AsSpan(1, 3).SequenceEqual("PNG"u8))
                        throw new InvalidOperationException("The browser returned no PNG capture.");
                    await Browser(access, first, root.FullName, "browser_navigate", new { tab = tabId, url = site.Address + "/keep" });
                    await Eventually(async () =>
                    {
                        var snapshot = await Call(access, "state", new { });
                        var page = snapshot.GetProperty("projects")[0].GetProperty("sessions")[0].GetProperty("chrome_tabs")[0];
                        return page.GetProperty("url").GetString() == site.Address + "/keep";
                    }, "The browser did not finish its navigation.");
                    if (distribution is not null)
                    {
                        var wsl = await Call(access, "session_create", new { distribution });
                        var pane = wsl.GetProperty("pane_id").GetGuid();
                        await ExpectOutput(access, pane, "printf '%s_%s\\n' MIMPLI WSL2", "MIMPLI_WSL2");
                    }
                    await Call(access, "select", new { kind = "pane", id = first });
                    await Close(app);
                    var saved = store.Load().Sessions.First(session => session.Id == terminal.GetProperty("session_id").GetGuid());
                    if (saved.ActiveTab.Root.Panes().Count() != 2 || saved.BrowserTabs.Single().Id != tabId)
                        throw new InvalidOperationException("The saved workspace lost its panels or browser tab.");
                    var cookieStore = Path.Combine(store.DirectoryPath, "Browser", "session.dpapi");
                    var encrypted = await File.ReadAllBytesAsync(cookieStore);
                    if (encrypted.Length == 0 || encrypted.AsSpan().IndexOf("mimpli_fixture"u8) >= 0)
                        throw new InvalidOperationException("The browser session snapshot was not protected.");
                }
                finally { await Close(app); }
            }
            using (var app = Start(application, store.DirectoryPath))
            {
                try
                {
                    var access = await Address(store.DirectoryPath, app);
                    var state = await Call(access, "state", new { });
                    var session = state.GetProperty("projects")[0].GetProperty("sessions")[0];
                    var tab = session.GetProperty("chrome_tabs")[0];
                    var owner = tab.GetProperty("owner_pane_id").GetGuid();
                    await Call(access, "select", new { kind = "pane", id = owner });
                    await Browser(access, owner, root.FullName, "browser_navigate", new
                    {
                        tab = tab.GetProperty("id").GetGuid(), url = site.Address + "/verify"
                    });
                    await Eventually(() => Task.FromResult(site.CookieFound), "The browser session cookie was not restored.");
                }
                finally { await Close(app); }
            }
            Console.WriteLine("Desktop startup, two ConPTY panes, owned Chromium tabs and session cookie restore passed");
        }
        finally
        {
            try { root.Delete(recursive: true); }
            catch (IOException) { Console.WriteLine("Temporary desktop fixture retained: " + root.FullName); }
        }
    }

    private static Process Start(string path, string data)
    {
        var start = new ProcessStartInfo(Path.GetFullPath(path)) { UseShellExecute = false };
        start.ArgumentList.Add("--data");
        start.ArgumentList.Add(data);
        return Process.Start(start) ?? throw new InvalidOperationException("The desktop application did not start.");
    }

    private static async Task Close(Process app)
    {
        if (app.HasExited) return;
        app.CloseMainWindow();
        try { await app.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(12)); }
        catch (TimeoutException)
        {
            if (!app.HasExited) app.Kill(entireProcessTree: true);
            await app.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(5));
            throw new InvalidOperationException("The disposable desktop application did not close normally.");
        }
    }

    private static async Task<ControlAddress> Address(string directory, Process app)
    {
        ControlAddress? address = null;
        await Eventually(async () =>
        {
            if (app.HasExited) throw new InvalidOperationException("The desktop application exited during startup.");
            var path = Path.Combine(directory, "Control", "access.json");
            if (!File.Exists(path)) return false;
            address = JsonSerializer.Deserialize<ControlAddress>(await File.ReadAllBytesAsync(path), ControlWire.Json);
            return address is not null;
        }, "Mimpli did not publish a local control address.");
        return address!;
    }

    private static Task<JsonElement> Call(ControlAddress access, string action, object arguments) =>
        ControlWire.Call(access, new(access.Token, "mimpli_" + action,
            JsonSerializer.SerializeToElement(arguments, ControlWire.Json), null));

    private static async Task ExpectOutput(ControlAddress access, Guid pane, string command, string expected)
    {
        await Send(access, pane, command);
        await Eventually(async () =>
            (await Call(access, "terminal_read", new { pane_id = pane, lines = 50 })).GetProperty("text").GetString()!.Contains(expected),
            "The terminal did not return the expected marker.");
    }

    private static async Task Send(ControlAddress access, Guid pane, string command)
    {
        await Eventually(async () =>
            (await Call(access, "terminal_read", new { pane_id = pane, lines = 1 })).GetProperty("running").GetBoolean(),
            "The selected terminal did not start.");
        await Call(access, "terminal_send", new { pane_id = pane, text = command, submit = true });
    }

    private static async Task<JsonElement> Browser(ControlAddress access, Guid owner, string directory, string name, object args)
    {
        var result = Path.Combine(directory, Guid.NewGuid().ToString("N") + ".json");
        var message = JsonSerializer.Serialize(new { jsonrpc = "2.0", id = 1, method = "tools/call", @params = new { name, arguments = args } });
        await Send(access, owner, "$answer = " + Quote(message) + " | & $env:MIMPLI_CONTROL_EXE browser-mcp; " +
            "[IO.File]::WriteAllText(" + Quote(result) + ",[string]$answer)");
        JsonElement data = default;
        await Eventually(async () =>
        {
            if (!File.Exists(result)) return false;
            try
            {
                data = JsonSerializer.Deserialize<JsonElement>(await File.ReadAllBytesAsync(result));
                return data.ValueKind == JsonValueKind.Object;
            }
            catch (JsonException) { return false; }
        }, "The agent browser did not answer.");
        return data.GetProperty("result");
    }

    private static string Quote(string value) => "'" + value.Replace("'", "''") + "'";

    private static JsonElement ReadText(JsonElement response) =>
        JsonSerializer.Deserialize<JsonElement>(response.GetProperty("content")[0].GetProperty("text").GetString()!);

    private static async Task Eventually(Func<Task<bool>> condition, string failure)
    {
        var deadline = Stopwatch.StartNew();
        while (deadline.Elapsed < TimeSpan.FromSeconds(30))
        {
            if (await condition()) return;
            await Task.Delay(150);
        }
        throw new TimeoutException(failure);
    }

    private sealed class BrowserFixture : IDisposable
    {
        private readonly TcpListener listener = new(IPAddress.Loopback, 0);
        private readonly CancellationTokenSource stop = new();
        private volatile bool found;
        internal bool CookieFound => found;
        internal string Address { get; }

        internal BrowserFixture()
        {
            listener.Start();
            Address = $"http://127.0.0.1:{((IPEndPoint)listener.LocalEndpoint).Port}";
            _ = Serve();
        }

        private async Task Serve()
        {
            try
            {
                while (!stop.IsCancellationRequested)
                {
                    using var request = await listener.AcceptTcpClientAsync(stop.Token);
                    if (!stop.IsCancellationRequested) await Respond(request);
                }
            }
            catch (Exception error) when (error is IOException or SocketException or OperationCanceledException) { }
        }

        private async Task Respond(TcpClient request)
        {
            await using var stream = request.GetStream();
            using var reader = new StreamReader(stream, Encoding.ASCII, leaveOpen: true);
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop.Token);
            timeout.CancelAfter(TimeSpan.FromSeconds(4));
            var line = await reader.ReadLineAsync(timeout.Token) ?? "";
            var verify = line.StartsWith("GET /verify ");
            var set = line.StartsWith("GET /set ");
            while (await reader.ReadLineAsync(timeout.Token) is { Length: > 0 } header)
                if (verify && header.StartsWith("Cookie:", StringComparison.OrdinalIgnoreCase) && header.Contains("mimpli_fixture=session"))
                    found = true;
            var body = "<!doctype html><title>Mimpli fixture</title><h1>Mimpli browser fixture</h1>" +
                "<button type='button' onclick=\"alert('mimpli-dialog')\">Fixture dialog</button>";
            var response = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html; charset=utf-8\r\n" +
                (set ? "Set-Cookie: mimpli_fixture=session; Path=/; HttpOnly; SameSite=Lax\r\n" : "") +
                $"Content-Length: {Encoding.UTF8.GetByteCount(body)}\r\n\r\n{body}";
            await stream.WriteAsync(Encoding.UTF8.GetBytes(response), timeout.Token);
        }

        public void Dispose()
        {
            stop.Cancel();
            listener.Stop();
            stop.Dispose();
        }
    }
}
