using System.IO;
using System.IO.Pipes;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Mimpli.Windows.Control;

internal sealed class ControlServer : IDisposable
{
    private readonly Func<ControlRequest, CancellationToken, Task<ControlResponse>> handler;
    private readonly CancellationTokenSource cancellation = new();
    private readonly string registration;
    private readonly ControlAddress address;
    private readonly Task[] workers;

    internal string Registration => registration;
    internal string Executable => address.Executable;

    internal ControlServer(string directory, Func<ControlRequest, CancellationToken, Task<ControlResponse>> handler)
    {
        this.handler = handler;
        var root = Path.Combine(directory, "Control");
        Directory.CreateDirectory(root);
        registration = Path.Combine(root, "access.json");
        address = new("Mimpli-" + Guid.NewGuid().ToString("N"), Token(), Path.Combine(AppContext.BaseDirectory, "Mimpli.Control.exe"));
        var temporary = registration + "." + Guid.NewGuid().ToString("N");
        try
        {
            File.WriteAllBytes(temporary, JsonSerializer.SerializeToUtf8Bytes(address, ControlWire.Json));
            File.Move(temporary, registration, true);
        }
        finally { File.Delete(temporary); }
        var token = cancellation.Token;
        workers = Enumerable.Range(0, 6).Select(_ => Task.Run(() => Accept(token))).ToArray();
    }

    internal static string Token() => Convert.ToHexString(RandomNumberGenerator.GetBytes(32));

    internal static bool Matches(string supplied, string expected) =>
        supplied.Length == expected.Length && CryptographicOperations.FixedTimeEquals(Encoding.UTF8.GetBytes(supplied), Encoding.UTF8.GetBytes(expected));

    private async Task Accept(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            try
            {
                await using var pipe = new NamedPipeServerStream(address.Pipe, PipeDirection.InOut, 6, PipeTransmissionMode.Byte,
                    PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
                await pipe.WaitForConnectionAsync(token).ConfigureAwait(false);
                using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
                timeout.CancelAfter(TimeSpan.FromSeconds(95));
                var request = await ControlWire.Read<ControlRequest>(pipe, timeout.Token).ConfigureAwait(false);
                if (string.IsNullOrEmpty(request.Tool) || string.IsNullOrEmpty(request.Token)) continue;
                var response = request.PaneId.HasValue || Matches(request.Token, address.Token)
                    ? await handler(request, timeout.Token).ConfigureAwait(false)
                    : ControlResponse.Failure("Invalid Mimpli control access.");
                await ControlWire.Write(pipe, response, timeout.Token).ConfigureAwait(false);
            }
            catch (Exception error) when (error is IOException or OperationCanceledException or JsonException)
            {
                if (!token.IsCancellationRequested) await Task.Delay(30, token).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            }
        }
    }

    public void Dispose()
    {
        cancellation.Cancel();
        try
        {
            var installed = JsonSerializer.Deserialize<ControlAddress>(File.ReadAllBytes(registration), ControlWire.Json);
            if (installed?.Pipe == address.Pipe) File.Delete(registration);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { }
        _ = Task.WhenAll(workers).ContinueWith(task =>
        {
            _ = task.Exception;
            cancellation.Dispose();
        }, TaskScheduler.Default);
    }
}
