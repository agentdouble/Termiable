using System.IO;
using System.IO.Pipes;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Termiable.Core.Control;

public sealed class ControlServer : IDisposable
{
    private readonly CancellationTokenSource stop = new();
    private readonly Func<ControlRequest, CancellationToken, Task<ControlResponse>> handler;
    private readonly byte[] expectedToken;
    private readonly Task[] workers;
    private readonly Socket? unixListener;
    private readonly string? unixSocketDirectory;
    public string Registration { get; }
    public ControlAddress Address { get; }

    public ControlServer(
        string directory,
        Func<ControlRequest, CancellationToken, Task<ControlResponse>> handler,
        bool preferUnixSocket = false)
    {
        this.handler = handler;
        var token = Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(32));
        expectedToken = Encoding.UTF8.GetBytes(token);

        var controlDirectory = Path.Combine(directory, "Control");
        Directory.CreateDirectory(controlDirectory);
        TryRestrictPermissions(controlDirectory, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        Registration = Path.Combine(controlDirectory, "access.json");

        var controlExe = ResolveControlExecutable();

        if (!OperatingSystem.IsWindows() || preferUnixSocket)
        {
            var uid = GetCurrentUidString();
            var shortId = Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(6));
            var runtimeRoot = SelectUnixSocketRoot();
            var folderName = uid.Length <= 16 ? $"mimpli-{uid}-{shortId}" : $"mimpli-{shortId}";
            unixSocketDirectory = Path.Combine(runtimeRoot, folderName);
            Directory.CreateDirectory(unixSocketDirectory);
            TryRestrictPermissions(unixSocketDirectory, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            var sockPath = Path.Combine(unixSocketDirectory, "control.sock");
            if (Encoding.UTF8.GetByteCount(sockPath) > 96)
                sockPath = Path.Combine(unixSocketDirectory, "c.s");
            unixListener = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
            unixListener.Bind(new UnixDomainSocketEndPoint(sockPath));
            TryRestrictPermissions(sockPath, UnixFileMode.UserRead | UnixFileMode.UserWrite);
            unixListener.Listen(32);

            Address = new ControlAddress(Pipe: null, Token: token, Executable: controlExe, Socket: sockPath);
            WriteRegistration(Address);
            workers = [Task.Run(AcceptUnixLoop)];
        }
        else
        {
            var pipe = "Mimpli-" + Guid.NewGuid().ToString("N");
            Address = new ControlAddress(Pipe: pipe, Token: token, Executable: controlExe, Socket: null);
            WriteRegistration(Address);
            workers = Enumerable.Range(0, 6).Select(_ => Task.Run(() => ServeNamedPipe(pipe))).ToArray();
        }
    }

    public static string ResolveControlExecutable()
    {
        var baseDir = AppContext.BaseDirectory;
        var name = OperatingSystem.IsWindows() ? "Mimpli.Control.exe" : "Mimpli.Control";
        var candidate = Path.Combine(baseDir, name);
        if (File.Exists(candidate)) return candidate;
        if (!OperatingSystem.IsWindows())
        {
            var dllCandidate = Path.Combine(baseDir, "Mimpli.Control.dll");
            if (File.Exists(dllCandidate)) return dllCandidate;
        }
        return candidate;
    }

    private void WriteRegistration(ControlAddress address)
    {
        var temporary = Registration + "." + Guid.NewGuid().ToString("N") + ".tmp";
        File.WriteAllBytes(temporary, JsonSerializer.SerializeToUtf8Bytes(address, ControlWire.Json));
        TryRestrictPermissions(temporary, UnixFileMode.UserRead | UnixFileMode.UserWrite);
        File.Move(temporary, Registration, overwrite: true);
    }

    private async Task AcceptUnixLoop()
    {
        while (!stop.IsCancellationRequested && unixListener is not null)
        {
            Socket? client = null;
            try
            {
                client = await unixListener.AcceptAsync(stop.Token).ConfigureAwait(false);
                _ = HandleUnixClient(client);
            }
            catch (OperationCanceledException)
            {
                client?.Dispose();
                break;
            }
            catch (ObjectDisposedException)
            {
                client?.Dispose();
                break;
            }
            catch
            {
                client?.Dispose();
            }
        }
    }

