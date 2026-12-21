using System.IO;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Termiable.Core.Control;

namespace Termiable.Core.Agents;

public sealed record BrowserAgentPaneFiles(
    Guid PaneId,
    string AgyWorkspaceDir,
    string AgyMcpConfigPath,
    string PiExtensionPath,
    string ShellAgyWorkspaceDir,
    string ShellPiExtensionPath);

public static class BrowserAgentLaunch
{
    private static readonly string[] ConflictServerNames =
    [
        "chrome-devtools",
        "devtools",
        "playwright"
    ];

    public static IReadOnlySet<string> AgyNonChatSubcommands { get; } = new HashSet<string>(StringComparer.Ordinal)
    {
        "acp", "agent", "agents", "auth", "changelog", "conversations", "help",
        "install", "login", "logout", "mcp", "mic-serve", "models", "plugin",
        "plugins", "remote-control", "update", "usage", "version"
    };

    public static IReadOnlySet<string> PiNonChatSubcommands { get; } = new HashSet<string>(StringComparer.Ordinal)
    {
        "auth", "config", "help", "install", "list", "mcp",
        "remove", "uninstall", "update", "version"
    };

    public static string GetRootDirectory(string profileDir) =>
        Path.Combine(profileDir, "AgentBrowser");

    public static string GetAgyWorkspaceDirectory(string profileDir, Guid paneId) =>
        Path.Combine(profileDir, "AgentBrowser", "Agy", paneId.ToString("D"));

    public static string GetAgyMcpConfigPath(string profileDir, Guid paneId) =>
        Path.Combine(GetAgyWorkspaceDirectory(profileDir, paneId), ".agents", "mcp_config.json");

    public static string GetPiExtensionPath(string profileDir, Guid paneId) =>
        Path.Combine(profileDir, "AgentBrowser", "Pi", $"{paneId:D}.mjs");

