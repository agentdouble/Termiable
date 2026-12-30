using System.IO;
using System.Text;
using System.Text.Json;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;

namespace Termiable.Core.Agents;

public enum McpTransport
{
    Stdio,
    Http,
    Sse
}

public static class McpTransportExtensions
{
    public static string ToLabel(this McpTransport transport) => transport switch
    {
        McpTransport.Http => "http",
        McpTransport.Sse => "sse",
        _ => "stdio"
    };
}

public enum McpScope
{
    Cto,
    Workers
}

public sealed record McpServerEntry(
    string Name,
    ChatableAgentKind Runtime,
    IReadOnlyList<McpScope> Scopes,
    McpTransport Transport,
    string TargetSummary,
    bool IsEnabled,
    string SourcePath);

public sealed record McpWorkersMode(
    string Summary,
    IReadOnlyList<ChatableAgentKind> Runtimes)
{
    public static McpWorkersMode Fixed(ChatableAgentKind agent) =>
        new(agent.DisplayTitle(), [agent]);

    public static McpWorkersMode Dynamic(IReadOnlyList<ChatableAgentKind> agents) =>
        new($"Mode dynamique ({string.Join(", ", agents.Select(static a => a.DisplayTitle()))})", agents);

    public static McpWorkersMode Automatic(IReadOnlyList<ChatableAgentKind> agents) =>
        new($"Auto ({string.Join(", ", agents.Select(static a => a.DisplayTitle()))})", agents);
}

public sealed record McpInspectionContext(
    ChatableAgentKind CtoRuntime,
    McpWorkersMode WorkersMode)
{
    public IReadOnlyList<ChatableAgentKind> WorkerRuntimes => WorkersMode.Runtimes;

    public static McpInspectionContext FromCtoState(
        ChatableAgentKind ctoRuntime,
        CtoWorkerSettings? workerSettings = null)
    {
        workerSettings ??= new CtoWorkerSettings();
        if (workerSettings.IsDynamic)
        {
            var profiles = workerSettings.ResolveProfiles(ctoRuntime);
            var ordered = profiles.Select(static p => p.Agent).Distinct().ToArray();
            return new McpInspectionContext(ctoRuntime, McpWorkersMode.Dynamic(ordered.Length > 0 ? ordered : [ctoRuntime]));
        }
        if (workerSettings.Agent is { } fixedAgent)
            return new McpInspectionContext(ctoRuntime, McpWorkersMode.Fixed(fixedAgent));
        return new McpInspectionContext(ctoRuntime, McpWorkersMode.Automatic(CtoAgentChoices.Agents));
    }
}

public sealed record McpInspectionSnapshot(
    McpInspectionContext Context,
    IReadOnlyList<McpServerEntry> Servers)
{
    public IReadOnlyList<McpServerEntry> CtoServers =>
        Servers.Where(static s => s.Scopes.Contains(McpScope.Cto)).ToArray();

    public IReadOnlyList<McpServerEntry> WorkerServers =>
        Servers.Where(static s => s.Scopes.Contains(McpScope.Workers)).ToArray();
}

/// <summary>
/// Read-only inspector discovering MCP servers configured for AGY, Claude, Codex, OpenCode, and Pi
/// without ever exposing environment variables, Authorization headers, API keys, or tokens.
/// Mirrors <c>Sources/ChatableModule/MCPServerInspector.swift</c>.
/// </summary>
public static class McpServerInspector
{
    private static readonly ChatableAgentKind[] RuntimeOrder =
    [
        ChatableAgentKind.Agy,
        ChatableAgentKind.Claude,
        ChatableAgentKind.Codex,
        ChatableAgentKind.OpenCode,
        ChatableAgentKind.Pi
    ];

    private static readonly string[] AgyConfigRelativePaths =
    [
        ".gemini/antigravity/mcp_config.json",
        ".gemini/config/mcp_config.json",
        ".gemini/settings.json",
        ".gemini/antigravity-cli/settings.json"
    ];

