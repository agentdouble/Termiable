using System.Text.Json;
using Termiable.Core.Control;

internal sealed class Commands(string configuration)
{
    private const string UsageText =
        "Usage: Mimpli.Control [--dev|--prod|--config PATH] state [spaces|projects [SPACE_UUID]|sessions [PROJECT_UUID]|panes SESSION_UUID|kanban [PROJECT_UUID]|--full] | tools [ACTION|--full] | call ACTION [JSON] | skills | mcp";

    private async Task<JsonElement> Call(string tool, JsonElement arguments, bool browser = false)
    {
        ToolSchemas.Validate(browser ? ToolSchemas.Browser : ToolSchemas.Control, tool, arguments);
        ControlAddress address;
        try
        {
            address = JsonSerializer.Deserialize<ControlAddress>(await File.ReadAllBytesAsync(configuration), ControlWire.Json) ??
                throw new InvalidDataException("Termiable control registration is invalid.");
        }
        catch (IOException)
        {
            throw new InvalidOperationException("Open the selected Termiable app to use its local control.");
        }

        var token = address.Token;
        Guid? pane = null;
        if (browser)
        {
            token = Environment.GetEnvironmentVariable("MIMPLI_BROWSER_TOKEN") ?? "";
            if (!Guid.TryParse(Environment.GetEnvironmentVariable("MIMPLI_PANE_ID"), out var id) || token.Length != 64)
                throw new InvalidOperationException("Open the agent from a Termiable terminal with Agent Browser enabled.");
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
            ["state", "kanban"] => await Call("mimpli_kanban_list", ControlWire.Empty),
            ["state", "kanban", var projectId] => await CallKanbanForProject(projectId),
            ["state", .. var query] => View(await Call("mimpli_state", ControlWire.Empty), query),
            ["skills"] => SkillStatus(),
            _ => throw new InvalidOperationException(UsageText)
        };
    }

    private Task<JsonElement> CallKanbanForProject(string projectId)
    {
        if (!Guid.TryParse(projectId, out _))
            throw new InvalidOperationException("Use an exact UUID returned by mimpli state.");

        var args = JsonSerializer.SerializeToElement(new { project_id = projectId }, ControlWire.Json);
        return Call("mimpli_kanban_list", args);
    }

    private static string Name(string name) =>
        name.StartsWith("mimpli_", StringComparison.Ordinal) ? name : "mimpli_" + name;

