using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using Mimpli.Windows.Terminal;

namespace Mimpli.Windows.Workspace;

internal sealed record UsageLimit(string Label, int Remaining, DateTimeOffset? Reset);
internal sealed record AgentUsageResult(UsageLimit[] Limits, string? Message = null);

internal static class AgentUsage
{
    private static readonly HttpClient Http = new(new SocketsHttpHandler { AllowAutoRedirect = false, UseCookies = false })
    {
        Timeout = TimeSpan.FromSeconds(12)
    };

    internal static async Task<AgentUsageResult> Codex(ExecutionLocation location)
    {
        try
        {
            const string payload = """
                {"id":1,"method":"initialize","params":{"clientInfo":{"name":"mimpli_usage","version":"1.0"}}}
                {"method":"initialized","params":{}}
                {"id":2,"method":"account/rateLimits/read"}
                """;
            var response = await JsonLine(Provider(location, "codex", "app-server"), payload + "\n").ConfigureAwait(false);
            if (!response.TryGetProperty("result", out var result))
                return new([], "Sign in to Codex.");
            var rateLimits = result.TryGetProperty("rateLimitsByLimitId", out var providers) &&
                providers.ValueKind == JsonValueKind.Object && providers.TryGetProperty("codex", out var codex)
                ? codex : result.GetProperty("rateLimits");
            List<UsageLimit> limits = [];
            foreach (var label in new[] { "primary", "secondary" })
            {
                if (!rateLimits.TryGetProperty(label, out var window) || window.ValueKind != JsonValueKind.Object ||
                    !window.TryGetProperty("usedPercent", out var percent) || !percent.TryGetDouble(out var used)) continue;
                var minutes = window.TryGetProperty("windowDurationMins", out var duration) && duration.TryGetInt32(out var value) ? value : 0;
                var text = minutes switch
                {
                    0 => label == "primary" ? "Session" : "Weekly", 10080 => "7 days",
                    _ when minutes % 60 == 0 => $"{minutes / 60} hours", _ => $"{minutes} minutes"
                };
                var reset = window.TryGetProperty("resetsAt", out var stamp) && stamp.TryGetInt64(out var epoch)
                    ? DateTimeOffset.FromUnixTimeSeconds(epoch) : (DateTimeOffset?)null;
                limits.Add(new(text, Remaining(used), reset));
            }
            return new(limits.ToArray());
        }
        catch (Exception) { return new([], "Codex usage unavailable."); }
    }

    internal static async Task<AgentUsageResult> Claude(ExecutionLocation location)
    {
        try
        {
            var token = await ClaudeToken(location).ConfigureAwait(false);
            if (token is null) return new([], "Sign in to Claude Code.");
            using var request = new HttpRequestMessage(HttpMethod.Get, "https://api.anthropic.com/api/oauth/usage");
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            request.Headers.Add("anthropic-beta", "oauth-2025-04-20");
            request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            request.Headers.UserAgent.ParseAdd("Mimpli/1.0");
            using var response = await Http.SendAsync(request).ConfigureAwait(false);
            if (response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden)
                return new([], "Open Claude Code to renew its session.");
            if (response.StatusCode == HttpStatusCode.TooManyRequests)
                return new([], "Claude Code usage is temporarily rate limited.");
            response.EnsureSuccessStatusCode();
            await using var stream = await response.Content.ReadAsStreamAsync().ConfigureAwait(false);
            using var document = await JsonDocument.ParseAsync(stream).ConfigureAwait(false);
            List<UsageLimit> limits = [];
            foreach (var (key, label) in new[] { ("five_hour", "5 hours"), ("seven_day", "7 days") })
            {
                if (!document.RootElement.TryGetProperty(key, out var value) || value.ValueKind != JsonValueKind.Object ||
                    !value.TryGetProperty("utilization", out var use) || !use.TryGetDouble(out var used)) continue;
                var reset = value.TryGetProperty("resets_at", out var time) && DateTimeOffset.TryParse(time.GetString(), out var stamp)
                    ? stamp : (DateTimeOffset?)null;
                limits.Add(new(label, Remaining(used), reset));
            }
            return new(limits.ToArray());
        }
        catch (Exception) { return new([], "Claude Code usage unavailable."); }
    }

    private static int Remaining(double used) => (int)Math.Floor(Math.Clamp(100 - used, 0, 100));

