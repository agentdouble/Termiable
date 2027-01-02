using System.Net;
using System.Net.Sockets;
using System.Text.Json;
using System.Text.Json.Nodes;
using Termiable.Core.Chatable;
using Termiable.Core.Control;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;
using Xunit;

namespace Termiable.Core.Tests;

/// <summary>A Factory Studio with a board in memory, on a port of its own: tests never reach the real application.</summary>
internal sealed class FactoryStudioStub : IDisposable
{
    private readonly HttpListener listener = new();
    private readonly Lock gate = new();
    private readonly JsonArray tickets = [];
    private readonly JsonArray executions = [];
    private readonly List<(string Path, JsonObject Body)> posts = [];

    public FactoryStudioStub()
    {
        using (var probe = new TcpListener(IPAddress.Loopback, 0))
        {
            probe.Start();
            Url = new Uri($"http://127.0.0.1:{((IPEndPoint)probe.LocalEndpoint).Port}");
        }
        listener.Prefixes.Add(Url.AbsoluteUri);
        listener.Start();
        _ = Task.Run(ServeAsync);
    }

    public Uri Url { get; }
    public string[] Stations { get; set; } = ["simple", "standard", "complexe", "maximal"];
    public bool Paused { get; set; }
    public string? RefusedPath { get; set; }
    public string? SilentPath { get; set; }
    public (string Path, JsonObject Body)[] Posts { get { lock (gate) return [.. posts]; } }

    public Guid Add(string title, string project, string status = "todo", JsonObject? fields = null)
    {
        var id = Guid.NewGuid();
        var ticket = new JsonObject
        {
            ["id"] = id.ToString("D").ToUpperInvariant(), ["title"] = title, ["description"] = "", ["status"] = status,
            ["project_path"] = project, ["created_at"] = "2027-01-02T07:00:00Z", ["updated_at"] = "2027-01-02T07:00:00Z"
        };
        foreach (var (name, value) in fields ?? []) ticket[name] = value?.DeepClone();
        lock (gate) tickets.Insert(0, ticket);
        return id;
    }

    public void Run(JsonObject execution) { lock (gate) executions.Add(execution); }

    public void Dispose() => listener.Close();

    private async Task ServeAsync()
    {
        while (listener.IsListening)
        {
            HttpListenerContext context;
            try { context = await listener.GetContextAsync(); }
            catch (Exception error) when (error is HttpListenerException or ObjectDisposedException) { return; }
            var path = context.Request.Url!.AbsolutePath;
            if (path == SilentPath) continue;
            using var reader = new StreamReader(context.Request.InputStream);
            // Like the real server, which only reads a body of a known length.
            var text = context.Request.ContentLength64 > 0 ? await reader.ReadToEndAsync() : "{}";
            var body = context.Request.HttpMethod == "POST" ? JsonNode.Parse(text)!.AsObject() : null;
            byte[] payload;
            lock (gate)
            {
                var (status, answer) = Answer(path, body);
                context.Response.StatusCode = status;
                payload = JsonSerializer.SerializeToUtf8Bytes(answer);
            }
            context.Response.AddHeader("X-Factory-Studio", "1");
            await context.Response.OutputStream.WriteAsync(payload);
            context.Response.Close();
        }
    }

