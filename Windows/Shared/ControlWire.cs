using System.Buffers.Binary;
using System.IO;
using System.IO.Pipes;
using System.Text.Json;
using System.Text;
using System.Reflection;

namespace Mimpli.Windows.Control;

internal static class AppChannel
{
    private static string? Metadata(string name) => Assembly.GetEntryAssembly()?.GetCustomAttributes<AssemblyMetadataAttribute>()
        .FirstOrDefault(attribute => attribute.Key == name)?.Value;
    internal static string Current { get; } = Metadata("MimpliChannel") == "prod" ? "prod" : "dev";
    internal static string Revision { get; } = Metadata("MimpliRevision") ?? "";
    internal static string Title => Current == "prod" ? "Mimpli" : "Mimpli Dev";
    internal static string Directory(string channel) => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Mimpli", channel == "prod" ? "Stable" : "Dev");
}

internal sealed record ControlAddress(string Pipe, string Token, string Executable);
internal sealed record ControlRequest(string Token, string Tool, JsonElement Arguments, Guid? PaneId);
internal sealed record ControlResponse(JsonElement? Result, string? Error)
{
    internal static ControlResponse Success(object? result) => new(JsonSerializer.SerializeToElement(result, ControlWire.Json), null);
    internal static ControlResponse Failure(string reason) => new(null, reason);
}

internal static class ControlWire
{
    internal const int Maximum = 8 * 1024 * 1024;
    internal static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);
    internal static readonly JsonElement Empty = JsonSerializer.SerializeToElement(new Dictionary<string, string>());

    internal static async Task Write<T>(Stream stream, T value, CancellationToken cancellation)
    {
        var data = JsonSerializer.SerializeToUtf8Bytes(value, Json);
        if (data.Length > Maximum) throw new InvalidDataException("The Mimpli response is too large.");
        var header = new byte[4];
        BinaryPrimitives.WriteInt32LittleEndian(header, data.Length);
        await stream.WriteAsync(header, cancellation).ConfigureAwait(false);
        await stream.WriteAsync(data, cancellation).ConfigureAwait(false);
        await stream.FlushAsync(cancellation).ConfigureAwait(false);
    }

    internal static async Task<T> Read<T>(Stream stream, CancellationToken cancellation)
    {
        var header = new byte[4];
        await stream.ReadExactlyAsync(header, cancellation).ConfigureAwait(false);
        var length = BinaryPrimitives.ReadInt32LittleEndian(header);
        if (length is <= 0 or > Maximum) throw new InvalidDataException("Invalid Mimpli frame length.");
        var data = new byte[length];
        await stream.ReadExactlyAsync(data, cancellation).ConfigureAwait(false);
        return JsonSerializer.Deserialize<T>(data, Json) ?? throw new InvalidDataException("Invalid Mimpli request.");
    }

    internal static async Task<JsonElement> Call(ControlAddress address, ControlRequest request, CancellationToken cancellation = default)
    {
        if (!address.Pipe.StartsWith("Mimpli-", StringComparison.Ordinal))
            throw new InvalidDataException("The Mimpli control pipe is invalid.");
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        timeout.CancelAfter(TimeSpan.FromSeconds(request.PaneId.HasValue ? 100 : 70));
        await using var pipe = new NamedPipeClientStream(".", address.Pipe, PipeDirection.InOut,
            PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
        await pipe.ConnectAsync(3500, timeout.Token).ConfigureAwait(false);
        await Write(pipe, request, timeout.Token).ConfigureAwait(false);
        var reply = await Read<ControlResponse>(pipe, timeout.Token).ConfigureAwait(false);
        if (reply.Error is { } error) throw new InvalidOperationException(error);
        return reply.Result ?? Empty;
    }
}

internal static class ToolSchemas
{
    internal static JsonElement Control { get; } = LoadControl();
    internal static JsonElement Browser { get; } = BuildBrowser();

    private static JsonElement LoadControl()
    {
        using var stream = typeof(ToolSchemas).Assembly.GetManifestResourceStream("Mimpli.ControlTools.json")!;
        using var document = JsonDocument.Parse(stream);
        return document.RootElement.Clone();
    }

