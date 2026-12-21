using System.Buffers.Binary;
using System.IO;
using System.IO.Pipes;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Termiable.Core.Control;

public sealed record ControlAddress(
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Pipe,
    string Token,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Executable = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Socket = null);

public sealed record ControlRequest(
    string Token,
    string Tool,
    JsonElement Arguments,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] Guid? PaneId = null);

public sealed record ControlResponse(
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] JsonElement? Result,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Error)
{
    public static ControlResponse Success(object? result) =>
        new(JsonSerializer.SerializeToElement(result, ControlWire.Json), null);

    public static ControlResponse Failure(string reason) => new(null, reason);
}

public static class ControlWire
{
    public const int Maximum = 10 * 1024 * 1024;
    public static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web)
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };
    public static readonly JsonElement Empty = JsonSerializer.SerializeToElement(new Dictionary<string, string>());

    /// <summary>
    /// Normalizes a control <c>access.json</c> path across Windows/WSL interop boundaries.
    /// When Win32 <c>Mimpli.Control.exe</c> is invoked from inside WSL 2 with <c>--config /mnt/c/Users/...</c>,
    /// converts the WSL mount path back into a native Win32 drive path (<c>C:\Users\...</c>).
    /// </summary>
    public static string NormalizeConfigPath(string path, bool? forWindowsHost = null)
    {
        if (string.IsNullOrWhiteSpace(path))
            return path;

        var trimmed = path.Trim();
        var isWindows = forWindowsHost ?? OperatingSystem.IsWindows();
        if (isWindows &&
            trimmed.StartsWith("/mnt/", StringComparison.OrdinalIgnoreCase) &&
            trimmed.Length >= 7 &&
            char.IsAsciiLetter(trimmed[5]) &&
            trimmed[6] == '/')
        {
            var drive = char.ToUpperInvariant(trimmed[5]);
            var rest = trimmed[7..].Replace('/', '\\');
            return $"{drive}:\\{rest}";
        }

        return trimmed;
    }

    public static async Task WriteFramed<T>(Stream stream, T value, CancellationToken cancellation)
    {
        var data = JsonSerializer.SerializeToUtf8Bytes(value, Json);
        if (data.Length > Maximum) throw new InvalidDataException("The Termiable response is too large.");
        var header = new byte[4];
        BinaryPrimitives.WriteInt32LittleEndian(header, data.Length);
        await stream.WriteAsync(header, cancellation).ConfigureAwait(false);
        await stream.WriteAsync(data, cancellation).ConfigureAwait(false);
        await stream.FlushAsync(cancellation).ConfigureAwait(false);
    }

    public static async Task<T> ReadFramed<T>(Stream stream, CancellationToken cancellation)
    {
        var header = new byte[4];
        await stream.ReadExactlyAsync(header, cancellation).ConfigureAwait(false);
        var length = BinaryPrimitives.ReadInt32LittleEndian(header);
        if (length is <= 0 or > Maximum) throw new InvalidDataException("Invalid Termiable frame length.");
        var data = new byte[length];
        await stream.ReadExactlyAsync(data, cancellation).ConfigureAwait(false);
        return JsonSerializer.Deserialize<T>(data, Json) ?? throw new InvalidDataException("Invalid Termiable request.");
    }

    public static async Task<JsonElement> Call(ControlAddress address, ControlRequest request, CancellationToken cancellation = default)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        timeout.CancelAfter(TimeSpan.FromSeconds(request.PaneId.HasValue ? 100 : 70));

        // Unix Domain Socket transport (Linux & macOS wire-compatible newline-delimited JSON).
        if (!string.IsNullOrWhiteSpace(address.Socket))
        {
            using var socket = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
            await socket.ConnectAsync(new UnixDomainSocketEndPoint(address.Socket), timeout.Token).ConfigureAwait(false);
            await using var netStream = new NetworkStream(socket, ownsSocket: false);
            var lineBytes = JsonSerializer.SerializeToUtf8Bytes(request, Json);
            await netStream.WriteAsync(lineBytes, timeout.Token).ConfigureAwait(false);
            await netStream.WriteAsync("\n"u8.ToArray(), timeout.Token).ConfigureAwait(false);
            await netStream.FlushAsync(timeout.Token).ConfigureAwait(false);

            using var reader = new StreamReader(netStream, Encoding.UTF8, detectEncodingFromByteOrderMarks: false, bufferSize: 16384, leaveOpen: true);
            var responseLine = await reader.ReadLineAsync(timeout.Token).ConfigureAwait(false)
                ?? throw new InvalidDataException("Empty control socket response.");
            if (responseLine.Length > Maximum)
                throw new InvalidDataException("Control socket response exceeds size limit.");
            var unixReply = JsonSerializer.Deserialize<ControlResponse>(responseLine, Json)
                ?? throw new InvalidDataException("Invalid control socket response.");
            if (unixReply.Error is { } unixErr)
                throw new InvalidOperationException(unixErr);
            return unixReply.Result ?? Empty;
        }

        // Windows Named Pipe transport (supports both native Windows and WSL interop).
        if (string.IsNullOrWhiteSpace(address.Pipe) || !address.Pipe.StartsWith("Mimpli-", StringComparison.Ordinal))
            throw new InvalidDataException("The Termiable control pipe is invalid.");
        await using var pipe = new NamedPipeClientStream(".", address.Pipe, PipeDirection.InOut,
            PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
        await pipe.ConnectAsync(3500, timeout.Token).ConfigureAwait(false);
        await WriteFramed(pipe, request, timeout.Token).ConfigureAwait(false);
        var reply = await ReadFramed<ControlResponse>(pipe, timeout.Token).ConfigureAwait(false);
        if (reply.Error is { } error) throw new InvalidOperationException(error);
        return reply.Result ?? Empty;
    }
}