    private static async Task<string?> ClaudeToken(ExecutionLocation location)
    {
        var (token, expired) = await ReadClaudeToken(location).ConfigureAwait(false);
        if (!expired) return token;
        await CommandRunner.Run(Provider(location, "claude", "--safe-mode", "--init-only",
            "--settings", "{\"disableAllHooks\":true}"), seconds: 12).ConfigureAwait(false);
        return (await ReadClaudeToken(location).ConfigureAwait(false)).Token;
    }

    private static async Task<(string? Token, bool Expired)> ReadClaudeToken(ExecutionLocation location)
    {
        byte[] bytes;
        if (location.Kind == HostKind.Wsl)
        {
            var home = location with { Directory = "~" };
            bytes = await CommandRunner.Run(home.Command([], "/bin/sh", "-c",
                "cat -- \"${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json\""), seconds: 5).ConfigureAwait(false);
        }
        else
        {
            var root = Environment.GetEnvironmentVariable("CLAUDE_CONFIG_DIR");
            var path = Path.Combine(string.IsNullOrWhiteSpace(root) ? Path.Combine(ExecutionLocation.Home.Directory, ".claude") : root,
                ".credentials.json");
            if (!File.Exists(path) || new FileInfo(path).Length > 1_048_576) return (null, false);
            bytes = await File.ReadAllBytesAsync(path).ConfigureAwait(false);
        }
        try
        {
            using var document = JsonDocument.Parse(bytes);
            var oauth = document.RootElement.GetProperty("claudeAiOauth");
            if (oauth.TryGetProperty("expiresAt", out var expiration) && expiration.TryGetInt64(out var time) &&
                DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() >= time)
                return (null, true);
            return (oauth.GetProperty("accessToken").GetString(), false);
        }
        finally { Array.Clear(bytes); }
    }

    private static ConsoleCommand Provider(ExecutionLocation location, string agent, params string[] arguments)
    {
        if (location.Kind == HostKind.Wsl)
        {
            return (location with { Directory = "~" }).Command([], "/bin/sh",
                ["-c", "export PATH=\"$HOME/.local/bin:$PATH\"; exec \"$@\"", "mimpli", agent, .. arguments]);
        }
        var home = ExecutionLocation.Home.Directory;
        try { return new(Executable.Find(agent + ".exe", Path.Combine(home, ".local", "bin", agent + ".exe")), arguments, home); }
        catch (FileNotFoundException)
        {
            var powershell = Executable.Find("pwsh.exe", Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe"));
            var invocation = string.Join(' ', arguments.Select(argument => "'" + argument.Replace("'", "''") + "'"));
            var script = "[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); & " + agent + " " + invocation;
            return new(powershell, ["-NoLogo", "-NoProfile", "-EncodedCommand", Convert.ToBase64String(Encoding.Unicode.GetBytes(script))], home);
        }
    }

    private static async Task<JsonElement> JsonLine(ConsoleCommand command, string input)
    {
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(14));
        var info = new ProcessStartInfo(command.Executable)
        {
            WorkingDirectory = command.Directory ?? ExecutionLocation.Home.Directory, RedirectStandardInput = true,
            RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true, UseShellExecute = false,
            StandardInputEncoding = new UTF8Encoding(false), StandardOutputEncoding = Encoding.UTF8
        };
        foreach (var argument in command.Arguments) info.ArgumentList.Add(argument);
        using var process = Process.Start(info) ?? throw new InvalidOperationException("Agent CLI is unavailable.");
        process.ErrorDataReceived += (_, _) => { };
        process.BeginErrorReadLine();
        try
        {
            await process.StandardInput.WriteAsync(input.AsMemory(), deadline.Token).ConfigureAwait(false);
            await process.StandardInput.FlushAsync(deadline.Token).ConfigureAwait(false);
            var total = 0;
            while (await process.StandardOutput.ReadLineAsync(deadline.Token).ConfigureAwait(false) is { } line)
            {
                total += line.Length;
                if (total > 1_048_576) throw new IOException("Agent usage response is too large.");
                try
                {
                    var value = JsonSerializer.Deserialize<JsonElement>(line);
                    if (value.ValueKind == JsonValueKind.Object && value.TryGetProperty("id", out var id) &&
                        id.ValueKind == JsonValueKind.Number && id.TryGetInt32(out var identifier) && identifier == 2) return value;
                }
                catch (JsonException) { }
            }
            throw new IOException("Agent usage data was not returned.");
        }
        finally
        {
            if (!process.HasExited)
            {
                try { process.Kill(entireProcessTree: true); }
                catch (InvalidOperationException) when (process.HasExited) { }
            }
        }
    }
}