    private (int, JsonNode) Answer(string path, JsonObject? body)
    {
        if (body is not null) posts.Add((path, body));
        if (path == RefusedPath) return (400, new JsonObject { ["error"] = "Colonne verrouillée" });
        var ticket = tickets.FirstOrDefault(ticket => string.Equals((string?)ticket!["id"], (string?)body?["id"], StringComparison.OrdinalIgnoreCase));
        switch (path)
        {
            case "/health": return (200, new JsonObject { ["ok"] = true });
            case "/v1/kanban":
                return (200, new JsonObject
                {
                    ["document"] = new JsonObject { ["version"] = 1, ["pause"] = new JsonObject { ["all"] = Paused } }, ["tickets"] = tickets.DeepClone()
                });
            case "/v1/kanban/triggers":
                return (200, new JsonArray([.. Stations.Select(static level => new JsonObject
                {
                    ["agentName"] = $"Dev {level}", ["enabled"] = true,
                    ["triggers"] = new JsonArray(new JsonObject { ["kanbanEvent"] = "column_entered", ["kanbanColumn"] = "todo", ["kanbanLevel"] = level })
                })]));
            case "/v1/status": return (200, new JsonObject { ["executions"] = executions.DeepClone() });
            case "/v1/kanban/tickets":
                ticket = new JsonObject { ["id"] = Guid.NewGuid().ToString("D"), ["tags"] = new JsonArray($"niveau:{body!["level"]}") };
                foreach (var (from, to) in new[]
                         {
                             ("title", "title"), ("description", "description"), ("status", "status"), ("priority", "priority"),
                             ("projectPath", "project_path"), ("projectName", "project_name")
                         })
                    ticket[to] = body[from]!.DeepClone();
                tickets.Insert(0, ticket);
                return (201, ticket.DeepClone());
            case "/v1/kanban/tickets/update" when ticket is not null:
                if (body!["level"] is { } level) ticket["tags"] = new JsonArray($"niveau:{level}");
                if (body["priority"] is { } priority) ticket["priority"] = priority.DeepClone();
                if (body["replyText"] is { } text)
                {
                    ticket["replies"] = new JsonArray(new JsonObject { ["author"] = body["replyAuthor"]!.DeepClone(), ["text"] = text.DeepClone() });
                    ticket.AsObject().Remove("needs_attention");
                    ticket.AsObject().Remove("error");
                }
                return (200, ticket.DeepClone());
            case "/v1/kanban/tickets/move" when ticket is not null:
                ticket["status"] = body!["status"]!.DeepClone();
                return (200, ticket.DeepClone());
            default: return (404, new JsonObject { ["error"] = "Ticket Kanban introuvable" });
        }
    }
}

/// <summary>Same scenarios as <c>CTOKanbanBridgeTests.swift</c> and <c>CTOKanbanPromptTests.swift</c>.</summary>
public sealed class CtoKanbanTests : IDisposable
{
    private readonly FactoryStudioStub studio = new();
    private readonly WorkspaceState state = new();
    private readonly ProjectState alpha = Project("alpha", HostKind.Local);
    private readonly ProjectState remote = Project("site", HostKind.Ssh);
    private readonly ProjectState disabled = Project("beta", HostKind.Local);

    public CtoKanbanTests()
    {
        state.Projects.AddRange([alpha, remote, disabled]);
        state.Cto.EnabledProjectIds.Add(alpha.Id);
    }

    public void Dispose() => studio.Dispose();

    private static ProjectState Project(string name, HostKind kind) => new() { Name = name, Location = new ExecutionLocation(kind, $"/work/{name}") };

    private CtoFactoryStudioClient Client(double timeout = 5) => new(() => [studio.Url], TimeSpan.FromSeconds(timeout));

    /// <summary>Checks the arguments against the shared schema, then answers what the agent would read.</summary>
    private async Task<JsonElement> Call(string tool, JsonObject args, double timeout = 5)
    {
        args["tab_id"] = state.Cto.TabId.ToString("D");
        var json = JsonSerializer.SerializeToElement(args);
        ToolSchemas.Validate(ToolSchemas.Control, $"mimpli_cto_kanban_{tool}", json);
        return JsonSerializer.SerializeToElement(
            await CtoKanbanBridge.RunAsync($"mimpli_cto_kanban_{tool}", json, state, Client(timeout)));
    }

    private static JsonObject Draft(string level = "complexe") => new()
    {
        ["title"] = "Exporter en PDF", ["objective"] = "Partager l’itinéraire", ["constraints"] = "Hors ligne",
        ["acceptance"] = "- Le PDF s’ouvre", ["level"] = level
    };

    private static string Ids(JsonElement list) =>
        string.Join(' ', list.GetProperty("tickets").EnumerateArray().Select(static ticket => ticket.GetProperty("title").GetString()));

    // Tools

    [Fact]
    public async Task CreateSendsAStructuredTicketToTheStationOfItsLevel()
    {
        var created = await Call("create", Draft());
        Assert.Equal(("todo", "complexe"), (created.GetProperty("column").GetString(), created.GetProperty("level").GetString()));
        Assert.False(created.TryGetProperty("notice", out _));
        var (path, body) = Assert.Single(studio.Posts);
        Assert.Equal("/v1/kanban/tickets", path);
        Assert.True(JsonNode.DeepEquals(new JsonObject
        {
            ["title"] = "Exporter en PDF", ["level"] = "complexe", ["priority"] = "medium", ["status"] = "todo",
            ["projectPath"] = "/work/alpha", ["projectName"] = "alpha",
            ["description"] = "## Objectif\nPartager l’itinéraire\n\n## Contraintes\nHors ligne\n\n## Critères d’acceptation\n- Le PDF s’ouvre"
        }, body));
    }