    private static readonly string[] ClaudeConfigRelativePaths =
    [
        ".claude.json",
        ".claude/settings.json"
    ];

    private const string CodexConfigRelativePath = ".codex/config.toml";

    private static readonly string[] OpenCodeConfigRelativePaths =
    [
        ".config/opencode/opencode.jsonc",
        ".config/opencode/opencode.json"
    ];

    private const string PiConfigRelativePath = ".pi/agent/mcp.json";

    private static readonly HashSet<string> LauncherCommands = new(StringComparer.OrdinalIgnoreCase)
    {
        "npx", "uvx", "uv", "node", "python", "python3", "bun", "bunx", "deno", "docker", "sh", "bash", "zsh"
    };

    private static readonly string[] SensitiveKeywords =
    [
        "token", "secret", "key", "password", "passwd", "pwd", "auth", "bearer", "cookie", "credential", "header"
    ];

    private static readonly string[] SecretPrefixes =
    [
        "sk-", "pk-", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "xoxb-", "xoxp-", "xoxa-", "aiza", "eyj", "bearer "
    ];

    public static McpInspectionSnapshot Inspect(
        string? homeDirectory = null,
        McpInspectionContext? context = null)
    {
        var home = string.IsNullOrWhiteSpace(homeDirectory)
            ? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)
            : homeDirectory;
        var ctx = context ?? McpInspectionContext.FromCtoState(ChatableAgentKind.Agy);
        var entries = new List<McpServerEntry>();

        // 1. AGY
        var seenAgy = new HashSet<string>(StringComparer.Ordinal);
        foreach (var rel in AgyConfigRelativePaths)
        {
            var data = TryReadBytes(Path.Combine(home, rel.Replace('/', Path.DirectorySeparatorChar)));
            if (data is null) continue;
            foreach (var item in ParseJsonMcpConfig(data, ChatableAgentKind.Agy, "~/" + rel, ctx))
            {
                if (seenAgy.Add(item.Name))
                    entries.Add(item);
            }
        }

        // 2. Claude
        var claudeDisabled = ParseClaudeDisabledServerNames(
            TryReadBytes(Path.Combine(home, ".claude", "settings.json")));
        var seenClaude = new HashSet<string>(StringComparer.Ordinal);
        foreach (var rel in ClaudeConfigRelativePaths)
        {
            var data = TryReadBytes(Path.Combine(home, rel.Replace('/', Path.DirectorySeparatorChar)));
            if (data is null) continue;
            foreach (var item in ParseJsonMcpConfig(data, ChatableAgentKind.Claude, "~/" + rel, ctx, claudeDisabled))
            {
                if (seenClaude.Add(item.Name))
                    entries.Add(item);
            }
        }

        // 3. Codex
        var codexText = TryReadText(Path.Combine(home, ".codex", "config.toml"));
        if (!string.IsNullOrWhiteSpace(codexText))
            entries.AddRange(ParseCodexToml(codexText, "~/" + CodexConfigRelativePath, ctx));

        // 4. OpenCode
        var seenOpenCode = new HashSet<string>(StringComparer.Ordinal);
        foreach (var rel in OpenCodeConfigRelativePaths)
        {
            var data = TryReadBytes(Path.Combine(home, rel.Replace('/', Path.DirectorySeparatorChar)));
            if (data is null) continue;
            foreach (var item in ParseOpenCodeMcpConfig(data, "~/" + rel, ctx))
            {
                if (seenOpenCode.Add(item.Name))
                    entries.Add(item);
            }
        }

        // 5. Pi
        var piData = TryReadBytes(Path.Combine(home, ".pi", "agent", "mcp.json"));
        if (piData is not null)
            entries.AddRange(ParseJsonMcpConfig(piData, ChatableAgentKind.Pi, "~/" + PiConfigRelativePath, ctx));