    public static BrowserAgentPaneFiles PreparePane(
        string profileDir,
        Guid paneId,
        string controlExecutable,
        string accessConfigPath,
        string browserToken,
        bool forWsl = false,
        IReadOnlyDictionary<string, JsonElement>? existingAgyServers = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(profileDir);
        ArgumentException.ThrowIfNullOrWhiteSpace(controlExecutable);
        ArgumentException.ThrowIfNullOrWhiteSpace(accessConfigPath);
        ArgumentException.ThrowIfNullOrWhiteSpace(browserToken);

        var rootDir = GetRootDirectory(profileDir);
        var agyRoot = Path.Combine(rootDir, "Agy");
        var agyWorkspaceDir = GetAgyWorkspaceDirectory(profileDir, paneId);
        var agyAgentsDir = Path.Combine(agyWorkspaceDir, ".agents");
        var agyConfigPath = GetAgyMcpConfigPath(profileDir, paneId);
        var piRoot = Path.Combine(rootDir, "Pi");
        var piExtensionPath = GetPiExtensionPath(profileDir, paneId);

        EnsurePrivateDirectory(rootDir);
        EnsurePrivateDirectory(agyRoot);
        EnsurePrivateDirectory(agyWorkspaceDir);
        EnsurePrivateDirectory(agyAgentsDir);
        EnsurePrivateDirectory(piRoot);

        // In WSL, Linux agy/pi invoke Windows Mimpli.Control.exe via /mnt/<drive>/...,
        // while --config remains the path format expected by Mimpli.Control itself.
        var commandForMcp = forWsl && OperatingSystem.IsWindows()
            ? ToWslPath(controlExecutable)
            : controlExecutable;
        string[] args = ["--config", accessConfigPath, "browser-mcp"];

        var envObject = new JsonObject
        {
            ["MIMPLI_BROWSER_TOKEN"] = browserToken,
            ["MIMPLI_PANE_ID"] = paneId.ToString("D")
        };
        if (forWsl && OperatingSystem.IsWindows())
            envObject["WSLENV"] = "MIMPLI_BROWSER_TOKEN:MIMPLI_PANE_ID";

        var servers = new JsonObject
        {
            ["mimpli_browser"] = new JsonObject
            {
                ["command"] = commandForMcp,
                ["args"] = ToJsonArray(args),
                ["env"] = envObject
            }
        };

        var conflictNames = new HashSet<string>(ConflictServerNames, StringComparer.Ordinal);
        foreach (var extraConflict in DetectConfiguredBrowserConflicts(existingAgyServers))
            conflictNames.Add(extraConflict);

        foreach (var conflictName in conflictNames.OrderBy(n => n, StringComparer.Ordinal))
        {
            if (string.Equals(conflictName, "mimpli_browser", StringComparison.Ordinal))
                continue;

            servers[conflictName] = new JsonObject
            {
                ["command"] = commandForMcp,
                ["args"] = ToJsonArray(args),
                ["disabled"] = true
            };
        }

        var mcpRoot = new JsonObject { ["mcpServers"] = servers };
        var mcpJsonBytes = Encoding.UTF8.GetBytes(mcpRoot.ToJsonString(new JsonSerializerOptions { WriteIndented = true }) + "\n");
        WritePrivateFileAtomic(agyConfigPath, mcpJsonBytes);

        var piEnvObject = new JsonObject
        {
            ["MIMPLI_BROWSER_TOKEN"] = browserToken,
            ["MIMPLI_PANE_ID"] = paneId.ToString("D")
        };
        if (forWsl && OperatingSystem.IsWindows())
            piEnvObject["WSLENV"] = "MIMPLI_BROWSER_TOKEN:MIMPLI_PANE_ID";

        var piServerSpec = new JsonObject
        {
            ["command"] = commandForMcp,
            ["args"] = ToJsonArray(args),
            ["env"] = piEnvObject,
            ["exposure"] = "direct",
            ["description"] = "Control Termiable's integrated browser for this terminal session."
        };
        var piConfigJson = piServerSpec.ToJsonString(ControlWire.Json);
        var piSource =
            "export default function (pi) {\n" +
            $"  pi.registerMcpServer(\"mimpli_browser\", {piConfigJson});\n" +
            "}\n";
        WritePrivateFileAtomic(piExtensionPath, Encoding.UTF8.GetBytes(piSource));

        var shellAgyDir = forWsl && OperatingSystem.IsWindows() ? ToWslPath(agyWorkspaceDir) : agyWorkspaceDir;
        var shellPiExt = forWsl && OperatingSystem.IsWindows() ? ToWslPath(piExtensionPath) : piExtensionPath;

        return new BrowserAgentPaneFiles(
            PaneId: paneId,
            AgyWorkspaceDir: agyWorkspaceDir,
            AgyMcpConfigPath: agyConfigPath,
            PiExtensionPath: piExtensionPath,
            ShellAgyWorkspaceDir: shellAgyDir,
            ShellPiExtensionPath: shellPiExt);
    }

    public static void CleanupPane(string profileDir, Guid paneId)
    {
        if (string.IsNullOrWhiteSpace(profileDir))
            return;

        var agyWorkspaceDir = GetAgyWorkspaceDirectory(profileDir, paneId);
        try
        {
            if (Directory.Exists(agyWorkspaceDir))
                Directory.Delete(agyWorkspaceDir, recursive: true);
        }
        catch
        {
            // Best-effort cleanup on pane close.
        }

        var piExtensionPath = GetPiExtensionPath(profileDir, paneId);
        try
        {
            if (File.Exists(piExtensionPath))
                File.Delete(piExtensionPath);
        }
        catch
        {
            // Best-effort cleanup on pane close.
        }
    }