    private static JsonElement BuildBrowser()
    {
        var text = new { type = "string" };
        var boolean = new { type = "boolean" };
        object Tool(string name, string description, bool read, params (string Name, object Value)[] arguments) => new
        {
            name = "browser_" + name, description,
            inputSchema = new { type = "object", additionalProperties = false,
                properties = arguments.ToDictionary(pair => pair.Name, pair => pair.Value),
                required = arguments.Select(pair => pair.Name).ToArray() },
            annotations = new { readOnlyHint = read, openWorldHint = true }
        };
        return JsonSerializer.SerializeToElement(new[]
        {
            Tool("accounts", "List explicitly authorized accounts from Password for Agents.", true),
            Tool("login", "Submit an authorized account at its exact origin in your tab.", false, ("tab", text), ("account", text)),
            Tool("tabs", "List your owned tabs.", true),
            Tool("open", "Open a background tab owned by this agent.", false, ("url", text)),
            Tool("read", "Read visible text and element references. Read again after navigation.", true, ("tab", text)),
            Tool("click", "Click a referenced element in your tab.", false, ("tab", text), ("ref", text)),
            Tool("fill", "Fill a referenced field in your tab.", false, ("tab", text), ("ref", text), ("value", text)),
            Tool("key", "Press a page key.", false, ("tab", text), ("key", new { type = "string",
                @enum = new[] { "Enter", "Tab", "Escape", "Backspace", "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", "Home", "End", "PageUp", "PageDown" } })),
            Tool("scroll", "Scroll your tab.", false, ("tab", text), ("direction", new { type = "string", @enum = new[] { "up", "down", "left", "right" } })),
            Tool("screenshot", "Capture the viewport of your tab.", true, ("tab", text)),
            Tool("navigate", "Navigate your owned tab.", false, ("tab", text), ("url", text)),
            Tool("close", "Close your owned tab.", false, ("tab", text)),
            Tool("dialog", "Accept or dismiss a pending JavaScript dialog.", false, ("tab", text), ("accept", boolean))
        }, ControlWire.Json);
    }

    internal static JsonElement Find(JsonElement schema, string tool)
    {
        foreach (var definition in schema.EnumerateArray())
            if (definition.GetProperty("name").GetString() == tool) return definition;
        throw new InvalidOperationException("Unknown Mimpli tool.");
    }

    internal static void Validate(JsonElement schema, string tool, JsonElement arguments)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(tool);
        var definition = Find(schema, tool).GetProperty("inputSchema");
        if (arguments.ValueKind != JsonValueKind.Object) throw new InvalidDataException("Tool arguments must be a JSON object.");
        foreach (var required in definition.GetProperty("required").EnumerateArray())
            if (!arguments.TryGetProperty(required.GetString()!, out _))
                throw new InvalidDataException($"Missing argument: {required.GetString()}.");
        var properties = definition.GetProperty("properties");
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var argument in arguments.EnumerateObject())
        {
            if (!seen.Add(argument.Name) || !properties.TryGetProperty(argument.Name, out var spec))
                throw new InvalidDataException($"Unexpected argument: {argument.Name}.");
            var value = argument.Value;
            var valid = spec.GetProperty("type").GetString() switch
            {
                "string" => value.ValueKind == JsonValueKind.String &&
                    Encoding.UTF8.GetByteCount(value.GetString()!) <= 65536 &&
                    (argument.Name != "id" && argument.Name != "tab" && !argument.Name.EndsWith("_id", StringComparison.Ordinal) ||
                     Guid.TryParse(value.GetString(), out _)),
                "boolean" => value.ValueKind is JsonValueKind.True or JsonValueKind.False,
                "integer" => value.ValueKind == JsonValueKind.Number && value.TryGetInt32(out var number) &&
                    number >= spec.GetProperty("minimum").GetInt32() && number <= spec.GetProperty("maximum").GetInt32(),
                _ => false
            };
            if (!valid || spec.TryGetProperty("enum", out var options) &&
                !options.EnumerateArray().Any(option => option.GetString() == value.GetString()))
                throw new InvalidDataException($"Invalid argument: {argument.Name}.");
        }
    }
}