    [Fact]
    public async Task CreateRefusesAnIncompleteContractAndUnreachableProjects()
    {
        var incomplete = Draft();
        incomplete["acceptance"] = " \n";
        Assert.Contains("`acceptance`", (await Assert.ThrowsAsync<InvalidOperationException>(() => Call("create", incomplete))).Message);
        var other = Draft();
        other["target_id"] = disabled.Id.ToString("D");
        await Assert.ThrowsAsync<InvalidOperationException>(() => Call("create", other));
        state.Cto.EnabledProjectIds.Add(remote.Id);
        var distant = Draft();
        distant["target_id"] = remote.Id.ToString("D");
        Assert.Contains("distant", (await Assert.ThrowsAsync<InvalidOperationException>(() => Call("create", distant))).Message);
        Assert.Empty(studio.Posts);
    }

    [Fact]
    public async Task NoticeWhenNothingWillTakeTheTicket()
    {
        studio.Stations = ["simple"];
        Assert.Contains("de niveau Complexe", (await Call("create", Draft())).GetProperty("notice").GetString());
        Assert.False((await Call("create", Draft("simple"))).TryGetProperty("notice", out _));
        studio.Paused = true;
        Assert.Contains("en pause", (await Call("create", Draft("simple"))).GetProperty("notice").GetString());
    }

    [Fact]
    public async Task ListFiltersAndOrdersTheTicketsOfEnabledProjects()
    {
        studio.Add("Fini", "/work/alpha", "done");
        studio.Add("Ouvert", "/work/alpha/module", fields: new JsonObject { ["tags"] = new JsonArray("niveau:simple"), ["description"] = "Écran d’accueil" });
        studio.Add("Bloqué", "/work/alpha", "in_progress", new JsonObject { ["error"] = "Clé absente" });
        studio.Add("Ailleurs", "/work/beta");
        var all = await Call("list", []);
        Assert.Equal("Bloqué Ouvert Fini", Ids(all));
        Assert.Equal((3, 1), (all.GetProperty("total").GetInt32(), all.GetProperty("hidden_from_disabled_projects").GetInt32()));
        Assert.Equal("Fini", Ids(await Call("list", new JsonObject { ["column"] = "done" })));
        Assert.Equal("Ouvert", Ids(await Call("list", new JsonObject { ["level"] = "simple" })));
        Assert.Equal("Bloqué", Ids(await Call("list", new JsonObject { ["attention"] = true })));
        Assert.Equal("Ouvert", Ids(await Call("list", new JsonObject { ["query"] = "ACCUEIL" })));
        Assert.Equal("Bloqué", Ids(await Call("list", new JsonObject { ["limit"] = 1, ["target_id"] = alpha.Id.ToString("D") })));
        await Assert.ThrowsAsync<InvalidOperationException>(() => Call("list", new JsonObject { ["target_id"] = disabled.Id.ToString("D") }));
    }

    [Fact]
    public async Task ReadGivesRepliesExecutionsAndProofs()
    {
        var id = studio.Add("Export", "/work/alpha", "merge", new JsonObject
        {
            ["active_run_id"] = "run-1", ["pr_urls"] = new JsonArray("https://github.com/a/b/pull/12"),
            ["replies"] = new JsonArray(new JsonObject { ["author"] = "agent", ["text"] = "Terminé" })
        });
        studio.Run(new JsonObject { ["runId"] = "run-1", ["agentName"] = "Dev simple", ["status"] = "succeeded", ["exitCode"] = 0, ["logs"] = new string('a', 900) + "FIN" });
        studio.Run(new JsonObject { ["runId"] = "run-2", ["agentName"] = "Autre", ["status"] = "failed" });
        var ticket = await Call("read", new JsonObject { ["ticket_id"] = id.ToString("D"), ["max_chars"] = 500 });
        var execution = Assert.Single(ticket.GetProperty("executions").EnumerateArray());
        Assert.Equal(0, execution.GetProperty("exit_code").GetInt32());
        Assert.Equal(500, execution.GetProperty("log_tail").GetString()!.Length);
        Assert.EndsWith("FIN", execution.GetProperty("log_tail").GetString());
        Assert.Equal("Terminé", ticket.GetProperty("replies")[0].GetProperty("text").GetString());
        Assert.Equal("https://github.com/a/b/pull/12", ticket.GetProperty("links")[0].GetProperty("target").GetString());
    }