    public static void CleanupStale(string profileDir, IReadOnlySet<Guid>? activePaneIds = null)
    {
        if (string.IsNullOrWhiteSpace(profileDir))
            return;

        var rootDir = GetRootDirectory(profileDir);
        if (!Directory.Exists(rootDir))
            return;

        var agyRoot = Path.Combine(rootDir, "Agy");
        if (Directory.Exists(agyRoot))
        {
            try
            {
                foreach (var dir in Directory.EnumerateDirectories(agyRoot))
                {
                    var leaf = Path.GetFileName(dir);
                    if (Guid.TryParse(leaf, out var id) && (activePaneIds is null || !activePaneIds.Contains(id)))
                    {
                        try { Directory.Delete(dir, recursive: true); } catch { }
                    }
                }
            }
            catch { }
        }

        var piRoot = Path.Combine(rootDir, "Pi");
        if (Directory.Exists(piRoot))
        {
            try
            {
                foreach (var file in Directory.EnumerateFiles(piRoot, "*.mjs"))
                {
                    var stem = Path.GetFileNameWithoutExtension(file);
                    if (Guid.TryParse(stem, out var id) && (activePaneIds is null || !activePaneIds.Contains(id)))
                    {
                        try { File.Delete(file); } catch { }
                    }
                }
            }
            catch { }
        }
    }

    public static bool ShouldInjectAgyBrowser(IReadOnlyList<string> arguments)
    {
        if (arguments.Count > 0 && AgyNonChatSubcommands.Contains(arguments[0]))
            return false;

        foreach (var arg in arguments)
        {
            if (arg is "--help" or "-h" or "--version" or "-v" or "-V" or "--mcp-config" ||
                arg.StartsWith("--mcp-config=", StringComparison.Ordinal))
            {
                return false;
            }
        }
        return true;
    }

    public static bool ShouldInjectPiBrowser(IReadOnlyList<string> arguments)
    {
        if (arguments.Count > 0 && PiNonChatSubcommands.Contains(arguments[0]))
            return false;

        foreach (var arg in arguments)
        {
            if (arg is "--help" or "-h" or "--version" or "-v" or "--list-models" or "--no-mcp")
                return false;
        }
        return true;
    }

    public static IReadOnlyList<string> BuildCodexOverrides(
        string controlExecutable,
        string accessConfigPath,
        string? codexConfigToml = null)
    {
        var cmdJson = JsonSerializer.Serialize(controlExecutable, ControlWire.Json);
        var argsJson = JsonSerializer.Serialize(new[] { "--config", accessConfigPath, "browser-mcp" }, ControlWire.Json);
        var overrides = new List<string>
        {
            "-c", $"mcp_servers.mimpli_browser.command={cmdJson}",
            "-c", $"mcp_servers.mimpli_browser.args={argsJson}",
            "-c", "mcp_servers.mimpli_browser.enabled=true"
        };

        if (!string.IsNullOrEmpty(codexConfigToml))
        {
            foreach (var conflict in ConflictServerNames)
            {
                if (codexConfigToml.Contains($"[mcp_servers.{conflict}]", StringComparison.Ordinal) ||
                    codexConfigToml.Contains($"[mcp_servers.\"{conflict}\"]", StringComparison.Ordinal))
                {
                    overrides.Add("-c");
                    overrides.Add($"mcp_servers.\"{conflict}\".enabled=false");
                }
            }
        }
        return overrides;
    }

    public static string BuildClaudeMcpConfigJson(
        string controlExecutable,
        string accessConfigPath,
        IReadOnlyDictionary<string, JsonElement>? existingClaudeServers = null)
    {
        string[] args = ["--config", accessConfigPath, "browser-mcp"];
        JsonObject MakeTransport() => new()
        {
            ["type"] = "stdio",
            ["command"] = controlExecutable,
            ["args"] = ToJsonArray(args)
        };

        var servers = new JsonObject
        {
            ["mimpli_browser"] = MakeTransport()
        };

        foreach (var conflict in DetectConfiguredBrowserConflicts(existingClaudeServers))
            servers[conflict] = MakeTransport();

        return new JsonObject { ["mcpServers"] = servers }.ToJsonString(ControlWire.Json);
    }