public static class ToolSchemas
{
    public static JsonElement Control { get; } = LoadControl();
    public static JsonElement Browser { get; } = BuildBrowser();

    private static JsonElement LoadControl()
    {
        using var stream = typeof(ToolSchemas).Assembly.GetManifestResourceStream("Mimpli.ControlTools.json")
            ?? throw new InvalidOperationException("Embedded Mimpli.ControlTools.json resource is missing.");
        using var document = JsonDocument.Parse(stream);
        return document.RootElement.Clone();
    }

    public static string LoadBrowserScript(string filename)
    {
        using var stream = typeof(ToolSchemas).Assembly.GetManifestResourceStream($"Mimpli.Browser.{filename}")
            ?? throw new InvalidOperationException($"Embedded browser resource Mimpli.Browser.{filename} is missing.");
        using var reader = new StreamReader(stream, Encoding.UTF8);
        return reader.ReadToEnd();
    }

    private static JsonElement BuildBrowser()
    {
        var text = new { type = "string" };
        var boolean = new { type = "boolean" };
        object Tool(string name, string description, bool read, params (string Name, object Value)[] arguments) => new
        {
            name = "browser_" + name,
            description,
            inputSchema = new
            {
                type = "object",
                additionalProperties = false,
                properties = arguments.ToDictionary(pair => pair.Name, pair => pair.Value),
                required = arguments.Select(pair => pair.Name).ToArray()
            },
            annotations = new { readOnlyHint = read, openWorldHint = true }
        };
        return JsonSerializer.SerializeToElement(new[]
        {
            Tool("accounts", "List explicitly authorized accounts from Password for Agents.", true),
            Tool("login", "Submit an authorized account at its exact origin in your tab.", false, ("tab", text), ("account", text)),
            Tool("tabs", "List your owned tabs.", true),
            Tool("open", "Open a background tab owned by this agent.", false, ("url", text)),
            Tool("read", "Read visible text, focused element and element references. Read again after navigation.", true, ("tab", text)),
            Tool("click", "Click a referenced element in your tab.", false, ("tab", text), ("ref", text)),
            Tool("fill", "Fill a referenced field in your tab.", false, ("tab", text), ("ref", text), ("value", text)),
            Tool("key", "Press a page key.", false, ("tab", text), ("key", new
            {
                type = "string",
                @enum = new[] { "Enter", "Tab", "Escape", "Backspace", "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", "Home", "End", "PageUp", "PageDown" }
            })),
            Tool("scroll", "Scroll your tab.", false, ("tab", text), ("direction", new
            {
                type = "string",
                @enum = new[] { "up", "down", "left", "right" }
            })),
            Tool("screenshot", "Capture the viewport of your tab as PNG.", true, ("tab", text)),
            Tool("navigate", "Navigate your owned tab.", false, ("tab", text), ("url", text)),
            Tool("close", "Close your owned tab.", false, ("tab", text)),
            Tool("dialog", "Accept or dismiss a pending JavaScript dialog.", false, ("tab", text), ("accept", boolean))
        }, ControlWire.Json);
    }

    public static JsonElement Find(JsonElement schema, string tool)
    {
        foreach (var definition in schema.EnumerateArray())
            if (definition.GetProperty("name").GetString() == tool) return definition;
        throw new InvalidOperationException($"Unknown tool: {tool}.");
    }

    public static void Validate(JsonElement schema, string tool, JsonElement arguments)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(tool);
        var definition = Find(schema, tool).GetProperty("inputSchema");
        if (arguments.ValueKind != JsonValueKind.Object)
            throw new InvalidDataException("Tool arguments must be a JSON object.");

        foreach (var required in definition.GetProperty("required").EnumerateArray())
        {
            if (!arguments.TryGetProperty(required.GetString()!, out _))
                throw new InvalidDataException($"Missing argument: {required.GetString()}.");
        }

        var properties = definition.GetProperty("properties");
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var argument in arguments.EnumerateObject())
        {
            if (!seen.Add(argument.Name) || !properties.TryGetProperty(argument.Name, out var spec))
                throw new InvalidDataException($"Unexpected argument: {argument.Name}.");

            var value = argument.Value;
            var typeName = spec.GetProperty("type").GetString();
            var valid = typeName switch
            {
                "string" => value.ValueKind == JsonValueKind.String &&
                            Encoding.UTF8.GetByteCount(value.GetString()!) <= 65536 &&
                            (!RequiresUuid(argument.Name) || Guid.TryParse(value.GetString(), out _)),
                "boolean" => value.ValueKind is JsonValueKind.True or JsonValueKind.False,
                "integer" => value.ValueKind == JsonValueKind.Number && value.TryGetInt32(out var number) &&
                             (!spec.TryGetProperty("minimum", out var min) || number >= min.GetInt32()) &&
                             (!spec.TryGetProperty("maximum", out var max) || number <= max.GetInt32()),
                "array" => ValidateStringArray(value),
                _ => false
            };

            if (!valid ||
                (typeName == "string" && spec.TryGetProperty("enum", out var options) &&
                 !options.EnumerateArray().Any(option => option.GetString() == value.GetString())))
            {
                throw new InvalidDataException($"Invalid argument: {argument.Name}.");
            }
        }
    }

    private static bool RequiresUuid(string key) =>
        key != "job_id" && (key is "id" or "tab" || key.EndsWith("_id", StringComparison.Ordinal));

    private static bool ValidateStringArray(JsonElement value)
    {
        if (value.ValueKind != JsonValueKind.Array || value.GetArrayLength() > 50)
            return false;
        foreach (var item in value.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.String || Encoding.UTF8.GetByteCount(item.GetString()!) > 4096)
                return false;
        }
        return true;
    }
}
