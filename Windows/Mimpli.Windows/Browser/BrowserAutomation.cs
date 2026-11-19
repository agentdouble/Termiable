using System.IO;
using System.Reflection;
using System.Text.Json;
using Microsoft.Web.WebView2.Core;
using Mimpli.Windows.Control;

namespace Mimpli.Windows.Browser;

internal static class BrowserAutomation
{
    private static readonly Lazy<string> Page = new(() => ReadResource("page"));
    private static readonly Lazy<string> Cursor = new(() => ReadResource("cursor"));
    private static readonly IReadOnlyDictionary<string, int> Keys = new Dictionary<string, int>
    {
        ["Enter"] = 13, ["Tab"] = 9, ["Escape"] = 27, ["Backspace"] = 8,
        ["ArrowUp"] = 38, ["ArrowDown"] = 40, ["ArrowLeft"] = 37, ["ArrowRight"] = 39,
        ["Home"] = 36, ["End"] = 35, ["PageUp"] = 33, ["PageDown"] = 34
    };
    private sealed class DialogInterrupted : Exception { }

    internal static async Task<object> Act(BrowserPane pane, string tool, JsonElement args,
        Action authorize, CancellationToken cancellation)
    {
        await pane.Operations.WaitAsync(cancellation);
        try
        {
            authorize();
            var core = await pane.Open().WaitAsync(cancellation);
            authorize();
            if (tool != "browser_dialog" && pane.PendingDialog is not null) return Pending(pane);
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
                finally { pane.DialogOpened -= Opened; }
                if (!mayNavigate) Recheck();
                else authorize();
                return JsonSerializer.Deserialize<JsonElement>(json);
            }

            switch (tool)
            {
                case "browser_dialog":
                    if (pane.Dialog is not { } dialog) throw new InvalidOperationException("There is no pending dialog.");
                    dialog(args.GetProperty("accept").GetBoolean(), null);
                    return Text(new { handled = true });
                case "browser_navigate":
                    await pane.Navigate(args.GetProperty("url").GetString()!);
                    authorize();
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
                    catch (InvalidOperationException) { Recheck(); }
                    await Cdp("Input.dispatchMouseEvent", new { type = "mouseMoved", x, y });
                    await Cdp("Input.dispatchMouseEvent", new { type = "mousePressed", x, y, button = "left", clickCount = 1 });
                    await Cdp("Input.dispatchMouseEvent", new { type = "mouseReleased", x, y, button = "left", clickCount = 1 }, mayNavigate: true);
                    return Text(new { clicked = reference });
                case "browser_scroll":
                    var direction = args.GetProperty("direction").GetString();
                    var vector = direction switch
                    {
                        "left" => "[-600,0]", "right" => "[600,0]", "up" => "[0,-600]", _ => "[0,600]"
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
        finally { pane.Operations.Release(); }
    }

    private static object Pending(BrowserPane pane) =>
        Text(new { dialog = pane.PendingDialog, next = "Use browser_dialog to accept or dismiss this dialog." });

    internal static object Text(object value) => new
    {
        content = new[] { new { type = "text", text = JsonSerializer.Serialize(value, ControlWire.Json) } }
    };

    private static string ReadResource(string name)
    {
        using var reader = new StreamReader(Assembly.GetExecutingAssembly().GetManifestResourceStream($"Mimpli.Browser.{name}.js")!);
        return reader.ReadToEnd();
    }
}
