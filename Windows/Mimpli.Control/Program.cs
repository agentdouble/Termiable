using System.Text;
using System.Text.Json;
using Termiable.Core.Control;
using Termiable.Core.Identity;

Console.InputEncoding = Encoding.UTF8;
Console.OutputEncoding = new UTF8Encoding(false);
var environmentPath = Environment.GetEnvironmentVariable("MIMPLI_CONTROL_CONFIG");
var root = AppChannel.Directory(AppChannel.Current);
var config = string.IsNullOrWhiteSpace(environmentPath)
    ? Path.Combine(root, "Control", "access.json")
    : environmentPath;

try
{
    var parameters = args.AsSpan();
    while (parameters.Length > 0 && parameters[0].StartsWith("--", StringComparison.Ordinal))
    {
        var option = parameters[0];
        parameters = parameters[1..];
        if (option is "--dev" or "--prod")
        {
            config = Path.Combine(AppChannel.Directory(option[2..]), "Control", "access.json");
        }
        else if (option == "--config" && !parameters.IsEmpty)
        {
            config = parameters[0];
            parameters = parameters[1..];
        }
        else
        {
            throw new InvalidOperationException($"Unsupported option: {option}.");
        }
    }

    var values = parameters.ToArray();
    var commands = new Commands(ControlWire.NormalizeConfigPath(config));
    if (values is ["mcp"] or ["browser-mcp"])
        await commands.Mcp(values[0] == "browser-mcp");
    else
        Console.WriteLine(JsonSerializer.Serialize(await commands.Run(values), ControlWire.Json));
    return 0;
}
catch (Exception error)
{
    Console.Error.WriteLine(error is OperationCanceledException or TimeoutException
        ? "Termiable did not respond. Read state before retrying an action."
        : error.GetBaseException().Message);
    return 1;
}
