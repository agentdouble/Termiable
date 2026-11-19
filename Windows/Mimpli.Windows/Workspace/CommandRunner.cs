using System.Diagnostics;
using System.IO;
using System.Text;
using Mimpli.Windows.Terminal;

namespace Mimpli.Windows.Workspace;

internal static class CommandRunner
{
    internal static async Task<byte[]> Run(ConsoleCommand command, byte[]? input = null, int seconds = 30,
        CancellationToken cancellation = default)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        timeout.CancelAfter(TimeSpan.FromSeconds(seconds));
        var start = new ProcessStartInfo(command.Executable)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        if (command.Directory is not null) start.WorkingDirectory = command.Directory;
        if (command.Environment is not null)
            foreach (var (key, value) in command.Environment) start.Environment[key] = value;
        foreach (var argument in command.Arguments) start.ArgumentList.Add(argument);
        using var process = Process.Start(start) ?? throw new InvalidOperationException("The process could not be started.");
        using var output = new MemoryStream();
        using var errors = new MemoryStream();
        var token = timeout.Token;
        var readOutput = ReadBounded(process.StandardOutput.BaseStream, output, token);
        var readError = ReadBounded(process.StandardError.BaseStream, errors, token);
        try
        {
            using (var standardInput = process.StandardInput.BaseStream)
                if (input is not null)
                    await standardInput.WriteAsync(input, token).ConfigureAwait(false);
            await process.WaitForExitAsync(token).ConfigureAwait(false);
            await Task.WhenAll(readOutput, readError).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (!cancellation.IsCancellationRequested)
        {
            throw new TimeoutException($"{Path.GetFileName(command.Executable)} timed out.");
        }
        finally
        {
            if (!process.HasExited)
                process.Kill(entireProcessTree: true);
        }
        if (process.ExitCode != 0)
        {
            var diagnostic = Decode(errors.ToArray()).Trim();
            var message = diagnostic.Length == 0 ? $"{Path.GetFileName(command.Executable)} exited with code {process.ExitCode}." : diagnostic;
            throw new InvalidOperationException(message);
        }
        return output.ToArray();
    }

    private static async Task ReadBounded(Stream source, MemoryStream destination, CancellationToken token)
    {
        var buffer = new byte[65536];
        int length;
        while ((length = await source.ReadAsync(buffer, token).ConfigureAwait(false)) > 0)
        {
            if (destination.Length + length > 32 * 1024 * 1024)
                throw new IOException("Command output exceeds 32 MB.");
            destination.Write(buffer, 0, length);
        }
    }

    internal static string Decode(byte[] bytes)
    {
        if (bytes.AsSpan().StartsWith(new byte[] { 0xff, 0xfe }) ||
            (bytes.Length > 1 && bytes.Length % 2 == 0 && bytes[1] == 0))
            return Encoding.Unicode.GetString(bytes).TrimStart('\uFEFF');
        return Encoding.UTF8.GetString(bytes).TrimStart('\uFEFF');
    }

    internal static async Task<string[]> WslDistributions(CancellationToken cancellation = default)
    {
        var output = await Run(new(ExecutionLocation.WslExe, ["--list", "--quiet"]), cancellation: cancellation)
            .ConfigureAwait(false);
        return Decode(output).Split(['\r', '\n'], StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);
    }
}
