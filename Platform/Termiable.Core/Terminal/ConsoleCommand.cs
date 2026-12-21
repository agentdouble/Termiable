using System.Text;

namespace Termiable.Core.Terminal;

public sealed record ConsoleCommand(
    string Executable,
    IReadOnlyList<string> Arguments,
    string? Directory = null,
    IReadOnlyDictionary<string, string?>? Environment = null)
{
    public StringBuilder CommandLine()
    {
        var line = new StringBuilder();
        AppendWin32Argument(line, Executable);
        foreach (var argument in Arguments)
        {
            line.Append(' ');
            AppendWin32Argument(line, argument);
        }
        return line;
    }

    private static void AppendWin32Argument(StringBuilder output, string value)
    {
        if (value.Length > 0 && value.All(c => !char.IsWhiteSpace(c) && c != '"'))
        {
            output.Append(value);
            return;
        }
        output.Append('"');
        var slashes = 0;
        foreach (var character in value)
        {
            if (character == '\\')
            {
                slashes++;
                continue;
            }
            if (character == '"')
            {
                output.Append('\\', slashes * 2 + 1);
                output.Append('"');
                slashes = 0;
                continue;
            }
            output.Append('\\', slashes);
            output.Append(character);
            slashes = 0;
        }
        output.Append('\\', slashes * 2);
        output.Append('"');
    }
}

public sealed record TerminalExitInfo(int ExitCode, Exception? Error);

public interface ITerminalProcess : IDisposable
{
    int ProcessId { get; }
    bool Send(byte[] bytes);
    void Resize(short columns, short rows, short pixelWidth = 0, short pixelHeight = 0);
    string? TryGetForegroundDirectory();
    IReadOnlyList<int> GetForegroundPids();
    IReadOnlyList<string> GetForegroundOpenFiles();
    bool IsForegroundShell();
}
