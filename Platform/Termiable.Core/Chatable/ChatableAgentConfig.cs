using System.IO;
using System.Text;
using System.Text.Json;
using Termiable.Core.Execution;
using Termiable.Core.Terminal;

namespace Termiable.Core.Chatable;

/// <param name="Efforts">Efforts this model accepts: <c>null</c> = any effort of the agent, empty = none can be passed.</param>
public sealed record ChatableModelOption(string Id, string Label, IReadOnlyList<string>? Efforts = null);

public sealed record ChatableAgentConfigSnapshot(
    ChatableAgentKind Agent,
    string? ConfiguredModel,
    string? ConfiguredEffort,
    IReadOnlyList<ChatableModelOption> AvailableModels,
    IReadOnlyList<string> AvailableEfforts,
    bool IsFallback = false)
{
    /// <summary><c>false</c> while the agent's model list is unknown: a model missing from it may still exist.</summary>
    public bool HasModelCatalog { get; init; } = true;

    /// <summary><c>false</c> once the agent is known to be missing from the machine, or signed out.</summary>
    public bool IsAvailable { get; init; } = true;

    public ChatableModelOption? Option(string? model) => model is null
        ? null
        : AvailableModels.FirstOrDefault(option => string.Equals(option.Id, model, StringComparison.OrdinalIgnoreCase));

    /// <summary>Same, for a model that may be written by its display name, as AGY does in its own settings.</summary>
    public ChatableModelOption? OptionNamed(string? model) => Option(model) ?? (model is null
        ? null
        : AvailableModels.FirstOrDefault(option => string.Equals(option.Label, model, StringComparison.OrdinalIgnoreCase)));

    /// <summary><c>null</c> = the agent's own default model. When that one is known to be gone, the first the agent offers.</summary>
    public string? FallbackModel =>
        HasModelCatalog && ConfiguredModel is not null && OptionNamed(ConfiguredModel) is null
            ? AvailableModels.FirstOrDefault()?.Id
            : null;
}

/// <summary>
/// Discovers available models and reasoning effort options (<c>low</c>, <c>medium</c>, <c>high</c>, <c>xhigh</c> / <c>max</c>)
/// for <c>agy</c> (<c>~/.gemini/antigravity-cli/settings.json</c> + <c>agy models</c>),
/// <c>claude</c> (<c>~/.claude/settings.json</c> + <c>opus</c>/<c>sonnet</c>/<c>haiku</c>),
/// and <c>codex</c> (<c>~/.codex/config.toml</c> <c>model</c> &amp; <c>model_reasoning_effort</c> + <c>~/.codex/models_cache.json</c>)
/// across Local (Windows &amp; Linux), WSL, and SSH.
/// </summary>
public static class ChatableAgentConfig
{
    private static readonly IReadOnlyList<ChatableModelOption> BuiltInClaudeModels =
    [
        new("opus", "Opus"),
        new("sonnet", "Sonnet"),
        new("haiku", "Haiku")
    ];

