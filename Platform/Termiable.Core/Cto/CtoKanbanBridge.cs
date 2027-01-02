using System.Text.Json;
using System.Text.Json.Nodes;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

namespace Termiable.Core.Cto;

/// <summary>What CTO writes in a ticket. Same contract as a worker prompt.</summary>
public sealed record CtoKanbanDraft(
    string Title, string Objective, string Constraints, string Acceptance, string? Proof, CtoTaskComplexity Level,
    CtoKanbanPriority Priority = CtoKanbanPriority.Medium, CtoKanbanColumn Column = CtoKanbanColumn.Todo)
{
    public string Description()
    {
        foreach (var (name, value) in new[] { ("title", Title), ("objective", Objective), ("constraints", Constraints), ("acceptance", Acceptance) })
            if (string.IsNullOrWhiteSpace(value)) throw new InvalidOperationException($"Le champ `{name}` du ticket ne peut pas être vide.");
        return string.Join("\n\n", new[]
            {
                ("Objectif", Objective), ("Contraintes", Constraints), ("Critères d’acceptation", Acceptance), ("Preuve attendue", Proof)
            }
            .Where(static section => !string.IsNullOrWhiteSpace(section.Item2))
            .Select(static section => $"## {section.Item1}\n{section.Item2!.Trim()}"));
    }
}

public sealed record CtoKanbanFilter(
    Guid? TargetId = null, CtoKanbanColumn? Column = null, CtoTaskComplexity? Level = null,
    bool AttentionOnly = false, string? Query = null, int Limit = 30);

/// <summary>
/// The <c>cto_kanban_*</c> tools: tickets of the enabled projects, on the board of Factory Studio. Used by the Linux
/// and Windows control dispatchers. Mirrors <c>Sources/ChatableModule/CTOKanbanBridge.swift</c>.
/// </summary>
/// <param name="targets">Projects enabled for CTO. Tickets of the other ones are neither shown nor changed.</param>
public sealed class CtoKanbanBridge(CtoFactoryStudioClient client, IReadOnlyList<CtoScopeTarget> targets)
{
    /// <summary>Takes what it needs from the workspace before its first wait: call it from the interface thread.</summary>
    public static async Task<object> RunAsync(
        string tool, JsonElement args, WorkspaceState state, CtoFactoryStudioClient client, CancellationToken cancellation = default)
    {
        var bridge = new CtoKanbanBridge(client, CtoProjectControl.BuildEnabledTargets(state));
        var (tabId, kanbanMode) = (state.Cto.TabId, state.Cto.KanbanMode);
        var column = CtoKanbanWire.ParseColumn(Text(args, "column"));
        var level = CtoKanbanWire.ParseLevel(Text(args, "level"));
        var priority = CtoKanbanWire.ParsePriority(Text(args, "priority"));
        JsonObject result;
        switch (tool)
        {
            case "mimpli_cto_kanban_status":
                result = await bridge.StatusAsync(cancellation).ConfigureAwait(false);
                result["kanban_mode"] = kanbanMode;
                break;
            case "mimpli_cto_kanban_create":
                var draft = new CtoKanbanDraft(
                    Text(args, "title") ?? "", Text(args, "objective") ?? "", Text(args, "constraints") ?? "", Text(args, "acceptance") ?? "",
                    Text(args, "proof"), level ?? CtoTaskComplexity.Standard, priority ?? CtoKanbanPriority.Medium, column ?? CtoKanbanColumn.Todo);
                result = Changed(await bridge.CreateAsync(draft, CtoStrategyControl.ResolveTarget(state, args), cancellation).ConfigureAwait(false));
                break;
            case "mimpli_cto_kanban_list":
                result = await bridge.ListAsync(new CtoKanbanFilter(
                    Id(args, "target_id"), column, level, args.TryGetProperty("attention", out var attention) && attention.ValueKind == JsonValueKind.True,
                    Text(args, "query"), Number(args, "limit") ?? 30), cancellation).ConfigureAwait(false);
                break;
            case "mimpli_cto_kanban_read":
                result = await bridge.ReadAsync(TicketId(args), Number(args, "max_chars") ?? 4000, cancellation).ConfigureAwait(false);
                break;
            case "mimpli_cto_kanban_update":
                result = Changed(await bridge.UpdateAsync(TicketId(args), Text(args, "reply"), column, level, priority, cancellation).ConfigureAwait(false));
                break;
            default:
                throw new InvalidOperationException($"Unknown tool: {tool}");
        }
        result["tab_id"] = tabId.ToString("D");
        return result;
    }

