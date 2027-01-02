using System.Net.Http.Json;
using System.Text.Json;

namespace Termiable.Core.Cto;

public enum CtoFactoryStudioFailure
{
    /// <summary>Nobody answers: the application is closed.</summary>
    Unreachable,
    /// <summary>The request was sent but its answer never came: it may have been applied.</summary>
    NoAnswer,
    /// <summary>Factory Studio refused the request, in its own words.</summary>
    Refused,
    UnexpectedAnswer
}

public sealed class CtoFactoryStudioException(CtoFactoryStudioFailure failure, string? reason = null)
    : InvalidOperationException(failure switch
    {
        CtoFactoryStudioFailure.Unreachable =>
            "Factory Studio n’est pas joignable : l’application est probablement fermée. Ouvre Factory Studio, puis réessaie. Rien n’a été enregistré.",
        CtoFactoryStudioFailure.NoAnswer =>
            "Factory Studio n’a pas répondu à temps. La demande a peut-être été prise en compte : vérifie avec `cto_kanban_list` avant de la refaire.",
        CtoFactoryStudioFailure.Refused => $"Factory Studio a refusé la demande : {reason}",
        _ => "Réponse inattendue de Factory Studio : sa version n’est peut-être pas compatible avec Termiable."
    })
{
    public CtoFactoryStudioFailure Failure { get; } = failure;
}

/// <summary>
/// Talks to the local server of a running Factory Studio. The <c>factory</c> command is not used on purpose: when the
/// app is closed it edits the board file by itself, and a failure would look like a success.
/// Mirrors <c>Sources/ChatableModule/CTOFactoryStudioClient.swift</c>.
/// </summary>
/// <param name="addresses">Addresses to try, best first. Read at each call: the port changes when 19420 is already taken.</param>
public sealed class CtoFactoryStudioClient(Func<IReadOnlyList<Uri>>? addresses = null, TimeSpan? timeout = null)
{
    public static CtoFactoryStudioClient Shared { get; } = new();

    // A system proxy must not stand between two local applications.
    private static readonly HttpClient Http = new(new SocketsHttpHandler { UseProxy = false }) { Timeout = Timeout.InfiniteTimeSpan };
    private static readonly JsonSerializerOptions WebJson = new(JsonSerializerDefaults.Web);

    private readonly Func<IReadOnlyList<Uri>> addresses = addresses ?? (static () => DiscoverAddresses());
    private readonly TimeSpan timeout = timeout ?? TimeSpan.FromSeconds(10);

    public static IReadOnlyList<Uri> DiscoverAddresses(Func<string, string?>? environment = null, string? home = null)
    {
        environment ??= Environment.GetEnvironmentVariable;
        if (environment("FACTORY_API_URL") is { Length: > 0 } chosen)
            return Loopback(chosen) is { } only ? [only] : [];
        var folder = environment("FACTORY_DATA_DIR") is { Length: > 0 } data
            ? data
            : Path.Combine(home ?? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
                "Library", "Application Support", "com.agentdouble.factory-studio");
        return new[] { Announced(Path.Combine(folder, "server.json")), Loopback("http://127.0.0.1:19420") }.OfType<Uri>().Distinct().ToArray();
    }

    private static Uri? Announced(string file)
    {
        try
        {
            using var document = JsonDocument.Parse(File.ReadAllBytes(file));
            return Loopback(document.RootElement.GetProperty("apiURL").GetString());
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException or KeyNotFoundException or InvalidOperationException)
        {
            return null;
        }
    }

    /// <summary>Tickets hold the instructions given to agents: they never leave this machine.</summary>
    private static Uri? Loopback(string? text) =>
        Uri.TryCreate(text, UriKind.Absolute, out var uri) && uri is { Scheme: "http", Host: "127.0.0.1" } ? uri : null;

    /// <summary>Address of the running application.</summary>
    public async Task<Uri> ConnectAsync(CancellationToken cancellation = default)
    {
        foreach (var address in addresses())
        {
            using var limit = Limit(timeout < TimeSpan.FromSeconds(3) ? timeout : TimeSpan.FromSeconds(3), cancellation);
            try
            {
                using var response = await Http.GetAsync(new Uri(address, "/health"), limit.Token).ConfigureAwait(false);
                if (!response.Headers.Contains("X-Factory-Studio")) continue;
                var health = await response.Content.ReadFromJsonAsync<JsonElement>(limit.Token).ConfigureAwait(false);
                if (health.TryGetProperty("ok", out var ok) && ok.ValueKind == JsonValueKind.True) return address;
            }
            catch (Exception error) when (!cancellation.IsCancellationRequested && IsTransport(error) || error is JsonException or InvalidOperationException)
            {
                // Not this one.
            }
        }
        throw new CtoFactoryStudioException(CtoFactoryStudioFailure.Unreachable);
    }