    public static IReadOnlyList<ChatableModelOption> BuiltInCodexModels { get; } =
    [
        new("gpt-6.3-astra", "GPT-6.3-Astra", ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"]),
        new("gpt-6.2-sol", "GPT-6.2-Sol", ["low", "medium", "high", "xhigh", "max", "ultra"]),
        new("gpt-6.1-terra", "GPT-6.1 Terra", ["low", "medium", "high", "xhigh", "max", "ultra"]),
        new("gpt-6-luna", "GPT-6-Luna", ["low", "medium", "high", "xhigh", "max"])
    ];

    public static IReadOnlyList<string> DefaultEfforts(ChatableAgentKind agent) => agent switch
    {
        ChatableAgentKind.Agy => ["none", "low", "medium", "high", "xhigh", "max"],
        ChatableAgentKind.Claude => ["low", "medium", "high", "xhigh", "max"],
        ChatableAgentKind.Codex => ["minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
        _ => ["low", "medium", "high", "xhigh"]
    };

    public static string FormatEffortLabel(string effort) => effort.Trim().ToLowerInvariant() switch
    {
        "none" => "Aucun",
        "minimal" => "Minimal",
        "low" => "Low",
        "medium" => "Medium",
        "high" => "High",
        "xhigh" => "XHigh",
        "max" => "Max",
        "ultra" => "Ultra",
        "persistent" => "Persistent",
        _ => effort
    };

    /// <summary>
    /// Fast zero-subprocess local settings read so UI selectors populate synchronously on tab switch.
    /// </summary>
    public static ChatableAgentConfigSnapshot LoadLocalQuick(ChatableAgentKind agent, string? homeDirectory = null)
    {
        var home = string.IsNullOrWhiteSpace(homeDirectory)
            ? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)
            : homeDirectory;

        switch (agent)
        {
            case ChatableAgentKind.Agy:
            {
                var path = Path.Combine(home, ".gemini", "antigravity-cli", "settings.json");
                var (model, effort) = ParseAgySettings(TryReadBytes(path));
                return AgySnapshot(model, effort, discovered: []);
            }
            case ChatableAgentKind.Claude:
            {
                var path = Path.Combine(home, ".claude", "settings.json");
                var (model, effort) = ParseClaudeSettings(TryReadBytes(path));
                var models = BuildClaudeModelsList(model);
                return new ChatableAgentConfigSnapshot(agent, model, effort, models, DefaultEfforts(agent));
            }
            case ChatableAgentKind.Codex:
            default:
            {
                var path = Path.Combine(home, ".codex", "config.toml");
                var (model, effort) = ParseCodexConfig(TryReadText(path));
                return CodexSnapshot(model, effort, ParseCodexModelsCache(TryReadBytes(Path.Combine(home, ".codex", "models_cache.json"))));
            }
        }
    }

    public static async Task<ChatableAgentConfigSnapshot> ResolveAsync(
        ChatableAgentKind agent,
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        bool includeCliDiscovery = true,
        CancellationToken cancellation = default)
    {
        if (location.Kind == HostKind.Local)
            return await ResolveLocalAsync(agent, includeCliDiscovery, cancellation).ConfigureAwait(false);

        return await ResolvePosixHostAsync(agent, location, connections, includeCliDiscovery, cancellation).ConfigureAwait(false);
    }

    private static async Task<ChatableAgentConfigSnapshot> ResolveLocalAsync(
        ChatableAgentKind agent,
        bool includeCliDiscovery,
        CancellationToken cancellation)
    {
        var quick = LoadLocalQuick(agent);
        if (agent != ChatableAgentKind.Agy || !includeCliDiscovery)
            return quick;

        var discovered = await FetchLocalAgyModelsAsync(cancellation).ConfigureAwait(false);
        return AgySnapshot(quick.ConfiguredModel, quick.ConfiguredEffort, discovered);
    }

    private static ChatableAgentConfigSnapshot AgySnapshot(string? model, string? effort, IReadOnlyList<ChatableModelOption> discovered) =>
        new(ChatableAgentKind.Agy, model, effort,
            discovered.Count > 0 || model is null ? discovered : [new(model, model, AgyEfforts(model))],
            DefaultEfforts(ChatableAgentKind.Agy))
        {
            HasModelCatalog = discovered.Count > 0
        };

    /// <summary>Known Codex models stand in while the live cache is absent; a cached catalog decides alone what can be chosen.</summary>
    private static ChatableAgentConfigSnapshot CodexSnapshot(string? model, string? effort, IReadOnlyList<ChatableModelOption> cache) =>
        new(ChatableAgentKind.Codex, model, effort,
            cache.Count > 0 ? cache : BuildCodexFallbackModelsList(model),
            DefaultEfforts(ChatableAgentKind.Codex))
        {
            HasModelCatalog = cache.Count > 0
        };

    private static async Task<IReadOnlyList<ChatableModelOption>> FetchLocalAgyModelsAsync(CancellationToken cancellation)
    {
        var agyExe = Executable.TryFind("agy");
        if (agyExe is null) return [];

        try
        {
            var env = new Dictionary<string, string?>(StringComparer.Ordinal)
            {
                ["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
            };
            if (string.IsNullOrEmpty(Environment.GetEnvironmentVariable("AGY_CLI_FORCE_FILE_TOKEN_STORAGE")) &&
                OperatingSystem.IsLinux())
            {
                env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1";
            }

            var cmd = new ConsoleCommand(agyExe, ["models"], Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), env);
            var res = await CommandRunner.Execute(cmd, seconds: 6, maxOutputBytes: 512 * 1024, cancellation: cancellation)
                .ConfigureAwait(false);
            return res.ExitCode == 0 ? ParseAgyModelsOutput(res.StdoutText) : [];
        }
        catch
        {
            return [];
        }
    }

    private static async Task<ChatableAgentConfigSnapshot> ResolvePosixHostAsync(
        ChatableAgentKind agent,
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        bool includeCliDiscovery,
        CancellationToken cancellation)
    {
        const string probeScript = """
            import json, os, shutil, subprocess, sys
            agent = sys.argv[1]
            discover = sys.argv[2] == "1"
            out = {"settings_json": None, "codex_toml": None, "codex_models": None, "models_raw": ""}
            if agent == "agy":
                p = os.path.expanduser("~/.gemini/antigravity-cli/settings.json")
                if os.path.isfile(p):
                    try: out["settings_json"] = open(p, "r", encoding="utf-8").read()
                    except Exception: pass
                if discover:
                    exe = shutil.which("agy")
                    if exe:
                        try:
                            env = dict(os.environ)
                            env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
                            env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = env.get("AGY_CLI_FORCE_FILE_TOKEN_STORAGE", "1")
                            proc = subprocess.run([exe, "models"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=6, env=env)
                            if proc.returncode == 0:
                                out["models_raw"] = proc.stdout
                        except Exception:
                            pass
            elif agent == "claude":
                p = os.path.expanduser("~/.claude/settings.json")
                if os.path.isfile(p):
                    try: out["settings_json"] = open(p, "r", encoding="utf-8").read()
                    except Exception: pass
            elif agent == "codex":
                p = os.path.expanduser("~/.codex/config.toml")
                if os.path.isfile(p):
                    try: out["codex_toml"] = open(p, "r", encoding="utf-8").read()
                    except Exception: pass
                try:
                    cache = json.load(open(os.path.expanduser("~/.codex/models_cache.json"), "r", encoding="utf-8"))
                    keys = ("slug", "display_name", "visibility", "supported_reasoning_levels")
                    out["codex_models"] = json.dumps({"models": [{k: m.get(k) for k in keys} for m in cache["models"]]})
                except Exception: pass
            print(json.dumps(out))
            """;

        try
        {
            var homeLoc = location with { Directory = "~" };
            ConsoleCommand cmd;
            var discoverArg = includeCliDiscovery ? "1" : "0";
            if (location.Kind == HostKind.Wsl)
            {
                var shellLine = ExecutionLocation.RemotePathExport +
                                Posix.Command(["python3", "-c", probeScript, agent.ToWireName(), discoverArg]);
                cmd = new ConsoleCommand(ExecutionLocation.WslExe,
                    ["--distribution", location.Distribution!, "--cd", "~", "--exec", "/bin/sh", "-c", shellLine]);
            }
            else
            {
                cmd = homeLoc.Command(connections, "python3", "-c", probeScript, agent.ToWireName(), discoverArg);
            }

            var raw = await CommandRunner.Run(cmd, seconds: 10, cancellation: cancellation).ConfigureAwait(false);
            using var doc = JsonDocument.Parse(raw);
            var root = doc.RootElement;

            var settingsRaw = root.TryGetProperty("settings_json", out var sEl) && sEl.ValueKind == JsonValueKind.String
                ? sEl.GetString()
                : null;
            var settingsBytes = !string.IsNullOrEmpty(settingsRaw) ? Encoding.UTF8.GetBytes(settingsRaw) : null;

            switch (agent)
            {
                case ChatableAgentKind.Agy:
                {
                    var (model, effort) = ParseAgySettings(settingsBytes);
                    var modelsRaw = root.TryGetProperty("models_raw", out var mEl) && mEl.ValueKind == JsonValueKind.String
                        ? mEl.GetString() ?? ""
                        : "";
                    return AgySnapshot(model, effort, ParseAgyModelsOutput(modelsRaw));
                }
                case ChatableAgentKind.Claude:
                {
                    var (model, effort) = ParseClaudeSettings(settingsBytes);
                    return new ChatableAgentConfigSnapshot(agent, model, effort, BuildClaudeModelsList(model), DefaultEfforts(agent));
                }
                case ChatableAgentKind.Codex:
                default:
                {
                    var toml = root.TryGetProperty("codex_toml", out var tEl) && tEl.ValueKind == JsonValueKind.String
                        ? tEl.GetString() ?? ""
                        : "";
                    var (model, effort) = ParseCodexConfig(toml);
                    var cache = root.TryGetProperty("codex_models", out var cEl) && cEl.ValueKind == JsonValueKind.String
                        ? Encoding.UTF8.GetBytes(cEl.GetString() ?? "")
                        : null;
                    return CodexSnapshot(model, effort, ParseCodexModelsCache(cache));
                }
            }
        }
        catch
        {
            IReadOnlyList<ChatableModelOption> fallbackModels = agent switch
            {
                ChatableAgentKind.Claude => BuiltInClaudeModels,
                ChatableAgentKind.Codex => BuiltInCodexModels,
                _ => []
            };
            return new ChatableAgentConfigSnapshot(
                Agent: agent,
                ConfiguredModel: null,
                ConfiguredEffort: null,
                AvailableModels: fallbackModels,
                AvailableEfforts: DefaultEfforts(agent),
                IsFallback: true)
            {
                HasModelCatalog = agent == ChatableAgentKind.Claude
            };
        }
    }

    // -------------------------------------------------------------------------
    // Pure Parsers (Unit-Testable)
    // -------------------------------------------------------------------------

    public static (string? Model, string? Effort) ParseAgySettings(byte[]? jsonBytes)
    {
        if (jsonBytes is null || jsonBytes.Length == 0)
            return (null, null);

        try
        {
            using var doc = JsonDocument.Parse(jsonBytes);
            if (doc.RootElement.ValueKind != JsonValueKind.Object)
                return (null, null);

            var model = TryGetCleanString(doc.RootElement, "model");
            var effort = TryGetCleanString(doc.RootElement, "effort") ?? InferEffortFromAgyModelLabel(model);
            return (model, effort);
        }
        catch
        {
            return (null, null);
        }
    }

    public static string? InferEffortFromAgyModelLabel(string? label)
    {
        if (string.IsNullOrWhiteSpace(label)) return null;
        var lower = label.Trim().ToLowerInvariant();
        foreach (var level in new[] { "xhigh", "high", "medium", "low", "max", "none" })
        {
            if (lower.Contains($"({level})", StringComparison.Ordinal) ||
                lower.EndsWith($"-{level}", StringComparison.Ordinal))
            {
                return level;
            }
        }
        return null;
    }

    /// <summary>
    /// An AGY model carries its effort in its identifier (<c>…-high</c>) and the CLI refuses any other;
    /// models without one, and display names, accept none.
    /// </summary>
    internal static IReadOnlyList<string> AgyEfforts(string model) =>
        !model.Contains('(') && InferEffortFromAgyModelLabel(model) is { } effort ? [effort] : [];

    /// <summary>Models Codex offers in its own picker, from the catalog it caches in <c>~/.codex/models_cache.json</c>.</summary>
    public static IReadOnlyList<ChatableModelOption> ParseCodexModelsCache(byte[]? jsonBytes)
    {
        if (jsonBytes is null || jsonBytes.Length == 0) return [];
        try
        {
            using var doc = JsonDocument.Parse(jsonBytes);
            if (doc.RootElement.ValueKind != JsonValueKind.Object ||
                !doc.RootElement.TryGetProperty("models", out var entries) || entries.ValueKind != JsonValueKind.Array)
                return [];

            var result = new List<ChatableModelOption>();
            foreach (var entry in entries.EnumerateArray())
            {
                if (entry.ValueKind != JsonValueKind.Object ||
                    TryGetCleanString(entry, "slug") is not { } slug || TryGetCleanString(entry, "visibility") != "list")
                    continue;
                string[]? efforts = null;
                if (entry.TryGetProperty("supported_reasoning_levels", out var levels) && levels.ValueKind == JsonValueKind.Array)
                {
                    efforts = [.. levels.EnumerateArray()
                        .Where(static level => level.ValueKind == JsonValueKind.Object)
                        .Select(static level => TryGetCleanString(level, "effort"))
                        .OfType<string>()];
                }
                result.Add(new ChatableModelOption(slug, TryGetCleanString(entry, "display_name") ?? slug, efforts));
            }
            return result;
        }
        catch (JsonException)
        {
            return [];
        }
    }

    public static IReadOnlyList<ChatableModelOption> ParseAgyModelsOutput(string? output)
    {
        if (string.IsNullOrWhiteSpace(output)) return [];

        var result = new List<ChatableModelOption>();
        var seen = new HashSet<string>(StringComparer.Ordinal);

        foreach (var rawLine in output.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
        {
            var trimmed = rawLine.Trim();
            var tab = trimmed.IndexOf('\t');
            if (tab <= 0 || tab >= trimmed.Length - 1)
                continue;

            var id = trimmed[..tab].Trim();
            var label = trimmed[(tab + 1)..].Trim();
            if (id.Length > 0 && label.Length > 0 && seen.Add(id))
                result.Add(new ChatableModelOption(id, label, AgyEfforts(id)));
        }

        return result;
    }

    public static (string? Model, string? Effort) ParseClaudeSettings(byte[]? jsonBytes)
    {
        if (jsonBytes is null || jsonBytes.Length == 0)
            return (null, null);

        try
        {
            using var doc = JsonDocument.Parse(jsonBytes);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
                return (null, null);

            var model = TryGetCleanString(root, "model");
            var effort = TryGetCleanString(root, "effortLevel") ?? TryGetCleanString(root, "reasoningEffort");
            if (effort is null &&
                root.TryGetProperty("modelSettings", out var modelSettings) &&
                modelSettings.ValueKind == JsonValueKind.Object)
            {
                foreach (var prop in modelSettings.EnumerateObject())
                {
                    if (prop.Value.ValueKind == JsonValueKind.Object &&
                        TryGetCleanString(prop.Value, "effortLevel") is { } nestedEffort)
                    {
                        effort = nestedEffort;
                        break;
                    }
                }
            }
            return (model, effort);
        }
        catch
        {
            return (null, null);
        }
    }

    public static (string? Model, string? Effort) ParseCodexConfig(string? toml)
    {
        if (string.IsNullOrWhiteSpace(toml))
            return (null, null);

        string? model = null;
        string? effort = null;

        foreach (var rawLine in toml.Split(['\r', '\n']))
        {
            var trimmed = rawLine.Trim();
            if (trimmed.Length == 0 || trimmed.StartsWith('#'))
                continue;
            if (trimmed.StartsWith('['))
                break; // Top-level keys only (before first TOML table header).

            var eq = trimmed.IndexOf('=');
            if (eq <= 0) continue;

            var key = trimmed[..eq].Trim();
            var value = StripTomlInlineComment(trimmed[(eq + 1)..]).Trim().Trim('"', '\'');
            if (value.Length == 0) continue;

            if (string.Equals(key, "model", StringComparison.Ordinal))
                model = value;
            else if (string.Equals(key, "model_reasoning_effort", StringComparison.Ordinal))
                effort = value;
        }

        return (model, effort);
    }

    private static string StripTomlInlineComment(string rawValue)
    {
        char? quote = null;
        var escaped = false;
        for (var i = 0; i < rawValue.Length; i++)
        {
            var ch = rawValue[i];
            if (escaped) { escaped = false; continue; }
            if (ch == '\\' && quote == '"') { escaped = true; continue; }
            if (quote is null && ch is '"' or '\'') { quote = ch; continue; }
            if (quote == ch) { quote = null; continue; }
            if (quote is null && ch == '#') return rawValue[..i];
        }
        return rawValue;
    }

    private static List<ChatableModelOption> BuildClaudeModelsList(string? configuredModel)
    {
        var list = new List<ChatableModelOption>(BuiltInClaudeModels);
        if (!string.IsNullOrEmpty(configuredModel) &&
            !list.Any(m => string.Equals(m.Id, configuredModel, StringComparison.OrdinalIgnoreCase)))
        {
            list.Insert(0, new ChatableModelOption(configuredModel, configuredModel));
        }
        return list;
    }

    private static List<ChatableModelOption> BuildCodexFallbackModelsList(string? configuredModel)
    {
        var list = new List<ChatableModelOption>(BuiltInCodexModels);
        if (!string.IsNullOrEmpty(configuredModel) &&
            !list.Any(m => string.Equals(m.Id, configuredModel, StringComparison.OrdinalIgnoreCase)))
        {
            list.Insert(0, new ChatableModelOption(configuredModel, configuredModel));
        }
        return list;
    }

    private static string? TryGetCleanString(JsonElement obj, string property)
    {
        if (!obj.TryGetProperty(property, out var el) || el.ValueKind != JsonValueKind.String)
            return null;
        var trimmed = el.GetString()?.Trim();
        return string.IsNullOrEmpty(trimmed) ? null : trimmed;
    }

    private static byte[]? TryReadBytes(string path)
    {
        try { return File.Exists(path) ? File.ReadAllBytes(path) : null; }
        catch { return null; }
    }

    private static string? TryReadText(string path)
    {
        try { return File.Exists(path) ? File.ReadAllText(path, Encoding.UTF8) : null; }
        catch { return null; }
    }
}