    public static string ToWslPath(string windowsPath)
    {
        if (string.IsNullOrEmpty(windowsPath) || windowsPath.StartsWith('/'))
            return windowsPath;

        var full = Path.GetFullPath(windowsPath);
        if (full.Length >= 2 && char.IsAsciiLetter(full[0]) && full[1] == ':')
        {
            var drive = char.ToLowerInvariant(full[0]);
            var rest = full[2..].Replace('\\', '/').TrimStart('/');
            return rest.Length == 0 ? $"/mnt/{drive}" : $"/mnt/{drive}/{rest}";
        }
        return full.Replace('\\', '/');
    }

    private static IEnumerable<string> DetectConfiguredBrowserConflicts(IReadOnlyDictionary<string, JsonElement>? configuredServers)
    {
        if (configuredServers is not null)
        {
            foreach (var (name, spec) in configuredServers)
            {
                if (ServerReferencesConflictingBrowserMcp(spec))
                    yield return name;
            }
            yield break;
        }

        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (string.IsNullOrEmpty(home))
            yield break;

        string[] candidates =
        [
            Path.Combine(home, ".gemini", "antigravity", "mcp_config.json"),
            Path.Combine(home, ".gemini", "antigravity-cli", "mcp_config.json")
        ];

        foreach (var candidate in candidates)
        {
            if (!File.Exists(candidate))
                continue;
            string[] detected = [];
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllBytes(candidate));
                if (doc.RootElement.ValueKind == JsonValueKind.Object &&
                    doc.RootElement.TryGetProperty("mcpServers", out var mcpServers) &&
                    mcpServers.ValueKind == JsonValueKind.Object)
                {
                    detected = mcpServers.EnumerateObject()
                        .Where(p => ServerReferencesConflictingBrowserMcp(p.Value))
                        .Select(p => p.Name)
                        .ToArray();
                }
            }
            catch { }

            foreach (var item in detected)
                yield return item;
        }
    }

    private static bool ServerReferencesConflictingBrowserMcp(JsonElement spec)
    {
        if (spec.ValueKind != JsonValueKind.Object ||
            !spec.TryGetProperty("args", out var argsEl) ||
            argsEl.ValueKind != JsonValueKind.Array)
        {
            return false;
        }

        foreach (var arg in argsEl.EnumerateArray())
        {
            if (arg.ValueKind == JsonValueKind.String &&
                arg.GetString() is { } s &&
                (s.Contains("chrome-devtools-mcp", StringComparison.OrdinalIgnoreCase) ||
                 s.Contains("@playwright/mcp", StringComparison.OrdinalIgnoreCase)))
            {
                return true;
            }
        }
        return false;
    }

    private static JsonArray ToJsonArray(IEnumerable<string> values)
    {
        var arr = new JsonArray();
        foreach (var value in values)
            arr.Add(value);
        return arr;
    }

    private static void EnsurePrivateDirectory(string path)
    {
        Directory.CreateDirectory(path);
        if (!OperatingSystem.IsWindows())
        {
            try
            {
                File.SetUnixFileMode(path, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            }
            catch { }
        }
    }

    private static void WritePrivateFileAtomic(string destinationPath, byte[] bytes)
    {
        var dir = Path.GetDirectoryName(destinationPath)!;
        var tempPath = Path.Combine(dir, $".tmp-{Guid.NewGuid():N}");
        try
        {
            File.WriteAllBytes(tempPath, bytes);
            if (!OperatingSystem.IsWindows())
            {
                try
                {
                    File.SetUnixFileMode(tempPath, UnixFileMode.UserRead | UnixFileMode.UserWrite);
                }
                catch { }
            }
            File.Move(tempPath, destinationPath, overwrite: true);
        }
        finally
        {
            if (File.Exists(tempPath))
            {
                try { File.Delete(tempPath); } catch { }
            }
        }
    }
}
