using System.Text;

namespace Mimpli.Windows.Terminal;

internal sealed record ConsoleCommand(string Executable, IReadOnlyList<string> Arguments, string? Directory = null,
    IReadOnlyDictionary<string, string>? Environment = null)
{
    internal StringBuilder CommandLine()
    {
        var command = new StringBuilder();
        AppendArgument(command, Executable);
        foreach (var argument in Arguments)
        {
            command.Append(' ');
            AppendArgument(command, argument);
        }
        return command;
    }

    private static void AppendArgument(StringBuilder command, string argument)
    {
        command.Append('"');
        var backslashes = 0;
        foreach (var character in argument)
        {
            if (character == '\\')
            {
                backslashes++;
                continue;
            }
            command.Append('\\', character == '"' ? backslashes * 2 + 1 : backslashes);
            command.Append(character);
            backslashes = 0;
        }
        command.Append('\\', backslashes * 2).Append('"');
    }
}