        entries.Sort((a, b) =>
        {
            var ai = Array.IndexOf(RuntimeOrder, a.Runtime);
            var bi = Array.IndexOf(RuntimeOrder, b.Runtime);
            if (ai != bi) return ai.CompareTo(bi);
            return StringComparer.OrdinalIgnoreCase.Compare(a.Name, b.Name);
        });

        return new McpInspectionSnapshot(ctx, entries);
    }

    public static IReadOnlyList<McpScope> ScopesFor(ChatableAgentKind runtime, McpInspectionContext context)
    {
        var scopes = new List<McpScope>(2);
        if (context.CtoRuntime == runtime)
            scopes.Add(McpScope.Cto);
        if (context.WorkerRuntimes.Contains(runtime))
            scopes.Add(McpScope.Workers);
        return scopes;
    }

    public static IReadOnlyList<McpServerEntry> ParseJsonMcpConfig(
        byte[] utf8Json,
        ChatableAgentKind runtime,
        string sourcePath,
        McpInspectionContext context,
        IReadOnlySet<string>? disabledNames = null)
    {
        try
        {
            using var doc = JsonDocument.Parse(utf8Json, new JsonDocumentOptions { CommentHandling = JsonCommentHandling.Skip, AllowTrailingCommas = true });
            if (doc.RootElement.ValueKind != JsonValueKind.Object ||
                !doc.RootElement.TryGetProperty("mcpServers", out var servers) ||
                servers.ValueKind != JsonValueKind.Object)
            {
                return [];
            }

            var resolvedScopes = ScopesFor(runtime, context);
            var result = new List<McpServerEntry>();

            foreach (var prop in servers.EnumerateObject().OrderBy(static p => p.Name, StringComparer.OrdinalIgnoreCase))
            {
                if (prop.Value.ValueKind != JsonValueKind.Object) continue;
                var cfg = prop.Value;
                var rawType = GetStr(cfg, "type") ?? GetStr(cfg, "transport");
                var rawUrl = GetStr(cfg, "serverUrl") ?? GetStr(cfg, "httpUrl") ?? GetStr(cfg, "url");
                var rawCommand = GetStr(cfg, "command");
                var rawArgs = GetStringArray(cfg, "args");

                var transport = DetectTransport(rawType, rawUrl, rawCommand);
                var target = SummarizeTarget(transport, rawUrl, rawCommand, rawArgs);

                var isEnabled = true;
                if (TryGetBool(cfg, "disabled", out var disabled))
                    isEnabled = !disabled;
                else if (TryGetBool(cfg, "enabled", out var enabled))
                    isEnabled = enabled;
                if (disabledNames is not null && disabledNames.Contains(prop.Name))
                    isEnabled = false;

                result.Add(new McpServerEntry(prop.Name, runtime, resolvedScopes, transport, target, isEnabled, sourcePath));
            }
            return result;
        }
        catch
        {
            return [];
        }
    }

    public static IReadOnlyList<McpServerEntry> ParseOpenCodeMcpConfig(
        byte[] utf8Jsonc,
        string sourcePath,
        McpInspectionContext context)
    {
        try
        {
            using var doc = JsonDocument.Parse(utf8Jsonc, new JsonDocumentOptions { CommentHandling = JsonCommentHandling.Skip, AllowTrailingCommas = true });
            if (doc.RootElement.ValueKind != JsonValueKind.Object ||
                !doc.RootElement.TryGetProperty("mcp", out var mcp) ||
                mcp.ValueKind != JsonValueKind.Object)
            {
                return [];
            }

            var servers = mcp.TryGetProperty("servers", out var nested) && nested.ValueKind == JsonValueKind.Object
                ? nested
                : mcp;
            var resolvedScopes = ScopesFor(ChatableAgentKind.OpenCode, context);
            var result = new List<McpServerEntry>();

            foreach (var prop in servers.EnumerateObject().OrderBy(static p => p.Name, StringComparer.OrdinalIgnoreCase))
            {
                if (prop.Value.ValueKind != JsonValueKind.Object) continue;
                var cfg = prop.Value;
                var rawType = GetStr(cfg, "type")?.ToLowerInvariant();
                var rawUrl = GetStr(cfg, "url");

                string? rawCommand;
                string[] rawArgs;
                if (cfg.TryGetProperty("command", out var cmdEl) && cmdEl.ValueKind == JsonValueKind.Array)
                {
                    var items = cmdEl.EnumerateArray()
                        .Where(static e => e.ValueKind == JsonValueKind.String)
                        .Select(static e => e.GetString()!)
                        .ToArray();
                    rawCommand = items.FirstOrDefault();
                    rawArgs = items.Length > 1 ? items[1..] : [];
                }
                else
                {
                    rawCommand = GetStr(cfg, "command");
                    rawArgs = GetStringArray(cfg, "args");
                }

                var explicitType = rawType switch
                {
                    "local" => "stdio",
                    "remote" => "http",
                    _ => rawType
                };
                var transport = DetectTransport(explicitType, rawUrl, rawCommand);
                var target = SummarizeTarget(transport, rawUrl, rawCommand, rawArgs);

                var isEnabled = true;
                if (TryGetBool(cfg, "disabled", out var disabled))
                    isEnabled = !disabled;
                else if (TryGetBool(cfg, "enabled", out var enabled))
                    isEnabled = enabled;

                result.Add(new McpServerEntry(prop.Name, ChatableAgentKind.OpenCode, resolvedScopes, transport, target, isEnabled, sourcePath));
            }
            return result;
        }
        catch
        {
            return [];
        }
    }

    public static IReadOnlyList<McpServerEntry> ParseCodexToml(
        string toml,
        string sourcePath,
        McpInspectionContext context)
    {
        var builders = new Dictionary<string, CodexBuilder>(StringComparer.Ordinal);
        string? currentServer = null;
        var ignoringSubtable = false;
        var multilineArgsActive = false;
        var multilineArgsBuffer = new StringBuilder();

        void FlushMultilineArgs()
        {
            if (!multilineArgsActive || currentServer is null) return;
            builders[currentServer].Args = ParseTomlStringArray(multilineArgsBuffer.ToString());
            multilineArgsActive = false;
            multilineArgsBuffer.Clear();
        }

        foreach (var rawLine in toml.Replace("\r\n", "\n", StringComparison.Ordinal).Split('\n'))
        {
            var line = StripTomlComment(rawLine).Trim();
            if (line.Length == 0) continue;

            if (multilineArgsActive)
            {
                multilineArgsBuffer.Append(' ').Append(line);
                if (line.Contains(']'))
                    FlushMultilineArgs();
                continue;
            }

            if (line.StartsWith('[') && line.EndsWith(']'))
            {
                var header = line[1..^1].Trim();
                if (ParseCodexMcpTableHeader(header) is { } parsed)
                {
                    if (parsed.IsSubtable)
                    {
                        currentServer = null;
                        ignoringSubtable = true;
                    }
                    else
                    {
                        currentServer = parsed.ServerName;
                        ignoringSubtable = false;
                        if (!builders.ContainsKey(currentServer))
                            builders[currentServer] = new CodexBuilder();
                    }
                }
                else
                {
                    currentServer = null;
                    ignoringSubtable = false;
                }
                continue;
            }

            if (ignoringSubtable || currentServer is null)
                continue;

            var eq = line.IndexOf('=');
            if (eq <= 0) continue;

            var key = line[..eq].Trim();
            var value = line[(eq + 1)..].Trim();
            var builder = builders[currentServer];

            switch (key)
            {
                case "command":
                    builder.Command = UnquoteTomlString(value);
                    break;
                case "url":
                case "http_url":
                case "server_url":
                    builder.Url = UnquoteTomlString(value);
                    break;
                case "type":
                case "transport":
                    builder.Type = UnquoteTomlString(value);
                    break;
                case "enabled":
                    builder.Enabled = ParseTomlBool(value);
                    break;
                case "disabled":
                    builder.Disabled = ParseTomlBool(value);
                    break;
                case "args":
                    if (value.StartsWith('['))
                    {
                        if (value.Contains(']'))
                            builder.Args = ParseTomlStringArray(value);
                        else
                        {
                            multilineArgsActive = true;
                            multilineArgsBuffer.Clear().Append(value);
                        }
                    }
                    break;
            }
        }
        FlushMultilineArgs();

        var resolvedScopes = ScopesFor(ChatableAgentKind.Codex, context);
        return builders.Keys
            .OrderBy(static k => k, StringComparer.OrdinalIgnoreCase)
            .Select(name =>
            {
                var b = builders[name];
                var transport = DetectTransport(b.Type, b.Url, b.Command);
                var target = SummarizeTarget(transport, b.Url, b.Command, b.Args);
                var isEnabled = b.Disabled.HasValue
                    ? !b.Disabled.Value
                    : (b.Enabled ?? true);
                return new McpServerEntry(name, ChatableAgentKind.Codex, resolvedScopes, transport, target, isEnabled, sourcePath);
            })
            .ToArray();
    }

    /// <summary>Strips userinfo, query parameters, fragments, and secret-like path segments from a URL.</summary>
    public static string SanitizeUrl(string? raw)
    {
        var trimmed = (raw ?? "").Trim();
        if (trimmed.Length == 0) return "—";

        if (Uri.TryCreate(trimmed, UriKind.Absolute, out var uri) && !string.IsNullOrEmpty(uri.Host))
        {
            var portPart = uri.IsDefaultPort ? "" : $":{uri.Port}";
            var safePath = SanitizeUrlPath(uri.AbsolutePath);
            return $"{uri.Scheme}://{uri.Host}{portPart}{safePath}";
        }

        var fallback = trimmed;
        var q = fallback.IndexOf('?');
        if (q >= 0) fallback = fallback[..q];
        var f = fallback.IndexOf('#');
        if (f >= 0) fallback = fallback[..f];
        var schemeIdx = fallback.IndexOf("://", StringComparison.Ordinal);
        if (schemeIdx >= 0)
        {
            var at = fallback.IndexOf('@', schemeIdx + 3);
            if (at >= 0)
                fallback = fallback[..(schemeIdx + 3)] + fallback[(at + 1)..];
        }
        return fallback.Length == 0 ? "—" : fallback;
    }

    /// <summary>Summarizes a stdio command without exposing secret arguments, tokens, or credentials.</summary>
    public static string SanitizeCommand(string? command, IReadOnlyList<string> args)
    {
        var trimmed = (command ?? "").Trim();
        if (trimmed.Length == 0) return "—";
        var baseName = Path.GetFileName(trimmed.Replace('\\', '/'));
        if (string.IsNullOrEmpty(baseName)) baseName = trimmed;

        if (!LauncherCommands.Contains(baseName))
            return baseName;

        var skipNext = false;
        foreach (var rawArg in args)
        {
            var token = (rawArg ?? "").Trim();
            if (token.Length == 0) continue;
            if (skipNext)
            {
                skipNext = false;
                continue;
            }
            if (token.StartsWith('-'))
            {
                if (!token.Contains('=') && TakesFollowingValue(token))
                    skipNext = true;
                continue;
            }
            if (LooksSensitive(token)) continue;
            if (token.StartsWith("http://", StringComparison.OrdinalIgnoreCase) ||
                token.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
            {
                return $"{baseName} {SanitizeUrl(token)}";
            }

            var displayArg = token.Contains('/') && !token.StartsWith('@')
                ? Path.GetFileName(token)
                : token;
            if (string.IsNullOrEmpty(displayArg) || LooksSensitive(displayArg))
                continue;
            return $"{baseName} {displayArg}";
        }
        return baseName;
    }

    private sealed class CodexBuilder
    {
        public string? Type;
        public string? Url;
        public string? Command;
        public string[] Args = [];
        public bool? Enabled;
        public bool? Disabled;
    }

    private static HashSet<string> ParseClaudeDisabledServerNames(byte[]? data)
    {
        var set = new HashSet<string>(StringComparer.Ordinal);
        if (data is null) return set;
        try
        {
            using var doc = JsonDocument.Parse(data);
            if (doc.RootElement.TryGetProperty("disabledMcpjsonServers", out var arr) && arr.ValueKind == JsonValueKind.Array)
            {
                foreach (var el in arr.EnumerateArray())
                {
                    if (el.ValueKind == JsonValueKind.String && el.GetString() is { Length: > 0 } s)
                        set.Add(s);
                }
            }
        }
        catch { }
        return set;
    }

    private static McpTransport DetectTransport(string? explicitType, string? url, string? command)
    {
        var cleanType = (explicitType ?? "").Trim().ToLowerInvariant();
        if (cleanType.Length > 0)
        {
            if (cleanType == "sse") return McpTransport.Sse;
            if (cleanType.Contains("http", StringComparison.Ordinal)) return McpTransport.Http;
            if (cleanType == "stdio") return McpTransport.Stdio;
        }
        var cleanUrl = (url ?? "").Trim();
        if (cleanUrl.Length > 0)
        {
            var lower = cleanUrl.ToLowerInvariant();
            return lower.Contains("/sse", StringComparison.Ordinal) || lower.EndsWith("sse", StringComparison.Ordinal)
                ? McpTransport.Sse
                : McpTransport.Http;
        }
        return McpTransport.Stdio;
    }

    private static string SummarizeTarget(McpTransport transport, string? url, string? command, IReadOnlyList<string> args) =>
        transport is McpTransport.Http or McpTransport.Sse
            ? (!string.IsNullOrWhiteSpace(url) ? SanitizeUrl(url) : SanitizeCommand(command, args))
            : (!string.IsNullOrWhiteSpace(command) ? SanitizeCommand(command, args) : SanitizeUrl(url));

    private static string SanitizeUrlPath(string path)
    {
        if (string.IsNullOrEmpty(path) || path == "/")
            return "";
        var segments = path.Split('/', StringSplitOptions.RemoveEmptyEntries)
            .Select(static seg => LooksLikePathSecret(seg) ? "…" : seg);
        return "/" + string.Join('/', segments);
    }

    private static bool LooksLikePathSecret(string segment)
    {
        var lower = segment.ToLowerInvariant();
        if (SecretPrefixes.Any(p => lower.StartsWith(p, StringComparison.Ordinal)))
            return true;
        return segment.Length >= 32 &&
               segment.All(static c => char.IsAsciiLetterOrDigit(c) || c is '_' or '-') &&
               segment.Any(char.IsAsciiDigit) &&
               segment.Any(char.IsAsciiLetter);
    }

    private static bool TakesFollowingValue(string flag)
    {
        var lower = flag.ToLowerInvariant();
        if (lower is "-e" or "--env" or "-h" or "--header" or "--from" or "-p" or "--package")
            return true;
        return SensitiveKeywords.Any(k => lower.Contains(k, StringComparison.Ordinal));
    }

    private static bool LooksSensitive(string token)
    {
        var lower = token.ToLowerInvariant();
        if (SecretPrefixes.Any(p => lower.StartsWith(p, StringComparison.Ordinal)))
            return true;
        var eq = lower.IndexOf('=');
        if (eq > 0)
        {
            var key = lower[..eq];
            if (SensitiveKeywords.Any(k => key.Contains(k, StringComparison.Ordinal)))
                return true;
        }
        return false;
    }

    private static (string ServerName, bool IsSubtable)? ParseCodexMcpTableHeader(string header)
    {
        const string prefix = "mcp_servers.";
        if (!header.StartsWith(prefix, StringComparison.Ordinal))
            return null;
        var remainder = header[prefix.Length..];
        if (remainder.Length == 0)
            return null;

        var segments = new List<string>();
        var current = new StringBuilder();
        char? quote = null;
        foreach (var ch in remainder)
        {
            if (quote is { } q)
            {
                if (ch == q) quote = null;
                else current.Append(ch);
            }
            else if (ch is '"' or '\'')
            {
                quote = ch;
            }
            else if (ch == '.')
            {
                var part = current.ToString().Trim();
                if (part.Length > 0) segments.Add(part);
                current.Clear();
            }
            else
            {
                current.Append(ch);
            }
        }
        var tail = current.ToString().Trim();
        if (tail.Length > 0) segments.Add(tail);
        if (segments.Count == 0) return null;
        return (segments[0], segments.Count > 1);
    }

    private static string StripTomlComment(string line)
    {
        var sb = new StringBuilder(line.Length);
        char? quote = null;
        var escaped = false;
        foreach (var ch in line)
        {
            if (quote is { } q)
            {
                sb.Append(ch);
                if (escaped) escaped = false;
                else if (ch == '\\' && q == '"') escaped = true;
                else if (ch == q) quote = null;
            }
            else
            {
                if (ch == '#') break;
                if (ch is '"' or '\'') quote = ch;
                sb.Append(ch);
            }
        }
        return sb.ToString();
    }

    private static string UnquoteTomlString(string raw)
    {
        var trimmed = raw.Trim();
        if (trimmed.Length >= 2 &&
            ((trimmed[0] == '"' && trimmed[^1] == '"') || (trimmed[0] == '\'' && trimmed[^1] == '\'')))
        {
            return trimmed[1..^1];
        }
        return trimmed;
    }

    private static bool? ParseTomlBool(string raw) => raw.Trim().ToLowerInvariant() switch
    {
        "true" => true,
        "false" => false,
        _ => null
    };

    private static string[] ParseTomlStringArray(string raw)
    {
        var open = raw.IndexOf('[');
        var close = raw.LastIndexOf(']');
        if (open < 0 || close <= open) return [];
        var body = raw[(open + 1)..close];
        var items = new List<string>();
        var current = new StringBuilder();
        char? quote = null;
        var escaped = false;
        foreach (var ch in body)
        {
            if (quote is { } q)
            {
                if (escaped) { current.Append(ch); escaped = false; }
                else if (ch == '\\' && q == '"') escaped = true;
                else if (ch == q) quote = null;
                else current.Append(ch);
            }
            else if (ch is '"' or '\'')
            {
                quote = ch;
            }
            else if (ch == ',')
            {
                var token = current.ToString().Trim();
                if (token.Length > 0) items.Add(token);
                current.Clear();
            }
            else if (!char.IsWhiteSpace(ch))
            {
                current.Append(ch);
            }
        }
        var last = current.ToString().Trim();
        if (last.Length > 0) items.Add(last);
        return items.ToArray();
    }

    private static string? GetStr(JsonElement el, string key) =>
        el.TryGetProperty(key, out var prop) && prop.ValueKind == JsonValueKind.String ? prop.GetString() : null;

    private static bool TryGetBool(JsonElement el, string key, out bool value)
    {
        if (el.TryGetProperty(key, out var prop) && prop.ValueKind is JsonValueKind.True or JsonValueKind.False)
        {
            value = prop.GetBoolean();
            return true;
        }
        value = false;
        return false;
    }

    private static string[] GetStringArray(JsonElement el, string key)
    {
        if (!el.TryGetProperty(key, out var prop) || prop.ValueKind != JsonValueKind.Array)
            return [];
        return prop.EnumerateArray()
            .Where(static e => e.ValueKind == JsonValueKind.String)
            .Select(static e => e.GetString()!)
            .ToArray();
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