    /// <summary>Never throws for a closed application: this is the tool that says so.</summary>
    public async Task<JsonObject> StatusAsync(CancellationToken cancellation = default)
    {
        Uri address;
        try { address = await client.ConnectAsync(cancellation).ConfigureAwait(false); }
        catch (CtoFactoryStudioException error) { return new JsonObject { ["reachable"] = false, ["error"] = error.Message }; }
        var board = await client.BoardAsync(cancellation).ConfigureAwait(false);
        var listeners = await client.ListenersAsync(cancellation).ConfigureAwait(false);
        var tickets = board.Tickets.Where(Covers).ToArray();
        return new JsonObject
        {
            ["reachable"] = true,
            ["api_url"] = address.GetLeftPart(UriPartial.Authority),
            ["paused"] = board.IsPaused,
            ["stations"] = new JsonObject(CtoTaskComplexityExtensions.All.Select(level => KeyValuePair.Create(
                level.ToKanbanName(), (JsonNode?)listeners.FirstOrDefault(listener => listener.Takes(CtoKanbanColumn.Todo, level))?.AgentName))),
            ["columns"] = new JsonObject(Enum.GetValues<CtoKanbanColumn>().Select(column => KeyValuePair.Create(
                column.ToWireName(), (JsonNode?)tickets.Count(ticket => ticket.Column == column)))),
            ["needs_attention_count"] = tickets.Count(static ticket => ticket.IsBlocked)
        };
    }

    public async Task<(CtoKanbanTicket Ticket, string? Notice)> CreateAsync(
        CtoKanbanDraft draft, CtoScopeTarget target, CancellationToken cancellation = default)
    {
        if (target.HostKind != HostKind.Local)
            throw new InvalidOperationException($"Factory Studio ne travaille que sur les projets locaux : « {target.EffectiveLabel} » est distant. Confie cette tâche à un worker.");
        var ticket = await client.CreateAsync(new Dictionary<string, string>
        {
            ["title"] = draft.Title,
            ["description"] = draft.Description(),
            ["status"] = draft.Column.ToWireName(),
            ["priority"] = draft.Priority.ToWireName(),
            ["level"] = draft.Level.ToKanbanName(),
            ["projectPath"] = target.Directory,
            ["projectName"] = target.EffectiveLabel
        }, cancellation).ConfigureAwait(false);
        return (ticket, await WaitingNoticeAsync(ticket, cancellation).ConfigureAwait(false));
    }

    public async Task<JsonObject> ListAsync(CtoKanbanFilter filter, CancellationToken cancellation = default)
    {
        var project = filter.TargetId is not { } id
            ? null
            : targets.FirstOrDefault(target => target.Id == id) ?? throw new InvalidOperationException($"Ce projet n’est pas activé pour CTO : {id:D}");
        var board = await client.BoardAsync(cancellation).ConfigureAwait(false);
        var enabled = board.Tickets.Where(Covers).ToArray();
        var query = filter.Query?.Trim() ?? "";
        var matches = enabled.Where(ticket =>
                (project is null || project.ContainsPath(ticket.ProjectPath!))
                && (filter.Column is null || ticket.Column == filter.Column)
                && (filter.Level is null || ticket.Level == filter.Level)
                && (!filter.AttentionOnly || ticket.IsBlocked)
                && $"{ticket.Title}\n{ticket.Description}".Contains(query, StringComparison.CurrentCultureIgnoreCase))
            // Blocked tickets first, closed ones last, otherwise in the order of the board.
            .OrderBy(static ticket => ticket.IsBlocked ? 0 : ticket.Column.IsClosed() ? 2 : 1)
            .ToArray();
        return new JsonObject
        {
            ["tickets"] = new JsonArray([.. matches.Take(filter.Limit).Select(static ticket => ticket.ToControlObject())]),
            ["total"] = matches.Length,
            ["paused"] = board.IsPaused,
            ["hidden_from_disabled_projects"] = board.Tickets.Count - enabled.Length
        };
    }

    public async Task<JsonObject> ReadAsync(Guid id, int maxChars = 4000, CancellationToken cancellation = default)
    {
        var ticket = await TicketAsync(id, cancellation).ConfigureAwait(false);
        var result = ticket.ToControlObject();
        result["description"] = ticket.Description;
        result["replies"] = new JsonArray([.. ticket.Replies.TakeLast(10).Select(static reply =>
        {
            var entry = new JsonObject { ["author"] = reply.Author, ["text"] = reply.Text };
            if (reply.CreatedAt is not null) entry["created_at"] = reply.CreatedAt;
            return entry;
        })]);
        var executions = ticket.ActiveRunId is { } run ? await client.ExecutionsAsync(run, cancellation).ConfigureAwait(false) : [];
        result["executions"] = new JsonArray([.. executions.Select(execution =>
        {
            var entry = new JsonObject { ["agent"] = execution.AgentName, ["status"] = execution.Status };
            if (execution.StartedAt is not null) entry["started_at"] = execution.StartedAt;
            if (execution.FinishedAt is not null) entry["finished_at"] = execution.FinishedAt;
            if (execution.ExitCode is { } code) entry["exit_code"] = code;
            if (execution.WorktreePath is not null) entry["worktree"] = execution.WorktreePath;
            // The end of a log holds its conclusion.
            if (execution.Logs is { Length: > 0 } logs) entry["log_tail"] = logs[^Math.Min(logs.Length, maxChars / executions.Count)..];
            return entry;
        })]);
        var last = executions.LastOrDefault();
        var proofs = CtoWorkerArtifactsExtractor.Extract(
            string.Join("\n\n", ticket.PrUrls.Concat(ticket.Replies.Select(static reply => reply.Text))),
            last?.WorktreePath ?? last?.WorkingDirectory ?? ticket.ProjectPath);
        if (proofs.Links.Count > 0) result["links"] = JsonSerializer.SerializeToNode(proofs.Links.Select(static link => link.ToControlDictionary()));
        if (proofs.Screenshots.Count > 0) result["screenshots"] = JsonSerializer.SerializeToNode(proofs.Screenshots.Select(static shot => shot.ToControlDictionary()));
        return result;
    }

