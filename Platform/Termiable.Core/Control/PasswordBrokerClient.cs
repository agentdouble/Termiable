using System.IO;
using System.IO.Pipes;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;

namespace Termiable.Core.Control;

/// <summary>
/// Client for the Password for Agents companion ("mimpli-v1" protocol v1).
/// Connects via same-user Unix domain socket on Linux/macOS or CurrentUserOnly Named Pipe on Windows.
/// Never reads or exposes raw passwords.
/// </summary>
public static class PasswordBrokerClient
{
    public const int MaxPayloadBytes = 131072;

    public static string? FindUnixSocketPath()
    {
        if (Environment.GetEnvironmentVariable("MIMPLI_PFA_SOCKET") is { Length: > 0 } env && File.Exists(env))
            return env;
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (OperatingSystem.IsMacOS())
        {
            var mac = Path.Combine(home, "Library", "Application Support", "PasswordForAgents", "broker.sock");
            return File.Exists(mac) ? mac : null;
        }
        var xdgRuntime = Environment.GetEnvironmentVariable("XDG_RUNTIME_DIR");
        if (!string.IsNullOrEmpty(xdgRuntime))
        {
            var runtimeSock = Path.Combine(xdgRuntime, "password-for-agents", "broker.sock");
            if (File.Exists(runtimeSock)) return runtimeSock;
        }
        var xdgData = Environment.GetEnvironmentVariable("XDG_DATA_HOME") ?? Path.Combine(home, ".local", "share");
        var dataSock = Path.Combine(xdgData, "PasswordForAgents", "broker.sock");
        if (File.Exists(dataSock)) return dataSock;
        var configSock = Path.Combine(home, ".config", "PasswordForAgents", "broker.sock");
        return File.Exists(configSock) ? configSock : null;
    }

    public static bool IsAvailable()
    {
        if (OperatingSystem.IsWindows())
        {
            var pipeName = Environment.GetEnvironmentVariable("MIMPLI_PFA_PIPE") ?? "PasswordForAgents-mimpli-v1";
            return File.Exists(@"\\.\pipe\" + pipeName);
        }
        return FindUnixSocketPath() is not null;
    }

    public static async Task<JsonElement> SendAsync(string operation, object? arguments = null, CancellationToken cancellation = default)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        timeout.CancelAfter(TimeSpan.FromSeconds(65));

        var requestJson = JsonSerializer.Serialize(new
        {
            channel = "mimpli-v1",
            operation,
            arguments = arguments ?? new { }
        }, ControlWire.Json);

        string responseLine;
        if (OperatingSystem.IsWindows())
        {
            var pipeName = Environment.GetEnvironmentVariable("MIMPLI_PFA_PIPE") ?? "PasswordForAgents-mimpli-v1";
            try
            {
                await using var pipe = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut,
                    PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
                await pipe.ConnectAsync(1500, timeout.Token).ConfigureAwait(false);
                await using var writer = new StreamWriter(pipe, new UTF8Encoding(false), leaveOpen: true);
                await writer.WriteLineAsync(requestJson.AsMemory(), timeout.Token).ConfigureAwait(false);
                await writer.FlushAsync(timeout.Token).ConfigureAwait(false);
                using var reader = new StreamReader(pipe, Encoding.UTF8, false, 16384, leaveOpen: true);
                responseLine = await reader.ReadLineAsync(timeout.Token).ConfigureAwait(false) ?? "";
            }
            catch (Exception ex) when (ex is IOException or TimeoutException or OperationCanceledException)
            {
                throw new InvalidOperationException(
                    "Connect a compatible Password for Agents companion on Windows before using approved accounts.");
            }
        }
        else
        {
            var sockPath = FindUnixSocketPath()
                ?? throw new InvalidOperationException(
                    "Open and pair Password for Agents before using approved accounts.");
            using var socket = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
            await socket.ConnectAsync(new UnixDomainSocketEndPoint(sockPath), timeout.Token).ConfigureAwait(false);
            await using var stream = new NetworkStream(socket, ownsSocket: false);
            var payload = Encoding.UTF8.GetBytes(requestJson + "\n");
            await stream.WriteAsync(payload, timeout.Token).ConfigureAwait(false);
            await stream.FlushAsync(timeout.Token).ConfigureAwait(false);
            using var reader = new StreamReader(stream, Encoding.UTF8, false, 16384, leaveOpen: true);
            responseLine = await reader.ReadLineAsync(timeout.Token).ConfigureAwait(false) ?? "";
        }

        if (string.IsNullOrWhiteSpace(responseLine) || Encoding.UTF8.GetByteCount(responseLine) > MaxPayloadBytes)
            throw new InvalidOperationException("Invalid Password for Agents broker response.");

        using var doc = JsonDocument.Parse(responseLine);
        var root = doc.RootElement.Clone();
        if (!root.TryGetProperty("ok", out var ok) || !ok.GetBoolean())
        {
            var err = root.TryGetProperty("error", out var e) && e.ValueKind == JsonValueKind.String
                ? e.GetString()!
                : "Password for Agents denied the request.";
            throw new InvalidOperationException(err);
        }
        if (operation is "connect" or "state" or "ui")
        {
            if (!root.TryGetProperty("protocol", out var proto) || proto.GetInt32() != 1)
                throw new InvalidOperationException("Incompatible Password for Agents protocol version.");
        }
        return root;
    }
}