    private object SkillStatus()
    {
        var controlDir = Path.GetDirectoryName(configuration);
        var root = controlDir is not null ? Path.GetDirectoryName(controlDir) : null;
        var path = root is not null
            ? Path.Combine(root, "Control", "skills.json")
            : Path.Combine(controlDir ?? ".", "skills.json");
        return File.Exists(path)
            ? JsonSerializer.Deserialize<JsonElement>(File.ReadAllBytes(path))
            : new { skills = Array.Empty<object>() };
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
            if (response is not null)
                await Console.Out.WriteLineAsync(JsonSerializer.Serialize(response, ControlWire.Json));
        }
    }

    private async Task<object?> Rpc(JsonElement request, bool browser)
    {
        if (request.ValueKind != JsonValueKind.Object || !request.TryGetProperty("id", out var id))
            return null;
        id = id.Clone();
        if (!request.TryGetProperty("method", out var method) || method.ValueKind != JsonValueKind.String)
            return new { jsonrpc = "2.0", id, error = new { code = -32600, message = "Invalid request." } };

        request.TryGetProperty("params", out var parameters);
        object result;
        switch (method.GetString())
        {
            case "initialize":
                var version = parameters.ValueKind == JsonValueKind.Object &&
                              parameters.TryGetProperty("protocolVersion", out var key) &&
                              key.ValueKind == JsonValueKind.String
                    ? key.GetString()
                    : null;
                var protocol = version is "2024-11-05" or "2025-03-26" or "2025-06-18" ? version : "2025-06-18";
                result = new
                {
                    protocolVersion = protocol,
                    capabilities = new { tools = ControlWire.Empty },
                    serverInfo = new { name = browser ? "mimpli_browser" : "mimpli", version = "1.0.0" },
                    instructions = browser
                        ? "Use references from browser_read. Tools only act on your Termiable tabs. Handle private fields with the user."
                        : "Use exact identifiers from mimpli_state. Terminal input delivery does not confirm a command's execution."
                };
                break;
            case "ping":
                result = ControlWire.Empty;
                break;
            case "tools/list":
                result = new { tools = browser ? ToolSchemas.Browser : ToolSchemas.Control };
                break;
            case "tools/call":
                try
                {
                    var name = parameters.GetProperty("name").GetString()!;
                    var arguments = parameters.TryGetProperty("arguments", out var value) ? value : ControlWire.Empty;
                    var output = await Call(name, arguments, browser);
                    result = browser
                        ? output
                        : new
                        {
                            content = new[] { new { type = "text", text = output.GetRawText() } },
                            structuredContent = output
                        };
                }
                catch (Exception error)
                {
                    var message = error is OperationCanceledException or TimeoutException
                        ? "Termiable did not respond. Read state before retrying an action."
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
        var sessions = loose
            .Select(s => (Session: s, ProjectId: GetOptionalString(s, "project_id")))
            .Concat(projects.SelectMany(project =>
            {
                var projId = GetOptionalString(project, "id");
                return Items(project, "sessions").Select(s => (Session: s, ProjectId: GetOptionalString(s, "project_id") ?? projId));
            }))
            .ToArray();

        switch (query)
        {
            case ["--full"]:
                return state;

            case [] or ["summary"]:
            {
                var summary = Pick(
                    state,
                    "app",
                    "channel",
                    "revision",
                    "view",
                    "active_connection_id",
                    "selection",
                    "projects_root",
                    "kanban_file",
                    "kanban_count",
                    "connections");

                summary.TryAdd("view", "projects");
                summary.TryAdd("active_connection_id", null);
                summary.TryAdd("kanban_file", null);
                summary.TryAdd("kanban_count", 0);
                summary["spaces"] = spaces.Select(SummarizeSpace).ToArray();
                summary["projects"] = projects.Select(SummarizeProject).ToArray();
                summary["session_count"] = sessions.Length;
                summary["root_session_count"] = loose.Length;
                summary["chatable_tabs"] = sessions
                    .SelectMany(entry => Items(entry.Session, "chatable_tabs"))
                    .ToArray();
                summary["git_diff"] = sessions
                    .Where(entry => HasOpenFeature(entry.Session, "git_diff"))
                    .Select(entry => new
                    {
                        session_id = GetOptionalString(entry.Session, "id"),
                        git_diff = GetPropertyOrNull(entry.Session, "git_diff")
                    })
                    .ToArray();
                return summary;
            }

            case ["spaces"]:
                return new { spaces = spaces.Select(SummarizeSpace).ToArray() };

            case ["projects"]:
                return new { projects = projects.Select(SummarizeProject).ToArray() };

            case ["projects", var spaceId]:
                EnsureValidUuid(spaceId);
                return new
                {
                    projects = projects
                        .Where(project => Equal(project, "space_id", spaceId))
                        .Select(SummarizeProject)
                        .ToArray()
                };

            case ["sessions"]:
                return new { sessions = sessions.Select(entry => SummarizeSession(entry.Session, entry.ProjectId)).ToArray() };

            case ["sessions", var projectId]:
                EnsureValidUuid(projectId);
                return new
                {
                    sessions = sessions
                        .Where(entry => GuidEquals(entry.ProjectId, projectId))
                        .Select(entry => SummarizeSession(entry.Session, entry.ProjectId))
                        .ToArray()
                };

            case ["panes", var sessionId]:
            {
                EnsureValidUuid(sessionId);
                var chosenEntry = sessions.FirstOrDefault(entry => Equal(entry.Session, "id", sessionId));
                if (chosenEntry.Session.ValueKind != JsonValueKind.Object)
                    throw new InvalidOperationException("Unknown session. Run state sessions.");

                var chosen = chosenEntry.Session;
                var paneState = Pick(
                    chosen,
                    "id",
                    "name",
                    "title",
                    "open",
                    "selected_tab_id",
                    "chrome_tabs",
                    "chatable_tabs",
                    "file_explorer",
                    "git_diff",
                    "dock_groups");
                paneState.TryAdd("chatable_tabs", Array.Empty<object>());
                paneState.TryAdd("git_diff", null);
                paneState["panes"] = Items(chosen, "tabs").SelectMany(tab =>
                {
                    var tabId = GetOptionalString(tab, "id");
                    return Items(tab, "panes").Select(pane =>
                    {
                        var dict = Pick(pane, "id", "tab_id", "state", "running", "focused", "agent", "directory");
                        if (!dict.ContainsKey("tab_id") && tabId is not null)
                            dict["tab_id"] = tabId;
                        return dict;
                    });
                }).ToArray();
                return paneState;
            }

            default:
                throw new InvalidOperationException("Use state [spaces|projects [SPACE_UUID]|sessions [PROJECT_UUID]|panes SESSION_UUID|kanban [PROJECT_UUID]|--full].");
        }
    }

    private static Dictionary<string, object?> SummarizeSpace(JsonElement space) =>
        Pick(space, "id", "name", "connection_id", "distribution", "expanded");

    private static Dictionary<string, object?> SummarizeProject(JsonElement project)
    {
        var projectSessions = Items(project, "sessions");
        var summary = Pick(project, "id", "name", "path", "space_id", "connection_id", "distribution", "archived", "expanded");
        summary["session_count"] = projectSessions.Length;
        return summary;
    }

    private static Dictionary<string, object?> SummarizeSession(JsonElement session, string? fallbackProjectId)
    {
        var summary = Pick(
            session,
            "id",
            "name",
            "title",
            "project_id",
            "space_id",
            "connection_id",
            "distribution",
            "directory",
            "open",
            "chatable_tabs",
            "git_diff");
        if (!summary.ContainsKey("project_id") && fallbackProjectId is not null)
            summary["project_id"] = fallbackProjectId;
        summary.TryAdd("chatable_tabs", Array.Empty<object>());
        summary.TryAdd("git_diff", null);
        return summary;
    }

    private static void EnsureValidUuid(string raw)
    {
        if (!Guid.TryParse(raw, out _))
            throw new InvalidOperationException("Use an exact UUID returned by mimpli state.");
    }

    private static bool Equal(JsonElement element, string key, string id) =>
        element.ValueKind == JsonValueKind.Object &&
        element.TryGetProperty(key, out var value) &&
        value.ValueKind == JsonValueKind.String &&
        GuidEquals(value.GetString(), id);

    private static bool GuidEquals(string? left, string? right) =>
        Guid.TryParse(left, out var a) && Guid.TryParse(right, out var b) && a == b;

    private static string? GetOptionalString(JsonElement element, string key) =>
        element.ValueKind == JsonValueKind.Object &&
        element.TryGetProperty(key, out var value) &&
        value.ValueKind == JsonValueKind.String
            ? value.GetString()
            : null;

    private static object? GetPropertyOrNull(JsonElement element, string key) =>
        element.ValueKind == JsonValueKind.Object &&
        element.TryGetProperty(key, out var value) &&
        value.ValueKind != JsonValueKind.Null &&
        value.ValueKind != JsonValueKind.Undefined
            ? value
            : null;

    private static bool HasOpenFeature(JsonElement session, string key) =>
        session.ValueKind == JsonValueKind.Object &&
        session.TryGetProperty(key, out var value) &&
        value.ValueKind == JsonValueKind.Object;

    private static JsonElement[] Items(JsonElement objectValue, string key) =>
        objectValue.ValueKind == JsonValueKind.Object &&
        objectValue.TryGetProperty(key, out var values) &&
        values.ValueKind == JsonValueKind.Array
            ? values.EnumerateArray().ToArray()
            : [];

    private static Dictionary<string, object?> Pick(JsonElement from, params string[] keys)
    {
        var result = new Dictionary<string, object?>(StringComparer.Ordinal);
        if (from.ValueKind != JsonValueKind.Object)
            return result;

        foreach (var key in keys)
        {
            if (from.TryGetProperty(key, out var val))
                result[key] = val.ValueKind == JsonValueKind.Null ? null : (object?)val;
        }
        return result;
    }
}
