using System.Text.Json;
using Mimpli.Windows.Control;

internal sealed class Commands(string configuration)
{
    private async Task<JsonElement> Call(string tool, JsonElement arguments, bool browser = false)
    {
        ToolSchemas.Validate(browser ? ToolSchemas.Browser : ToolSchemas.Control, tool, arguments);
        ControlAddress address;
        try
        {
            address = JsonSerializer.Deserialize<ControlAddress>(await File.ReadAllBytesAsync(configuration), ControlWire.Json) ??
                throw new InvalidDataException("Mimpli control registration is invalid.");
        }
        catch (IOException) { throw new InvalidOperationException("Open the selected Mimpli app to use its local control."); }
        var token = address.Token;
        Guid? pane = null;
        if (browser)
        {
            token = Environment.GetEnvironmentVariable("MIMPLI_BROWSER_TOKEN") ?? "";
            if (!Guid.TryParse(Environment.GetEnvironmentVariable("MIMPLI_PANE_ID"), out var id) || token.Length != 64)
                throw new InvalidOperationException("Open the agent from a Mimpli terminal with Agent Browser enabled.");
            pane = id;
        }
        return await ControlWire.Call(address, new(token, tool, arguments, pane));
    }

    internal async Task<object> Run(string[] arguments)
    {
        return arguments switch
        {
            ["tools"] => new { tools = ToolSchemas.Control.EnumerateArray().Select(tool => tool.GetProperty("name").GetString()![7..]) },
            ["tools", "--full"] => new { tools = ToolSchemas.Control },
            ["tools", var name] => ToolSchemas.Find(ToolSchemas.Control, Name(name)),
            ["call", var name] => await Call(Name(name), ControlWire.Empty),
            ["call", var name, var json] => await Call(Name(name), JsonSerializer.Deserialize<JsonElement>(json)),
            ["state", .. var query] => View(await Call("mimpli_state", ControlWire.Empty), query),
            ["skills"] => SkillStatus(),
            _ => throw new InvalidOperationException("Usage: Mimpli.Control [--dev|--prod|--config PATH] state|tools|call|skills|mcp")
        };
    }

    private static string Name(string name) => name.StartsWith("mimpli_", StringComparison.Ordinal) ? name : "mimpli_" + name;

    private object SkillStatus()
    {
        var root = Path.GetDirectoryName(Path.GetDirectoryName(configuration))!;
        var path = Path.Combine(root, "Control", "skills.json");
        return File.Exists(path) ? JsonSerializer.Deserialize<JsonElement>(File.ReadAllBytes(path)) : new { skills = Array.Empty<object>() };
    }

    internal async Task Mcp(bool browser)
    {
        while (await Console.In.ReadLineAsync() is { } line)
        {
            object? response;
            try
            {
                if (line.Length > 1024 * 1024) throw new JsonException();
                using var message = JsonDocument.Parse(line);
                response = await Rpc(message.RootElement, browser);
            }
            catch (JsonException)
            {
                response = new { jsonrpc = "2.0", id = (object?)null, error = new { code = -32700, message = "Invalid JSON-RPC message." } };
            }
            if (response is not null) await Console.Out.WriteLineAsync(JsonSerializer.Serialize(response, ControlWire.Json));
        }
    }

