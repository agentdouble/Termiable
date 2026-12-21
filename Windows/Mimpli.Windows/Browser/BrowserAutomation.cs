using System.Text.Json;
using Termiable.Core.Control;

namespace Mimpli.Windows.Browser;

internal static class BrowserAutomation
{
    private static readonly Lazy<string> Page = new(() => ToolSchemas.LoadBrowserScript("page.js"));
    private static readonly Lazy<string> Cursor = new(() => ToolSchemas.LoadBrowserScript("cursor.js"));
    private static readonly Lazy<string> Popups = new(() => ToolSchemas.LoadBrowserScript("popups.js"));

    internal static string PopupsScript => Popups.Value;

    private static readonly IReadOnlyDictionary<string, int> Keys = new Dictionary<string, int>
    {
        ["Enter"] = 13, ["Tab"] = 9, ["Escape"] = 27, ["Backspace"] = 8,
        ["ArrowUp"] = 38, ["ArrowDown"] = 40, ["ArrowLeft"] = 37, ["ArrowRight"] = 39,
        ["Home"] = 36, ["End"] = 35, ["PageUp"] = 33, ["PageDown"] = 34
    };

    private sealed class DialogInterrupted : Exception { }

    internal static async Task<object> Act(
        BrowserPane pane,
        string tool,
        JsonElement args,
        Action authorize,
        CancellationToken cancellation)
    {
        await pane.Operations.WaitAsync(cancellation);
        try
        {
            authorize();
            var core = await pane.Open().WaitAsync(cancellation);
            authorize();

            if (pane.IsBlockedBlankPopup && tool != "browser_dialog")
                throw new InvalidOperationException("This popup is restricted until it loads the authorized origin.");

            if (pane.BlockedDestinationOrigin is { } blockedOrigin)
                return Text(new { blocked_origin = blockedOrigin, next = "Ask the user to approve cross-origin navigation in Termiable's browser banner." });

            if (tool != "browser_dialog" && pane.PendingDialog is not null)
                return Pending(pane);

            var revision = pane.NavigationRevision;
            void Recheck()
            {
                cancellation.ThrowIfCancellationRequested();
                authorize();
                if (revision != pane.NavigationRevision)
                    throw new InvalidOperationException("The page changed. Read it again before interacting.");
            }

            async Task<JsonElement> Cdp(string method, object parameters, bool mayNavigate = false)
            {
                Recheck();
                if (pane.PendingDialog is not null) throw new DialogInterrupted();
                var opened = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                void Opened() => opened.TrySetResult();
                pane.DialogOpened += Opened;
                string json;
                try
                {
                    var operation = core.CallDevToolsProtocolMethodAsync(method, JsonSerializer.Serialize(parameters, ControlWire.Json));
                    if (await Task.WhenAny(operation, opened.Task).WaitAsync(cancellation) == opened.Task)
                    {
                        _ = operation.ContinueWith(task => { _ = task.Exception; }, TaskScheduler.Default);
                        throw new DialogInterrupted();
                    }
                    json = await operation;
                }
                finally
                {
                    pane.DialogOpened -= Opened;
                }
                if (!mayNavigate) Recheck();
                else authorize();
                return JsonSerializer.Deserialize<JsonElement>(json);
            }

            if (tool is "browser_click" or "browser_fill" or "browser_key")
            {
                try
                {
                    await Cdp("Runtime.evaluate", new
                    {
                        expression = Popups.Value + ";globalThis.__termishManualBrowsing = false;",
                        returnByValue = true
                    });
                }
                catch
                {
                    // Main-world popup guard best-effort before user-like input.
                }
            }

            switch (tool)
            {
                case "browser_dialog":
                    if (pane.Dialog is not { } dialog)
                        throw new InvalidOperationException("There is no pending dialog.");
                    dialog(args.GetProperty("accept").GetBoolean(), null);
                    return Text(new { handled = true });

                case "browser_navigate":
                    await pane.Navigate(args.GetProperty("url").GetString()!);
                    authorize();
                    if (pane.BlockedDestinationOrigin is { } navBlocked)
                        return Text(new { blocked_origin = navBlocked, next = "Cross-origin navigation requires user approval in Termiable." });
                    return Text(new { url = args.GetProperty("url").GetString() });

                case "browser_key":
                    await Cdp("Emulation.setFocusEmulationEnabled", new { enabled = true });
                    var key = args.GetProperty("key").GetString()!;
                    await Cdp("Input.dispatchKeyEvent", key == "Enter"
                        ? (object)new { type = "keyDown", key, code = key, windowsVirtualKeyCode = Keys[key], text = "\r" }
                        : new { type = "keyDown", key, code = key, windowsVirtualKeyCode = Keys[key] }, mayNavigate: true);
                    if (pane.NavigationRevision == revision)
                        await Cdp("Input.dispatchKeyEvent", new { type = "keyUp", key, code = key, windowsVirtualKeyCode = Keys[key] }, mayNavigate: true);
                    return Text(new { pressed = key });

                case "browser_screenshot":
                    var image = await Cdp("Page.captureScreenshot", new { format = "png", captureBeyondViewport = false });
                    return new { content = new[] { new { type = "image", mimeType = "image/png", data = image.GetProperty("data").GetString() } } };
            }

            await Cdp("Emulation.setFocusEmulationEnabled", new { enabled = true });

            var tree = await Cdp("Page.getFrameTree", ControlWire.Empty);
            var frameId = tree.GetProperty("frameTree").GetProperty("frame").GetProperty("id").GetString();
            var world = await Cdp("Page.createIsolatedWorld", new { frameId, worldName = "Mimpli" });
            var contextId = world.GetProperty("executionContextId").GetInt32();

            async Task<JsonElement> Evaluate(string expression)
            {
                var response = await Cdp("Runtime.evaluate", new { expression, awaitPromise = true, returnByValue = true, contextId });
                if (response.TryGetProperty("exceptionDetails", out _))
                    throw new InvalidOperationException("The page or element changed, or this field requires the user.");
                return response.GetProperty("result").TryGetProperty("value", out var value) ? value : default;
            }

            await Evaluate(Page.Value);
            switch (tool)
            {
                case "browser_read":
                    return Text(await Evaluate("__termishPage.read()"));

                case "browser_fill":
                    var fillArgs = JsonSerializer.Serialize(new[] { args.GetProperty("ref").GetString(), args.GetProperty("value").GetString(), null });
                    return Text(await Evaluate($"__termishPage.fill(...{fillArgs})"));

                case "browser_click":
                    var reference = args.GetProperty("ref").GetString();
                    var argument = JsonSerializer.Serialize(reference);
                    var point = await Evaluate($"__termishPage.point({argument},null)");
                    var x = point.GetProperty("x").GetDouble();
                    var y = point.GetProperty("y").GetDouble();
                    try
                    {
                        await Evaluate(Cursor.Value);
                        await Evaluate($"__mimpliAgentPointer.show(...{JsonSerializer.Serialize(new[] { x, y })})");
                    }
                    catch (InvalidOperationException)
                    {
                        Recheck();
                    }
                    await Cdp("Input.dispatchMouseEvent", new { type = "mouseMoved", x, y });
                    await Cdp("Input.dispatchMouseEvent", new { type = "mousePressed", x, y, button = "left", clickCount = 1 });
                    await Cdp("Input.dispatchMouseEvent", new { type = "mouseReleased", x, y, button = "left", clickCount = 1 }, mayNavigate: true);
                    return Text(new { clicked = reference });

                case "browser_scroll":
                    var direction = args.GetProperty("direction").GetString();
                    var vector = direction switch
                    {
                        "left" => "[-600,0]",
                        "right" => "[600,0]",
                        "up" => "[0,-600]",
                        _ => "[0,600]"
                    };
                    await Evaluate($"scrollBy(...{vector});true");
                    return Text(new { scrolled = direction });

                default:
                    throw new InvalidOperationException("Unknown browser operation.");
            }
        }
        catch (DialogInterrupted)
        {
            authorize();
            return Pending(pane);
        }
        finally
        {
            pane.Operations.Release();
        }
    }