    public async Task<CtoKanbanBoard> BoardAsync(CancellationToken cancellation = default)
    {
        var response = await CallAsync<BoardResponse>("/v1/kanban", CtoKanbanWire.TicketJson, null, cancellation).ConfigureAwait(false);
        return new CtoKanbanBoard(response.Tickets, response.Document.Pause?.All ?? false);
    }

    public Task<CtoKanbanListener[]> ListenersAsync(CancellationToken cancellation = default) =>
        CallAsync<CtoKanbanListener[]>("/v1/kanban/triggers", WebJson, null, cancellation);

    public async Task<IReadOnlyList<CtoKanbanExecution>> ExecutionsAsync(string runId, CancellationToken cancellation = default)
    {
        var response = await CallAsync<StatusResponse>($"/v1/status?run={Uri.EscapeDataString(runId)}", WebJson, null, cancellation).ConfigureAwait(false);
        return response.Executions.Where(execution => execution.RunId == runId).ToArray();
    }

    public Task<CtoKanbanTicket> CreateAsync(IReadOnlyDictionary<string, string> fields, CancellationToken cancellation = default) =>
        CallAsync<CtoKanbanTicket>("/v1/kanban/tickets", CtoKanbanWire.TicketJson, fields, cancellation);

    public Task<CtoKanbanTicket> UpdateAsync(Guid id, IReadOnlyDictionary<string, string> fields, CancellationToken cancellation = default) =>
        CallAsync<CtoKanbanTicket>("/v1/kanban/tickets/update", CtoKanbanWire.TicketJson,
            new Dictionary<string, string>(fields) { ["id"] = id.ToString("D") }, cancellation);

    public Task<CtoKanbanTicket> MoveAsync(Guid id, CtoKanbanColumn column, CancellationToken cancellation = default) =>
        CallAsync<CtoKanbanTicket>("/v1/kanban/tickets/move", CtoKanbanWire.TicketJson,
            new Dictionary<string, string> { ["id"] = id.ToString("D"), ["status"] = column.ToWireName() }, cancellation);

    private async Task<T> CallAsync<T>(
        string path, JsonSerializerOptions json, IReadOnlyDictionary<string, string>? body, CancellationToken cancellation)
    {
        var address = await ConnectAsync(cancellation).ConfigureAwait(false);
        using var limit = Limit(timeout, cancellation);
        using var request = new HttpRequestMessage(body is null ? HttpMethod.Get : HttpMethod.Post, new Uri(address, path));
        if (body is not null)
        {
            // JsonContent sends chunks, which the server of Factory Studio does not read: it needs a length.
            request.Content = new ByteArrayContent(JsonSerializer.SerializeToUtf8Bytes(body));
            request.Content.Headers.ContentType = new("application/json");
        }
        bool accepted;
        byte[] data;
        try
        {
            using var response = await Http.SendAsync(request, limit.Token).ConfigureAwait(false);
            accepted = response.IsSuccessStatusCode;
            data = await response.Content.ReadAsByteArrayAsync(limit.Token).ConfigureAwait(false);
        }
        catch (HttpRequestException error) when (error.HttpRequestError == HttpRequestError.ConnectionError)
        {
            throw new CtoFactoryStudioException(CtoFactoryStudioFailure.Unreachable);
        }
        catch (Exception error) when (!cancellation.IsCancellationRequested && IsTransport(error))
        {
            throw new CtoFactoryStudioException(CtoFactoryStudioFailure.NoAnswer);
        }
        if (!accepted)
        {
            throw Parse<FailureResponse>(data, WebJson)?.Error is { } reason
                ? new CtoFactoryStudioException(CtoFactoryStudioFailure.Refused, reason)
                : new CtoFactoryStudioException(CtoFactoryStudioFailure.UnexpectedAnswer);
        }
        return Parse<T>(data, json) ?? throw new CtoFactoryStudioException(CtoFactoryStudioFailure.UnexpectedAnswer);
    }

    private static T? Parse<T>(byte[] data, JsonSerializerOptions json)
    {
        try { return JsonSerializer.Deserialize<T>(data, json); }
        catch (JsonException) { return default; }
    }

    private static bool IsTransport(Exception error) => error is HttpRequestException or IOException or OperationCanceledException;

    private static CancellationTokenSource Limit(TimeSpan delay, CancellationToken cancellation)
    {
        var source = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        source.CancelAfter(delay);
        return source;
    }

    private sealed record PauseResponse(bool? All);
    private sealed record DocumentResponse(PauseResponse? Pause);

    private sealed record BoardResponse
    {
        public required DocumentResponse Document { get; init; }
        public required IReadOnlyList<CtoKanbanTicket> Tickets { get; init; }
    }

    private sealed record StatusResponse
    {
        public required IReadOnlyList<CtoKanbanExecution> Executions { get; init; }
    }

    private sealed record FailureResponse(string? Error);
}