    [Fact]
    public async Task UpdateRepliesAsTheUserBeforeAnythingCanStart()
    {
        var id = studio.Add("Export", "/work/alpha", "in_progress", new JsonObject { ["needs_attention"] = true });
        var updated = await Call("update", new JsonObject
        {
            ["ticket_id"] = id.ToString("D"), ["reply"] = " Format A4 ", ["column"] = "todo", ["level"] = "simple", ["priority"] = "urgent"
        });
        Assert.Equal(["/v1/kanban/tickets/update", "/v1/kanban/tickets/update", "/v1/kanban/tickets/move"], studio.Posts.Select(static post => post.Path));
        Assert.Equal(("Format A4", "user"), ((string?)studio.Posts[0].Body["replyText"], (string?)studio.Posts[0].Body["replyAuthor"]));
        Assert.False(updated.GetProperty("needs_attention").GetBoolean());
        Assert.Equal("todo simple urgent", string.Join(' ', new[] { "column", "level", "priority" }.Select(name => updated.GetProperty(name).GetString())));
    }

    [Fact]
    public async Task UpdateStaysInScopeAndReportsWhatWasDone()
    {
        var id = studio.Add("Export", "/work/alpha").ToString("D");
        var foreign = studio.Add("Ailleurs", "/work/beta").ToString("D");
        await Assert.ThrowsAsync<InvalidOperationException>(() => Call("update", new JsonObject { ["ticket_id"] = id, ["reply"] = " " }));
        await Assert.ThrowsAsync<InvalidOperationException>(() => Call("update", new JsonObject { ["ticket_id"] = foreign, ["column"] = "done" }));
        await Assert.ThrowsAsync<InvalidOperationException>(() => Call("read", new JsonObject { ["ticket_id"] = Guid.NewGuid().ToString("D") }));
        Assert.Empty(studio.Posts);
        studio.RefusedPath = "/v1/kanban/tickets/move";
        var error = await Assert.ThrowsAsync<InvalidOperationException>(
            () => Call("update", new JsonObject { ["ticket_id"] = id, ["reply"] = "Ok", ["column"] = "review" }));
        Assert.Contains("La réponse est enregistrée", error.Message);
        Assert.Contains("Colonne verrouillée", error.Message);
    }

    [Fact]
    public async Task StatusTellsWhetherFactoryStudioIsOpen()
    {
        studio.Stations = ["simple"];
        studio.Add("A", "/work/alpha");
        state.Cto.SetKanbanMode(true);
        var open = await Call("status", []);
        Assert.True(open.GetProperty("reachable").GetBoolean() && open.GetProperty("kanban_mode").GetBoolean());
        Assert.Equal("Dev simple", open.GetProperty("stations").GetProperty("simple").GetString());
        Assert.Equal(JsonValueKind.Null, open.GetProperty("stations").GetProperty("maximal").ValueKind);
        Assert.Equal(1, open.GetProperty("columns").GetProperty("todo").GetInt32());
        Assert.Equal(0, open.GetProperty("columns").GetProperty("in_progress").GetInt32());

        studio.Dispose();
        var closed = await Call("status", []);
        Assert.False(closed.GetProperty("reachable").GetBoolean());
        Assert.Contains("Ouvre Factory Studio", closed.GetProperty("error").GetString());
        var error = await Assert.ThrowsAsync<CtoFactoryStudioException>(() => Call("create", Draft()));
        Assert.Equal(CtoFactoryStudioFailure.Unreachable, error.Failure);
    }

    [Fact]
    public async Task MissingAnswerIsNotTakenForAFailure()
    {
        studio.SilentPath = "/v1/kanban/tickets";
        var error = await Assert.ThrowsAsync<CtoFactoryStudioException>(() => Call("create", Draft(), timeout: 1));
        Assert.Equal(CtoFactoryStudioFailure.NoAnswer, error.Failure);
        Assert.Contains("avant de la refaire", error.Message);
    }

    [Fact]
    public void AddressesComeFromTheEnvironmentThenTheAppThenTheDefaultPort()
    {
        var folder = Directory.CreateTempSubdirectory("factory-data-");
        try
        {
            string Addresses(string? url = null) => string.Join(' ', CtoFactoryStudioClient.DiscoverAddresses(
                name => name == "FACTORY_DATA_DIR" ? folder.FullName : name == "FACTORY_API_URL" ? url : null).Select(static uri => uri.Port));
            void Announce(string text) => File.WriteAllText(Path.Combine(folder.FullName, "server.json"), text);
            Assert.Equal("19420", Addresses());
            Announce("""{"apiURL":"http://127.0.0.1:50123"}""");
            Assert.Equal("50123 19420", Addresses());
            Announce("""{"apiURL":"http://example.com:80"}""");
            Assert.Equal("19420", Addresses());
            Announce("illisible");
            Assert.Equal("19420", Addresses());
            Assert.Equal("4000", Addresses("http://127.0.0.1:4000"));
            Assert.Equal("", Addresses("http://example.com"));
        }
        finally { folder.Delete(recursive: true); }
    }