    private async Task<object?> Rpc(JsonElement request, bool browser)
    {
        if (request.ValueKind != JsonValueKind.Object || !request.TryGetProperty("id", out var id)) return null;
        id = id.Clone();
        if (!request.TryGetProperty("method", out var method) || method.ValueKind != JsonValueKind.String)
            return new { jsonrpc = "2.0", id, error = new { code = -32600, message = "Invalid request." } };
        request.TryGetProperty("params", out var parameters);
        object result;
        switch (method.GetString())
        {
            case "initialize":
                var version = parameters.ValueKind == JsonValueKind.Object && parameters.TryGetProperty("protocolVersion", out var key) &&
                    key.ValueKind == JsonValueKind.String ? key.GetString() : null;
                var protocol = version is "2024-11-05" or "2025-03-26" or "2025-06-18" ? version : "2025-06-18";
                result = new
                {
                    protocolVersion = protocol, capabilities = new { tools = ControlWire.Empty },
                    serverInfo = new { name = browser ? "mimpli_browser" : "mimpli", version = "1.0.0" },
                    instructions = browser
                        ? "Use references from browser_read. Tools only act on your Mimpli tabs. Handle private fields with the user."
                        : "Use exact identifiers from mimpli_state. Terminal input delivery does not confirm a command's execution."
                };
                break;
            case "ping": result = ControlWire.Empty; break;
            case "tools/list": result = new { tools = browser ? ToolSchemas.Browser : ToolSchemas.Control }; break;
            case "tools/call":
                try
                {
                    var name = parameters.GetProperty("name").GetString()!;
                    var arguments = parameters.TryGetProperty("arguments", out var value) ? value : ControlWire.Empty;
                    var output = await Call(name, arguments, browser);
                    result = browser ? output : new { content = new[] { new { type = "text", text = output.GetRawText() } }, structuredContent = output };
                }
                catch (Exception error)
                {
                    var message = error is OperationCanceledException or TimeoutException
                        ? "Mimpli did not respond. Read state before retrying an action."
                        : error.GetBaseException().Message;
                    result = new { isError = true, content = new[] { new { type = "text", text = message } } };
                }
                break;
            default:
                return new { jsonrpc = "2.0", id, error = new { code = -32601, message = "Method not found." } };
        }
        return new { jsonrpc = "2.0", id, result };
    }

    private static object View(JsonElement state, string[] query)
    {
        var spaces = Items(state, "spaces");
        var projects = Items(state, "projects");
        var loose = Items(state, "sessions");
        var sessions = loose.Concat(projects.SelectMany(project => Items(project, "sessions"))).ToArray();
        switch (query)
        {
            case ["--full"]: return state;
            case [] or ["summary"]:
                return new { app = state.GetProperty("app"), channel = state.GetProperty("channel"),
                    selection = state.GetProperty("selection"), connections = state.GetProperty("connections"), spaces,
                    projects = projects.Select(SummarizeProject), session_count = sessions.Length, root_session_count = loose.Length };
            case ["spaces"]: return new { spaces };
            case ["projects"]: return new { projects = projects.Select(SummarizeProject) };
            case ["projects", var space]: return new { projects = projects.Where(project => Equal(project, "space_id", space)).Select(SummarizeProject) };
            case ["sessions"]: return new { sessions = sessions.Select(SummarizeSession) };
            case ["sessions", var project]: return new { sessions = sessions.Where(session => Equal(session, "project_id", project)).Select(SummarizeSession) };
            case ["panes", var id]:
                var chosen = sessions.FirstOrDefault(session => Equal(session, "id", id));
                if (chosen.ValueKind != JsonValueKind.Object) throw new InvalidOperationException("Unknown session. Run state sessions.");
                var paneState = Pick(chosen, "id", "name", "open", "selected_tab_id", "chrome_tabs", "file_explorer", "dock_groups");
                paneState["panes"] = Items(chosen, "tabs").SelectMany(tab => Items(tab, "panes")).ToArray();
                return paneState;
            default: throw new InvalidOperationException("Use state [spaces|projects|sessions|panes ID|--full].");
        }
    }

    private static Dictionary<string, object?> SummarizeProject(JsonElement project)
    {
        var summary = Pick(project, "id", "name", "path", "space_id", "connection_id", "distribution");
        summary["session_count"] = Items(project, "sessions").Length;
        return summary;
    }

    private static Dictionary<string, object?> SummarizeSession(JsonElement session) =>
        Pick(session, "id", "name", "title", "project_id", "space_id", "connection_id", "distribution", "directory", "open");

    private static bool Equal(JsonElement element, string key, string id) =>
        Guid.TryParse(id, out var a) && element.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String &&
        Guid.TryParse(value.GetString(), out var b) && a == b;

    private static JsonElement[] Items(JsonElement objectValue, string key) =>
        objectValue.TryGetProperty(key, out var values) && values.ValueKind == JsonValueKind.Array ? values.EnumerateArray().ToArray() : [];

    private static Dictionary<string, object?> Pick(JsonElement from, params string[] keys) =>
        from.EnumerateObject().Where(pair => keys.Contains(pair.Name)).ToDictionary(pair => pair.Name, pair => (object?)pair.Value);
}
