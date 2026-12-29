using System.Diagnostics;
using System.IO;
using System.Text;
using Termiable.Core.Terminal;

namespace Termiable.Core.Execution;

public sealed record CommandResult(int ExitCode, byte[] Stdout, byte[] Stderr)
{
    public string StdoutText => CommandRunner.Decode(Stdout);
    public string StderrText => CommandRunner.Decode(Stderr);
}

public static class CommandRunner
{
    public static async Task<CommandResult> Execute(
        ConsoleCommand command,
        byte[]? input = null,
        int seconds = 30,
        int maxOutputBytes = 32 * 1024 * 1024,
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
        if (!string.IsNullOrEmpty(command.Directory) && Directory.Exists(command.Directory))
            start.WorkingDirectory = command.Directory;
        if (command.Environment is not null)
        {
            foreach (var (key, value) in command.Environment)
            {
                if (value is null) start.Environment.Remove(key);
                else start.Environment[key] = value;
            }
        }
        foreach (var argument in command.Arguments)
            start.ArgumentList.Add(argument);

        using var process = Process.Start(start) ??
            throw new InvalidOperationException($"The process '{command.Executable}' could not be started.");
        using var output = new MemoryStream();
        using var errors = new MemoryStream();
        var token = timeout.Token;
        var readOutput = ReadBounded(process.StandardOutput.BaseStream, output, maxOutputBytes, token);
        var readError = ReadBounded(process.StandardError.BaseStream, errors, maxOutputBytes, token);
        try
        {
            await using (var standardInput = process.StandardInput.BaseStream)
            {
                if (input is { Length: > 0 })
                    await standardInput.WriteAsync(input, token).ConfigureAwait(false);
            }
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
            {
                try { process.Kill(entireProcessTree: true); }
                catch { /* already exited */ }
            }
        }

        return new(process.ExitCode, output.ToArray(), errors.ToArray());
    }

    public static async Task<byte[]> Run(
        ConsoleCommand command,
        byte[]? input = null,
        int seconds = 30,
        CancellationToken cancellation = default)
    {
        var result = await Execute(command, input, seconds, cancellation: cancellation).ConfigureAwait(false);
        if (result.ExitCode != 0)
        {
            var diagnostic = Decode(result.Stderr).Trim();
            if (diagnostic.Length == 0)
                diagnostic = Decode(result.Stdout).Trim();
            var message = diagnostic.Length == 0
                ? $"{Path.GetFileName(command.Executable)} exited with code {result.ExitCode}."
                : diagnostic;
            throw new InvalidOperationException(message);
        }
        return result.Stdout;
    }

    private static async Task ReadBounded(Stream source, MemoryStream destination, int maxBytes, CancellationToken token)
    {
        var buffer = new byte[65536];
        int length;
        while ((length = await source.ReadAsync(buffer, token).ConfigureAwait(false)) > 0)
        {
            if (destination.Length + length > maxBytes)
                throw new IOException($"Command output exceeds {maxBytes / (1024 * 1024)} MB.");
            destination.Write(buffer, 0, length);
        }
    }

    /// <summary>
    /// Decodes UTF-8 command output safely without corrupting NUL-delimited UTF-8 (e.g. git -z or find -print0).
    /// Only decodes UTF-16LE when an explicit UTF-16LE BOM is present.
    /// </summary>
    public static string Decode(byte[] bytes)
    {
        if (bytes.Length == 0) return "";
        if (bytes.AsSpan().StartsWith((ReadOnlySpan<byte>)[0xff, 0xfe]))
            return Encoding.Unicode.GetString(bytes).TrimStart('\uFEFF');
        if (bytes.AsSpan().StartsWith((ReadOnlySpan<byte>)[0xfe, 0xff]))
            return Encoding.BigEndianUnicode.GetString(bytes).TrimStart('\uFEFF');
        return Encoding.UTF8.GetString(bytes).TrimStart('\uFEFF');
    }

    /// <summary>
    /// Decodes output from wsl.exe host CLI commands (--list), which emit UTF-16LE without BOM on Windows.
    /// </summary>
    public static string DecodeWslHostOutput(byte[] bytes)
    {
        if (bytes.Length == 0) return "";
        if (bytes.AsSpan().StartsWith((ReadOnlySpan<byte>)[0xff, 0xfe]) ||
            (bytes.Length > 1 && bytes.Length % 2 == 0 && bytes[1] == 0))
            return Encoding.Unicode.GetString(bytes).TrimStart('\uFEFF');
        return Decode(bytes);
    }

    public static async Task<IReadOnlyList<WslDistributionInfo>> WslDistributionsVerboseAsync(CancellationToken cancellation = default)
    {
        if (!OperatingSystem.IsWindows() || !File.Exists(ExecutionLocation.WslExe))
            return [];

        try
        {
            var verbose = await Execute(new(ExecutionLocation.WslExe, ["--list", "--verbose"]), seconds: 8, cancellation: cancellation)
                .ConfigureAwait(false);
            if (verbose.ExitCode == 0)
            {
                var parsed = WslEnvironment.ParseVerboseList(DecodeWslHostOutput(verbose.Stdout));
                if (parsed.Count > 0)
                    return parsed;
            }
        }
        catch
        {
            // Fall through to quiet list fallback.
        }

        try
        {
            var quiet = await Execute(new(ExecutionLocation.WslExe, ["--list", "--quiet"]), seconds: 8, cancellation: cancellation)
                .ConfigureAwait(false);
            if (quiet.ExitCode == 0)
            {
                var names = WslEnvironment.ParseQuietList(DecodeWslHostOutput(quiet.Stdout));
                return names.Select((name, index) => new WslDistributionInfo(name, "Unknown", 2, index == 0)).ToArray();
            }
        }
        catch
        {
            // WSL is optional on Windows hosts.
        }

        return [];
    }

    public static async Task<string[]> WslDistributions(CancellationToken cancellation = default)
    {
        var list = await WslDistributionsVerboseAsync(cancellation).ConfigureAwait(false);
        return list.Select(static d => d.Name).ToArray();
    }
}