    internal static async Task<object> PerformBrokerLogin(
        BrowserPane pane,
        string accountId,
        Action authorize,
        CancellationToken cancellation)
    {
        await pane.Operations.WaitAsync(cancellation);
        try
        {
            authorize();
            var core = await pane.Open().WaitAsync(cancellation);
            authorize();

            var currentUrl = core.Source;
            var origin = BrowserPane.TryGetOrigin(currentUrl)
                ?? throw new InvalidOperationException("Open the target HTTPS/HTTP origin before calling browser_login.");

            var brokerReply = await PasswordBrokerClient.SendAsync(
                "login",
                new { account = accountId, origin, url = currentUrl },
                cancellation);

            pane.PinAuthorizedOrigin(origin, inheritBlankLock: false);

            if (brokerReply.TryGetProperty("script", out var scriptEl) &&
                scriptEl.ValueKind == JsonValueKind.String &&
                !string.IsNullOrWhiteSpace(scriptEl.GetString()))
            {
                var treeJson = await core.CallDevToolsProtocolMethodAsync("Page.getFrameTree", "{}");
                var tree = JsonSerializer.Deserialize<JsonElement>(treeJson);
                var frameId = tree.GetProperty("frameTree").GetProperty("frame").GetProperty("id").GetString();
                var worldJson = await core.CallDevToolsProtocolMethodAsync(
                    "Page.createIsolatedWorld",
                    JsonSerializer.Serialize(new { frameId, worldName = "MimpliPasswords" }, ControlWire.Json));
                var contextId = JsonSerializer.Deserialize<JsonElement>(worldJson).GetProperty("executionContextId").GetInt32();

                var evalJson = await core.CallDevToolsProtocolMethodAsync(
                    "Runtime.evaluate",
                    JsonSerializer.Serialize(new
                    {
                        expression = scriptEl.GetString(),
                        awaitPromise = true,
                        returnByValue = true,
                        contextId
                    }, ControlWire.Json));
                var evalResult = JsonSerializer.Deserialize<JsonElement>(evalJson);
                if (evalResult.TryGetProperty("exceptionDetails", out _))
                    throw new InvalidOperationException("Password for Agents could not submit credentials on this form.");
            }

            if (pane.BlockedDestinationOrigin is { } blocked)
            {
                return Text(new
                {
                    submitted = true,
                    origin,
                    blocked_origin = blocked,
                    next = "Sign-in redirected off-origin. Ask the user to approve navigation in Termiable."
                });
            }

            return Text(new { submitted = true, origin });
        }
        finally
        {
            pane.Operations.Release();
        }
    }

    private static object Pending(BrowserPane pane) =>
        Text(new { dialog = pane.PendingDialog, next = "Use browser_dialog to accept or dismiss this dialog." });

    internal static object Text(object value) => new
    {
        content = new[] { new { type = "text", text = JsonSerializer.Serialize(value, ControlWire.Json) } }
    };
}