    [Theory]
    [InlineData("level", "complex")]
    [InlineData("priority", "haute")]
    [InlineData("column", "backlog")]
    public async Task UnknownValuesAreRefused(string name, string value)
    {
        var draft = Draft();
        draft[name] = value;
        await Assert.ThrowsAnyAsync<Exception>(() => Call("create", draft));
        Assert.Empty(studio.Posts);
    }

    // Setting

    [Fact]
    public void ModeIsOffByDefaultPersistedAndRenewsTheInstructions()
    {
        Assert.False(JsonSerializer.Deserialize<WorkspaceState>("{}", WorkspaceStore.Json)!.Cto.KanbanMode);
        state.Cto.SetConversationId(ChatableAgentKind.Codex, "thread");
        state.Cto.SetKanbanMode(true);
        var saved = JsonSerializer.Deserialize<WorkspaceState>(JsonSerializer.Serialize(state, WorkspaceStore.Json), WorkspaceStore.Json)!.Cto;
        Assert.True(saved.KanbanMode);
        Assert.False(saved.TakeOutdatedInstructions(ChatableAgentKind.Claude));
        Assert.True(saved.TakeOutdatedInstructions(ChatableAgentKind.Codex));
        Assert.False(saved.TakeOutdatedInstructions(ChatableAgentKind.Codex));
        saved.SetKanbanMode(true);
        Assert.False(saved.TakeOutdatedInstructions(ChatableAgentKind.Codex));
        saved.SetKanbanMode(false);
        Assert.True(saved.TakeOutdatedInstructions(ChatableAgentKind.Codex));
    }

    // Prompt

    private string Prompt(bool kanban, bool first, bool goal = false) => CtoPromptBuilder.WrapUserPrompt(
        "Suite", state.Cto.TabId, CtoProjectControl.BuildEnabledTargets(state), [], first, detailedReplies: false, CtoScreenAccessMode.Control, null,
        new CtoWorkerSettings(), ChatableAgentKind.Codex, goalMode: goal, strategyIndex: new CtoStrategyIndex([]), kanbanMode: kanban);

    [Fact]
    public void KanbanModeReplacesWorkerDelegationWithTickets()
    {
        var prompt = Prompt(kanban: true, first: true);
        foreach (var expected in new[]
                 {
                     "[Mode Kanban actif — Factory Studio]", "**Objectif** (`objective`)", "**Contraintes** (`constraints`)",
                     "**Critères d’acceptation** (`acceptance`)", "**Preuve cliquable** (`proof`)",
                     "  - `simple` : ", "  - `standard` : ", "  - `complexe` : ", "  - `maximal` : ",
                     "lancer une application ou une commande simple", "faire le point", "coup d’œil ciblé et rapide", "cto_peekaboo", "cto_memory_update"
                 })
            Assert.Contains(expected, prompt);
        foreach (var former in new[] { "Les développements reviennent aux workers", "Chaque prompt de worker suit ce format", "délègue à un worker" })
            Assert.DoesNotContain(former, prompt);
        var example = prompt.Split('\n').First(static line => line.Contains("mimpli call cto_kanban_create '")).Split('\'')[1];
        Assert.Equal("- ...\n- ...", JsonDocument.Parse(example).RootElement.GetProperty("acceptance").GetString());

        Assert.Contains("au lieu de lancer un worker", Prompt(kanban: true, first: false));
        Assert.DoesNotContain(CtoExecutivePrompt.DelegationReminder, Prompt(kanban: true, first: false));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void PromptIsUnchangedWhenTheModeIsOff(bool first)
    {
        Assert.DoesNotContain("kanban", Prompt(kanban: false, first, goal: true), StringComparison.OrdinalIgnoreCase);
        Assert.Contains(CtoKanbanPrompt.GoalNote, Prompt(kanban: true, first, goal: true));
        Assert.DoesNotContain(CtoKanbanPrompt.GoalNote, Prompt(kanban: true, first));
    }
}