    private async Task HandleUnixClient(Socket client)
    {
        using (client)
        {
            try
            {
                await using var stream = new NetworkStream(client, ownsSocket: false);
                using var reader = new StreamReader(stream, Encoding.UTF8, detectEncodingFromByteOrderMarks: false, bufferSize: 16384, leaveOpen: true);
                using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop.Token);
                timeout.CancelAfter(TimeSpan.FromSeconds(100));

                var line = await reader.ReadLineAsync(timeout.Token).ConfigureAwait(false);
                if (string.IsNullOrWhiteSpace(line) || line.Length > ControlWire.Maximum) return;

                var request = JsonSerializer.Deserialize<ControlRequest>(line, ControlWire.Json);
                if (request is null) return;

                var response = await AuthorizeAndDispatch(request, timeout.Token).ConfigureAwait(false);
                var payload = JsonSerializer.SerializeToUtf8Bytes(response, ControlWire.Json);
                await stream.WriteAsync(payload, timeout.Token).ConfigureAwait(false);
                await stream.WriteAsync("\n"u8.ToArray(), timeout.Token).ConfigureAwait(false);
                await stream.FlushAsync(timeout.Token).ConfigureAwait(false);
            }
            catch
            {
                // Client disconnected or timed out.
            }
        }
    }

    private async Task ServeNamedPipe(string pipeName)
    {
        while (!stop.IsCancellationRequested)
        {
            await using var server = new NamedPipeServerStream(pipeName, PipeDirection.InOut,
                NamedPipeServerStream.MaxAllowedServerInstances, PipeTransmissionMode.Byte,
                PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
            try
            {
                await server.WaitForConnectionAsync(stop.Token).ConfigureAwait(false);
                using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop.Token);
                timeout.CancelAfter(TimeSpan.FromSeconds(100));
                var request = await ControlWire.ReadFramed<ControlRequest>(server, timeout.Token).ConfigureAwait(false);
                var response = await AuthorizeAndDispatch(request, timeout.Token).ConfigureAwait(false);
                await ControlWire.WriteFramed(server, response, timeout.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (stop.IsCancellationRequested) { break; }
            catch (Exception error) when (error is IOException or InvalidDataException or JsonException or OperationCanceledException) { }
        }
    }

    private async Task<ControlResponse> AuthorizeAndDispatch(ControlRequest request, CancellationToken token)
    {
        if (request.PaneId is null &&
            !CryptographicOperations.FixedTimeEquals(expectedToken, Encoding.UTF8.GetBytes(request.Token ?? "")))
        {
            return ControlResponse.Failure("Mimpli rejected an unauthorized local control token.");
        }

        try
        {
            return await handler(request, token).ConfigureAwait(false);
        }
        catch (Exception error)
        {
            return ControlResponse.Failure(error.GetBaseException().Message);
        }
    }

    private static void TryRestrictPermissions(string path, UnixFileMode mode)
    {
        if (OperatingSystem.IsWindows()) return;
        try { File.SetUnixFileMode(path, mode); }
        catch { /* filesystem may not support chmod */ }
    }

    private static string SelectUnixSocketRoot()
    {
        if (!OperatingSystem.IsWindows())
        {
            var xdg = Environment.GetEnvironmentVariable("XDG_RUNTIME_DIR");
            if (!string.IsNullOrWhiteSpace(xdg) &&
                Encoding.UTF8.GetByteCount(xdg) <= 48 &&
                Directory.Exists(xdg))
            {
                return xdg;
            }
            if (Directory.Exists("/tmp"))
                return "/tmp";
        }
        return Path.GetTempPath();
    }

    private static string GetCurrentUidString()
    {
        if (OperatingSystem.IsWindows()) return Environment.UserName;
        try
        {
            if (File.Exists("/proc/self/status"))
            {
                foreach (var line in File.ReadLines("/proc/self/status"))
                {
                    if (line.StartsWith("Uid:", StringComparison.Ordinal))
                        return line.Split(['\t', ' '], StringSplitOptions.RemoveEmptyEntries)[1];
                }
            }
        }
        catch { }
        return Environment.UserName;
    }

    public void Dispose()
    {
        stop.Cancel();
        try { unixListener?.Dispose(); } catch { }
        try { File.Delete(Registration); } catch { }
        if (unixSocketDirectory is not null)
        {
            try { Directory.Delete(unixSocketDirectory, recursive: true); } catch { }
        }
        try { Task.WaitAll(workers, TimeSpan.FromSeconds(1)); } catch { }
        stop.Dispose();
    }
}
