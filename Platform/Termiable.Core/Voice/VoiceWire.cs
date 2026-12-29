using System.Text.Json;
using System.Text.Json.Serialization;

namespace Termiable.Core.Voice;

/// <summary>What the application asks of <c>Mimpli.Voice</c>, one JSON object per line.</summary>
public sealed record VoiceRequest(string Op, string? Language = null, string? Prompt = null)
{
    public const string Start = "start";
    public const string Stop = "stop";
    public const string Cancel = "cancel";
}

/// <summary>What <c>Mimpli.Voice</c> answers, one JSON object per line.</summary>
public sealed record VoiceEvent(string Event)
{
    public const string Recording = "recording";
    public const string Level = "level";
    public const string Transcribing = "transcribing";
    public const string Transcript = "transcript";
    public const string Download = "download";
    public const string ModelReady = "model-ready";
    public const string Cancelled = "cancelled";
    public const string Failed = "failed";

    /// <summary>Loudness between 0 and 1.</summary>
    public double? Value { get; init; }
    public string? Text { get; init; }
    public string? Message { get; init; }
    public string? Device { get; init; }
    public long? Received { get; init; }
    public long? Total { get; init; }
    public long? AudioMs { get; init; }
    public long? ElapsedMs { get; init; }
}

public static class VoiceWire
{
    private static readonly JsonSerializerOptions Options = new(JsonSerializerDefaults.Web)
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    public static string Write<T>(T message) => JsonSerializer.Serialize(message, Options);

    /// <summary>Null for a line that is not a message: native libraries may print to the same stream.</summary>
    public static T? Read<T>(string line) where T : class
    {
        if (!line.StartsWith('{'))
            return null;
        try
        {
            return JsonSerializer.Deserialize<T>(line, Options);
        }
        catch (JsonException)
        {
            return null;
        }
    }
}