    /// <summary>Every change to the board may start an agent at once: the reply goes first so that it reads it.</summary>
    public async Task<(CtoKanbanTicket Ticket, string? Notice)> UpdateAsync(
        Guid id, string? reply = null, CtoKanbanColumn? column = null, CtoTaskComplexity? level = null,
        CtoKanbanPriority? priority = null, CancellationToken cancellation = default)
    {
        reply = string.IsNullOrWhiteSpace(reply) ? null : reply.Trim();
        if (reply is null && column is null && level is null && priority is null)
            throw new InvalidOperationException("Indique au moins `reply`, `column`, `level` ou `priority`.");
        var ticket = await TicketAsync(id, cancellation).ConfigureAwait(false);
        if (reply is not null)
        {
            // Factory Studio only hands the replies of `user` over to its agents, and only they unblock a ticket.
            ticket = await client.UpdateAsync(id, new Dictionary<string, string> { ["replyText"] = reply, ["replyAuthor"] = "user" }, cancellation)
                .ConfigureAwait(false);
        }
        try
        {
            var fields = new Dictionary<string, string>();
            if (level is { } newLevel) fields["level"] = newLevel.ToKanbanName();
            if (priority is { } newPriority) fields["priority"] = newPriority.ToWireName();
            if (fields.Count > 0) ticket = await client.UpdateAsync(id, fields, cancellation).ConfigureAwait(false);
            if (column is { } destination && destination != ticket.Column)
                ticket = await client.MoveAsync(id, destination, cancellation).ConfigureAwait(false);
        }
        catch (CtoFactoryStudioException error) when (reply is not null)
        {
            throw new InvalidOperationException($"La réponse est enregistrée dans le ticket, mais la suite a échoué. Ne la renvoie pas. {error.Message}", error);
        }
        return (ticket, await WaitingNoticeAsync(ticket, cancellation).ConfigureAwait(false));
    }

    private bool Covers(CtoKanbanTicket ticket) => ticket.ProjectPath is { } path
        && targets.Any(target => target.HostKind == HostKind.Local && target.ContainsPath(path));

    private async Task<CtoKanbanTicket> TicketAsync(Guid id, CancellationToken cancellation)
    {
        var board = await client.BoardAsync(cancellation).ConfigureAwait(false);
        var ticket = board.Tickets.FirstOrDefault(ticket => ticket.Id == id)
            ?? throw new InvalidOperationException($"Ticket introuvable dans Factory Studio : {id:D}");
        return Covers(ticket) ? ticket : throw new InvalidOperationException($"Le ticket « {ticket.Title} » appartient à un projet qui n’est pas activé pour CTO.");
    }

    /// <summary>Why nothing will start on a ticket waiting in "À faire", if so.</summary>
    private async Task<string?> WaitingNoticeAsync(CtoKanbanTicket ticket, CancellationToken cancellation)
    {
        if (ticket.Column != CtoKanbanColumn.Todo) return null;
        try
        {
            if ((await client.BoardAsync(cancellation).ConfigureAwait(false)).IsPaused)
                return "Le Kanban de Factory Studio est en pause : le ticket attendra sa reprise.";
            if (ticket.Paused) return "Ce ticket est en pause dans Factory Studio.";
            var listeners = await client.ListenersAsync(cancellation).ConfigureAwait(false);
            if (listeners.Any(listener => listener.Takes(CtoKanbanColumn.Todo, ticket.Level))) return null;
            var level = ticket.Level is { } known ? $"de niveau {known.ToTitle()}" : "sans niveau";
            return $"Aucun agent du canvas de Factory Studio ne prend les tickets {level} : celui-ci attendra. Le preset « Usine CTO » ajoute une station par niveau.";
        }
        catch (CtoFactoryStudioException)
        {
            return null;
        }
    }

    private static JsonObject Changed((CtoKanbanTicket Ticket, string? Notice) outcome)
    {
        var result = outcome.Ticket.ToControlObject();
        if (outcome.Notice is { } notice) result["notice"] = notice;
        return result;
    }

    private static string? Text(JsonElement args, string name) =>
        args.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;

    private static int? Number(JsonElement args, string name) =>
        args.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.Number ? value.GetInt32() : null;

    private static Guid? Id(JsonElement args, string name) => Text(args, name) is { } text ? Guid.Parse(text) : null;

    private static Guid TicketId(JsonElement args) => Id(args, "ticket_id") ?? throw new InvalidOperationException("Missing ticket_id.");
}
