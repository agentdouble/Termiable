using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using Termiable.Core.Execution;
using Termiable.Core.Terminal;

namespace Termiable.Core.Agents;

public sealed class AgentUsageService
{
    private static readonly (int Major, int Minor, int Patch) MinimumAgyVersion = (1, 1, 11);

    private static readonly string[] AgySignInMarkers =
    [
        "authentication required",
        "authentication failed",
        "please visit the url to log in",
        "select login method",
        "not logged in",
        "not signed in",
        "unauthenticated",
        "login required",
        "please log in",
        "please sign in",
        "keyring auth: timed out"
    ];

    private static readonly string[] AgyRateLimitMarkers =
    [
        "rate limit",
        "too many requests",
        "resource_exhausted"
    ];

    private static readonly HttpClient SharedHttp = new(new SocketsHttpHandler
    {
        AllowAutoRedirect = false,
        UseCookies = false,
        PooledConnectionLifetime = TimeSpan.FromMinutes(5)
    })
    {
        Timeout = TimeSpan.FromSeconds(15)
    };

    private const string CodexJsonRpcPayload =
        "{\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"mimpli_usage\",\"version\":\"1.0\"}}}\n" +
        "{\"method\":\"initialized\",\"params\":{}}\n" +
        "{\"id\":2,\"method\":\"account/rateLimits/read\"}\n";

    private const string WslCleanPathScript = """
        clean_path=""
        skip_dir="${MIMPLI_SHELL_ROOT:-}"
        old_ifs="$IFS"
        IFS=':'
        for entry in ${PATH:-/usr/local/bin:/usr/bin:/bin}; do
            [ -n "$entry" ] || continue
            if [ -n "$skip_dir" ] && [ "$entry" = "$skip_dir" ]; then continue; fi
            clean_path="${clean_path:+$clean_path:}$entry"
        done
        IFS="$old_ifs"
        export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$HOME/.npm-global/bin:$clean_path:/usr/local/bin:/usr/bin:/bin"
        """;

    private readonly string? skipDirectory;

    public AgentUsageService(string? skipDirectory = null)
    {
        this.skipDirectory = skipDirectory ?? DefaultWrapperSkipDirectory();
    }

    public static string? DefaultWrapperSkipDirectory()
    {
        if (Environment.GetEnvironmentVariable("MIMPLI_SHELL_ROOT") is { Length: > 0 } envRoot &&
            Directory.Exists(envRoot))
        {
            return envRoot;
        }

        var shellDir = Path.Combine(AppContext.BaseDirectory, "Shell");
        if (Directory.Exists(shellDir))
            return shellDir;

        var commandsDir = Path.Combine(AppContext.BaseDirectory, "AgentCommands");
        if (Directory.Exists(commandsDir))
            return commandsDir;

        return null;
    }

    public Task<AgentUsageSnapshot> QueryAsync(
        SessionAgentKind agent,
        ExecutionLocation? location = null,
        CancellationToken cancellation = default) =>
        QueryAgentAsync(agent, location ?? ExecutionLocation.Home, skipDirectory, cancellation);

    public async Task<IReadOnlyList<AgentUsageSnapshot>> QueryAllAsync(
        ExecutionLocation? location = null,
        CancellationToken cancellation = default)
    {
        var target = location ?? ExecutionLocation.Home;
        var tasks = SessionAgentKindExtensions.UsageProviders
            .Select(agent => QueryAgentAsync(agent, target, skipDirectory, cancellation))
            .ToArray();
        return await Task.WhenAll(tasks).ConfigureAwait(false);
    }

    public static Task<AgentUsageSnapshot> QueryAgentAsync(
        SessionAgentKind agent,
        ExecutionLocation location,
        string? skipDirectory = null,
        CancellationToken cancellation = default)
    {
        var effectiveSkip = skipDirectory ?? DefaultWrapperSkipDirectory();
        return agent switch
        {
            SessionAgentKind.Codex => QueryCodexAsync(location, effectiveSkip, cancellation),
            SessionAgentKind.Claude => QueryClaudeAsync(location, effectiveSkip, cancellation),
            SessionAgentKind.Agy => QueryAgyAsync(location, effectiveSkip, cancellation),
            _ => Task.FromResult(ErrorSnapshot(agent, "Unsupported agent.", needsSignIn: false))
        };
    }

    private static async Task<AgentUsageSnapshot> QueryCodexAsync(
        ExecutionLocation location,
        string? skipDirectory,
        CancellationToken cancellation)
    {
        var now = DateTimeOffset.UtcNow;
        try
        {
            var cmd = TryResolveCliCommand(location, "codex", ["app-server"], skipDirectory);
            if (cmd is null)
                return ErrorSnapshot(SessionAgentKind.Codex, "Install Codex CLI to read its usage.", needsSignIn: false, now);

            var responseBytes = await RunJsonRpcResponseAsync(cmd, CodexJsonRpcPayload, targetResponseId: 2, timeoutSeconds: 15, cancellation)
                .ConfigureAwait(false);
            return ParseCodexUsage(responseBytes, now);
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested)
        {
            throw;
        }
        catch (TimeoutException)
        {
            return ErrorSnapshot(SessionAgentKind.Codex, "Codex usage request timed out.", needsSignIn: false, now);
        }
        catch
        {
            return ErrorSnapshot(SessionAgentKind.Codex, "Codex usage is currently unavailable.", needsSignIn: false, now);
        }
    }

    private static async Task<AgentUsageSnapshot> QueryClaudeAsync(
        ExecutionLocation location,
        string? skipDirectory,
        CancellationToken cancellation)
    {
        var now = DateTimeOffset.UtcNow;
        try
        {
            var (token, expired, foundAny) = await ReadClaudeAccessTokenAsync(location, now, cancellation).ConfigureAwait(false);
            if (token is null && expired)
            {
                var renewCmd = TryResolveCliCommand(
                    location,
                    "claude",
                    ["--safe-mode", "--init-only", "--settings", "{\"disableAllHooks\":true}"],
                    skipDirectory);
                if (renewCmd is null)
                    return ErrorSnapshot(SessionAgentKind.Claude, "Claude session expired. Open Claude Code to renew it, then refresh.", needsSignIn: true, now);

                var renewResult = await CommandRunner.Execute(renewCmd, seconds: 20, cancellation: cancellation).ConfigureAwait(false);
                if (renewResult.ExitCode == 0)
                {
                    now = DateTimeOffset.UtcNow;
                    (token, expired, foundAny) = await ReadClaudeAccessTokenAsync(location, now, cancellation).ConfigureAwait(false);
                }
            }

            if (string.IsNullOrEmpty(token))
            {
                var msg = expired
                    ? "Claude session expired. Open Claude Code to renew it, then refresh."
                    : (foundAny ? "Open Claude and sign in to read usage." : "Open Claude and sign in to read usage.");
                return ErrorSnapshot(SessionAgentKind.Claude, msg, needsSignIn: true, now);
            }

            using var request = new HttpRequestMessage(HttpMethod.Get, "https://api.anthropic.com/api/oauth/usage");
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            request.Headers.TryAddWithoutValidation("anthropic-beta", "oauth-2025-04-20");
            request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            request.Headers.UserAgent.ParseAdd("Mimpli/1.0");

            using var response = await SharedHttp.SendAsync(request, HttpCompletionOption.ResponseContentRead, cancellation)
                .ConfigureAwait(false);

            if (response.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden)
                return ErrorSnapshot(SessionAgentKind.Claude, "Open Claude and sign in to read usage.", needsSignIn: true, now);

            if (response.StatusCode == HttpStatusCode.TooManyRequests)
                return ErrorSnapshot(SessionAgentKind.Claude, "Claude usage refresh is temporarily rate limited.", needsSignIn: false, now);

            if (!response.IsSuccessStatusCode)
                return ErrorSnapshot(SessionAgentKind.Claude, "Claude usage is currently unavailable.", needsSignIn: false, now);

            var payload = await response.Content.ReadAsByteArrayAsync(cancellation).ConfigureAwait(false);
            return ParseClaudeUsage(payload, DateTimeOffset.UtcNow);
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested)
        {
            throw;
        }
        catch (TimeoutException)
        {
            return ErrorSnapshot(SessionAgentKind.Claude, "Claude usage request timed out.", needsSignIn: false, now);
        }
        catch
        {
            return ErrorSnapshot(SessionAgentKind.Claude, "Claude usage is currently unavailable.", needsSignIn: false, now);
        }
    }

    private static async Task<AgentUsageSnapshot> QueryAgyAsync(
        ExecutionLocation location,
        string? skipDirectory,
        CancellationToken cancellation)
    {
        var now = DateTimeOffset.UtcNow;
        try
        {
            if (location.Kind == HostKind.Wsl)
                return await QueryAgyWslAsync(location, now, cancellation).ConfigureAwait(false);

            var executable = TryFindLocalExecutable("agy", skipDirectory);
            if (executable is null)
                return ErrorSnapshot(SessionAgentKind.Agy, "Install AGY CLI to read its usage.", needsSignIn: false, now);

            var tempDir = Path.Combine(Path.GetTempPath(), "mimpli-agy-usage-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(tempDir);
            TrySetUnixMode(tempDir, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);

            try
            {
                var noopBrowserPath = PrepareLocalNoopBrowserShims(tempDir);
                var existingPath = Environment.GetEnvironmentVariable("PATH") ?? (OperatingSystem.IsWindows() ? "" : "/usr/local/bin:/usr/bin:/bin");
                var env = new Dictionary<string, string?>
                {
                    ["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true",
                    ["BROWSER"] = noopBrowserPath,
                    ["PATH"] = tempDir + Path.PathSeparator + existingPath
                };

                var versionCmd = BuildLocalCommand(executable, ["--version"], tempDir, env);
                var versionResult = await CommandRunner.Execute(versionCmd, seconds: 6, cancellation: cancellation).ConfigureAwait(false);
                var versionText = versionResult.StdoutText.Length > 0 ? versionResult.StdoutText : versionResult.StderrText;
                if (versionResult.ExitCode != 0 || !TryParseVersion(versionText, out var parsedVersion) || CompareVersion(parsedVersion, MinimumAgyVersion) < 0)
                    return ErrorSnapshot(SessionAgentKind.Agy, "Update AGY CLI to read its usage.", needsSignIn: false, now);

                var usageCmd = BuildLocalCommand(
                    executable,
                    ["-p", "/usage", "--output-format", "json", "--print-timeout", "22s"],
                    tempDir,
                    env);
                var usageResult = await CommandRunner.Execute(usageCmd, seconds: 26, cancellation: cancellation).ConfigureAwait(false);
                var stderr = usageResult.StderrText;
                var stdout = usageResult.StdoutText;

                if (usageResult.ExitCode != 0)
                {
                    var combined = stderr + "\n" + stdout;
                    if (IsAgySignInMessage(combined))
                        return ErrorSnapshot(SessionAgentKind.Agy, "Open AGY and sign in to read usage.", needsSignIn: true, now);
                    if (IsAgyRateLimitMessage(combined))
                        return ErrorSnapshot(SessionAgentKind.Agy, "AGY usage refresh is temporarily rate limited.", needsSignIn: false, now);
                    if (usageResult.Stdout.Length > 0)
                        return ParseAgyUsage(usageResult.Stdout, DateTimeOffset.UtcNow);
                    return ErrorSnapshot(SessionAgentKind.Agy, "AGY usage is currently unavailable.", needsSignIn: false, now);
                }

                return ParseAgyUsage(usageResult.Stdout, DateTimeOffset.UtcNow, stderr);
            }
            finally
            {
                try
                {
                    if (Directory.Exists(tempDir))
                        Directory.Delete(tempDir, recursive: true);
                }
                catch { }
            }
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested)
        {
            throw;
        }
        catch (TimeoutException)
        {
            return ErrorSnapshot(SessionAgentKind.Agy, "AGY usage request timed out.", needsSignIn: false, now);
        }
        catch
        {
            return ErrorSnapshot(SessionAgentKind.Agy, "AGY usage is currently unavailable.", needsSignIn: false, now);
        }
    }

    private static async Task<AgentUsageSnapshot> QueryAgyWslAsync(
        ExecutionLocation location,
        DateTimeOffset now,
        CancellationToken cancellation)
    {
        var script = WslCleanPathScript + "\n" + """
            agy_bin=$(command -v agy 2>/dev/null || true)
            if [ -z "$agy_bin" ] || [ ! -x "$agy_bin" ]; then
                echo "__MIMPLI_NO_AGY__" >&2
                exit 127
            fi
            tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mimpli-agy-usage.XXXXXXXXXX")
            chmod 700 "$tmpdir"
            trap 'rm -rf "$tmpdir"' EXIT INT TERM
            for stub in open xdg-open; do
                printf '#!/bin/sh\nexit 1\n' > "$tmpdir/$stub"
                chmod 700 "$tmpdir/$stub"
            done
            export AGY_CLI_DISABLE_AUTO_UPDATE=true
            export BROWSER="$tmpdir/open"
            export PATH="$tmpdir:$PATH"
            cd "$tmpdir"
            ver=$("$agy_bin" --version 2>&1) || { echo "__MIMPLI_VER_FAIL__:$ver" >&2; exit 65; }
            printf '__MIMPLI_VERSION__:%s\n' "$ver" >&2
            exec "$agy_bin" -p /usage --output-format json --print-timeout 22s
            """;

        var cmd = (location with { Directory = "~" }).Command([], "/bin/sh", "-c", script);
        var res = await CommandRunner.Execute(cmd, seconds: 28, cancellation: cancellation).ConfigureAwait(false);
        var stderr = res.StderrText;

        if (res.ExitCode == 127 || stderr.Contains("__MIMPLI_NO_AGY__", StringComparison.Ordinal))
            return ErrorSnapshot(SessionAgentKind.Agy, "Install AGY CLI to read its usage.", needsSignIn: false, now);

        var versionLine = stderr.Split('\n')
            .FirstOrDefault(l => l.StartsWith("__MIMPLI_VERSION__:", StringComparison.Ordinal));
        if (res.ExitCode == 65 ||
            versionLine is null ||
            !TryParseVersion(versionLine["__MIMPLI_VERSION__:".Length..], out var parsedVer) ||
            CompareVersion(parsedVer, MinimumAgyVersion) < 0)
        {
            return ErrorSnapshot(SessionAgentKind.Agy, "Update AGY CLI to read its usage.", needsSignIn: false, now);
        }

        if (res.ExitCode != 0)
        {
            var combined = stderr + "\n" + res.StdoutText;
            if (IsAgySignInMessage(combined))
                return ErrorSnapshot(SessionAgentKind.Agy, "Open AGY and sign in to read usage.", needsSignIn: true, now);
            if (IsAgyRateLimitMessage(combined))
                return ErrorSnapshot(SessionAgentKind.Agy, "AGY usage refresh is temporarily rate limited.", needsSignIn: false, now);
            if (res.Stdout.Length > 0)
                return ParseAgyUsage(res.Stdout, DateTimeOffset.UtcNow, stderr);
            return ErrorSnapshot(SessionAgentKind.Agy, "AGY usage is currently unavailable.", needsSignIn: false, now);
        }

        return ParseAgyUsage(res.Stdout, DateTimeOffset.UtcNow, stderr);
    }

    public static AgentUsageSnapshot ParseCodexUsage(ReadOnlySpan<byte> utf8Json, DateTimeOffset now)
    {
        try
        {
            using var doc = JsonDocument.Parse(utf8Json.ToArray());
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("result", out var result) || result.ValueKind != JsonValueKind.Object)
                return ErrorSnapshot(SessionAgentKind.Codex, "Open Codex and sign in to read usage.", needsSignIn: true, now);

            JsonElement limits;
            if (result.TryGetProperty("rateLimitsByLimitId", out var byId) &&
                byId.ValueKind == JsonValueKind.Object &&
                byId.TryGetProperty("codex", out var codexLimits) &&
                codexLimits.ValueKind == JsonValueKind.Object)
            {
                limits = codexLimits;
            }
            else if (result.TryGetProperty("rateLimits", out var defaultLimits) &&
                     defaultLimits.ValueKind == JsonValueKind.Object)
            {
                limits = defaultLimits;
            }
            else
            {
                return ErrorSnapshot(SessionAgentKind.Codex, "Codex usage is currently unavailable.", needsSignIn: false, now);
            }

            var windows = new List<AgentUsageWindow>(2);
            foreach (var key in new[] { "primary", "secondary" })
            {
                if (!limits.TryGetProperty(key, out var win) ||
                    win.ValueKind != JsonValueKind.Object ||
                    !TryGetFiniteDouble(win, "usedPercent", out var usedDouble))
                {
                    continue;
                }

                var minutes = win.TryGetProperty("windowDurationMins", out var minsEl) && minsEl.TryGetInt32(out var minsVal)
                    ? minsVal
                    : 0;

                var label = minutes switch
                {
                    10080 => "7 days",
                    >= 60 when minutes % 60 == 0 => $"{minutes / 60} hours",
                    > 0 => $"{minutes} minutes",
                    _ => key == "primary" ? "Session" : "Weekly"
                };

                DateTimeOffset? resetsAt = null;
                if (TryGetFiniteDouble(win, "resetsAt", out var epochSec) && epochSec > 0)
                    resetsAt = DateTimeOffset.FromUnixTimeSeconds((long)Math.Round(epochSec));

                var remaining = FloorRemainingFromUsed(usedDouble);
                var used = Math.Clamp(100 - remaining, 0, 100);
                windows.Add(new AgentUsageWindow(label, used, remaining, resetsAt));
            }

            if (windows.Count == 0)
                return ErrorSnapshot(SessionAgentKind.Codex, "Codex usage is currently unavailable.", needsSignIn: false, now);

            var group = new AgentUsageGroup("Codex", windows);
            return BuildSnapshot(SessionAgentKind.Codex, [group], now);
        }
        catch
        {
            return ErrorSnapshot(SessionAgentKind.Codex, "Codex usage is currently unavailable.", needsSignIn: false, now);
        }
    }

    public static AgentUsageSnapshot ParseClaudeUsage(ReadOnlySpan<byte> utf8Json, DateTimeOffset now)
    {
        try
        {
            using var doc = JsonDocument.Parse(utf8Json.ToArray());
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
                return ErrorSnapshot(SessionAgentKind.Claude, "Claude usage is currently unavailable.", needsSignIn: false, now);

            var windows = new List<AgentUsageWindow>(2);
            foreach (var (key, label) in new[] { ("five_hour", "5 hours"), ("seven_day", "7 days") })
            {
                if (!root.TryGetProperty(key, out var win) ||
                    win.ValueKind != JsonValueKind.Object ||
                    !TryGetFiniteDouble(win, "utilization", out var usedDouble))
                {
                    continue;
                }

                DateTimeOffset? resetsAt = null;
                if (win.TryGetProperty("resets_at", out var resetEl) &&
                    resetEl.ValueKind == JsonValueKind.String &&
                    TryParseResetTimestamp(resetEl.GetString(), out var parsedReset))
                {
                    resetsAt = parsedReset;
                }

                var remaining = FloorRemainingFromUsed(usedDouble);
                var used = Math.Clamp(100 - remaining, 0, 100);
                windows.Add(new AgentUsageWindow(label, used, remaining, resetsAt));
            }

            if (windows.Count == 0)
                return ErrorSnapshot(SessionAgentKind.Claude, "Claude usage is currently unavailable.", needsSignIn: false, now);

            var group = new AgentUsageGroup("Claude", windows);
            return BuildSnapshot(SessionAgentKind.Claude, [group], now);
        }
        catch
        {
            return ErrorSnapshot(SessionAgentKind.Claude, "Claude usage is currently unavailable.", needsSignIn: false, now);
        }
    }

    public static AgentUsageSnapshot ParseAgyUsage(ReadOnlySpan<byte> utf8Json, DateTimeOffset now, string? stderr = null)
    {
        try
        {
            using var doc = JsonDocument.Parse(utf8Json.ToArray());
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
                return ErrorSnapshot(SessionAgentKind.Agy, "AGY usage is currently unavailable.", needsSignIn: false, now);

            var status = root.TryGetProperty("status", out var statusEl) && statusEl.ValueKind == JsonValueKind.String
                ? statusEl.GetString()
                : null;
            if (!string.Equals(status, "SUCCESS", StringComparison.Ordinal))
            {
                var errText = (root.TryGetProperty("error", out var errEl) && errEl.ValueKind == JsonValueKind.String ? errEl.GetString() : "")
                              + "\n" + (stderr ?? "");
                if (IsAgySignInMessage(errText))
                    return ErrorSnapshot(SessionAgentKind.Agy, "Open AGY and sign in to read usage.", needsSignIn: true, now);
                if (IsAgyRateLimitMessage(errText))
                    return ErrorSnapshot(SessionAgentKind.Agy, "AGY usage refresh is temporarily rate limited.", needsSignIn: false, now);
                return ErrorSnapshot(SessionAgentKind.Agy, "AGY usage is currently unavailable.", needsSignIn: false, now);
            }

            if (!root.TryGetProperty("command", out var cmdEl) ||
                cmdEl.ValueKind != JsonValueKind.Object ||
                !cmdEl.TryGetProperty("name", out var cmdNameEl) ||
                !string.Equals(cmdNameEl.GetString(), "usage", StringComparison.Ordinal) ||
                !cmdEl.TryGetProperty("data", out var dataEl) ||
                dataEl.ValueKind != JsonValueKind.Object ||
                !dataEl.TryGetProperty("groups", out var rawGroups) ||
                rawGroups.ValueKind != JsonValueKind.Array)
            {
                return ErrorSnapshot(SessionAgentKind.Agy, "AGY usage is currently unavailable.", needsSignIn: false, now);
            }

            var indexedGroups = new List<(int Rank, int Index, string Name, JsonElement Buckets)>();
            var groupIdx = 0;
            foreach (var rawGroup in rawGroups.EnumerateArray())
            {
                if (rawGroup.ValueKind == JsonValueKind.Object)
                {
                    var rawTitle = GetFirstString(rawGroup, "display_name", "displayName", "name");
                    var title = NormalizeAgyGroupTitle(rawTitle);
                    var rank = title switch
                    {
                        "Gemini" => 0,
                        "Claude/GPT" => 1,
                        _ => 2
                    };
                    if (rawGroup.TryGetProperty("buckets", out var buckets) && buckets.ValueKind == JsonValueKind.Array)
                        indexedGroups.Add((rank, groupIdx, title, buckets));
                }
                groupIdx++;
            }

            var groups = new List<AgentUsageGroup>();
            foreach (var g in indexedGroups.OrderBy(x => x.Rank).ThenBy(x => x.Index))
            {
                var parsedBuckets = new List<(int Rank, int Index, AgentUsageWindow Window)>();
                var bucketIdx = 0;
                foreach (var bucket in g.Buckets.EnumerateArray())
                {
                    if (bucket.ValueKind == JsonValueKind.Object)
                    {
                        var disabled = bucket.TryGetProperty("disabled", out var disEl) && disEl.ValueKind == JsonValueKind.True;
                        if (!disabled && TryExtractAgyRemainingFraction(bucket, out var fraction))
                        {
                            var id = GetFirstString(bucket, "bucket_id", "bucketId", "id");
                            var rawName = GetFirstString(bucket, "display_name", "displayName", "name");
                            var windowKey = GetFirstString(bucket, "window");
                            var (bRank, bLabel) = NormalizeAgyBucketLabel(windowKey, id, rawName);

                            var clamped = Math.Clamp(fraction, 0.0, 1.0);
                            var remainingExact = Math.Round(clamped * 100.0, 9, MidpointRounding.AwayFromZero);
                            var remaining = (int)Math.Floor(Math.Clamp(remainingExact, 0.0, 100.0));
                            var used = Math.Clamp(100 - remaining, 0, 100);
                            var resetsAt = ParseAgyResetTime(bucket);

                            parsedBuckets.Add((bRank, bucketIdx, new AgentUsageWindow(bLabel, used, remaining, resetsAt)));
                        }
                    }
                    bucketIdx++;
                }

                if (parsedBuckets.Count > 0)
                {
                    var orderedWindows = parsedBuckets
                        .OrderBy(b => b.Rank)
                        .ThenBy(b => b.Index)
                        .Select(b => b.Window)
                        .ToList();

                    var existingIndex = groups.FindIndex(existing => string.Equals(existing.Name, g.Name, StringComparison.Ordinal));
                    if (existingIndex >= 0)
                    {
                        var merged = groups[existingIndex].Windows.Concat(orderedWindows).ToArray();
                        groups[existingIndex] = new AgentUsageGroup(g.Name, merged);
                    }
                    else
                    {
                        groups.Add(new AgentUsageGroup(g.Name, orderedWindows));
                    }
                }
            }

            if (groups.Count == 0)
                return ErrorSnapshot(SessionAgentKind.Agy, "AGY usage is currently unavailable.", needsSignIn: false, now);

            return BuildSnapshot(SessionAgentKind.Agy, groups, now);
        }
        catch
        {
            if (IsAgySignInMessage(stderr))
                return ErrorSnapshot(SessionAgentKind.Agy, "Open AGY and sign in to read usage.", needsSignIn: true, now);
            if (IsAgyRateLimitMessage(stderr))
                return ErrorSnapshot(SessionAgentKind.Agy, "AGY usage refresh is temporarily rate limited.", needsSignIn: false, now);
            return ErrorSnapshot(SessionAgentKind.Agy, "AGY usage is currently unavailable.", needsSignIn: false, now);
        }
    }

    public static bool TryParseVersion(string? output, out (int Major, int Minor, int Patch) version)
    {
        version = default;
        if (string.IsNullOrWhiteSpace(output))
            return false;

        foreach (var rawToken in output.Trim().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries))
        {
            var token = rawToken;
            if (token.StartsWith('v') || token.StartsWith('V'))
                token = token[1..];
            var suffixIdx = token.IndexOfAny(['-', '+']);
            if (suffixIdx >= 0)
                token = token[..suffixIdx];

            var parts = token.Split('.');
            if (parts.Length == 3 &&
                int.TryParse(parts[0], NumberStyles.None, CultureInfo.InvariantCulture, out var major) &&
                int.TryParse(parts[1], NumberStyles.None, CultureInfo.InvariantCulture, out var minor) &&
                int.TryParse(parts[2], NumberStyles.None, CultureInfo.InvariantCulture, out var patch))
            {
                version = (major, minor, patch);
                return true;
            }
        }
        return false;
    }

    public static bool IsAgySignInMessage(string? text)
    {
        if (string.IsNullOrWhiteSpace(text))
            return false;
        var lower = text.ToLowerInvariant();
        return AgySignInMarkers.Any(marker => lower.Contains(marker, StringComparison.Ordinal));
    }

    public static bool IsAgyRateLimitMessage(string? text)
    {
        if (string.IsNullOrWhiteSpace(text))
            return false;
        var lower = text.ToLowerInvariant();
        return AgyRateLimitMarkers.Any(marker => lower.Contains(marker, StringComparison.Ordinal));
    }

    private static int CompareVersion((int Major, int Minor, int Patch) a, (int Major, int Minor, int Patch) b)
    {
        var c = a.Major.CompareTo(b.Major);
        if (c != 0) return c;
        c = a.Minor.CompareTo(b.Minor);
        return c != 0 ? c : a.Patch.CompareTo(b.Patch);
    }

    private static int FloorRemainingFromUsed(double usedPercent)
    {
        var remainingExact = Math.Round(100.0 - Math.Clamp(usedPercent, 0.0, 100.0), 9, MidpointRounding.AwayFromZero);
        return (int)Math.Floor(Math.Clamp(remainingExact, 0.0, 100.0));
    }

    private static AgentUsageSnapshot BuildSnapshot(
        SessionAgentKind agent,
        IReadOnlyList<AgentUsageGroup> groups,
        DateTimeOffset now)
    {
        var allWindows = groups.SelectMany(g => g.Windows).ToArray();
        var currentWindows = allWindows.Where(w => w.IsCurrent(now)).ToArray();
        var minRemaining = currentWindows.Length > 0
            ? currentWindows.Min(w => w.RemainingPercent)
            : (allWindows.Length > 0 ? allWindows.Min(w => w.RemainingPercent) : 0);

        return new AgentUsageSnapshot(
            Agent: agent,
            RemainingPercent: minRemaining,
            Groups: groups,
            UpdatedAt: now,
            ErrorMessage: null,
            NeedsSignIn: false);
    }

    private static AgentUsageSnapshot ErrorSnapshot(
        SessionAgentKind agent,
        string message,
        bool needsSignIn,
        DateTimeOffset? now = null) =>
        new(
            Agent: agent,
            RemainingPercent: 0,
            Groups: [],
            UpdatedAt: now ?? DateTimeOffset.UtcNow,
            ErrorMessage: message,
            NeedsSignIn: needsSignIn);

    private static string NormalizeAgyGroupTitle(string? raw)
    {
        var trimmed = (raw ?? "").Trim();
        var lower = trimmed.ToLowerInvariant();
        if (lower.Contains("gemini", StringComparison.Ordinal) && !trimmed.Any(char.IsDigit))
            return "Gemini";
        if (lower.Contains("claude", StringComparison.Ordinal) || lower.Contains("gpt", StringComparison.Ordinal))
            return "Claude/GPT";
        return trimmed.Length == 0 ? "Quota" : trimmed;
    }

    private static (int Rank, string Label) NormalizeAgyBucketLabel(string? window, string? id, string? name)
    {
        var normWin = (window ?? "").Trim().ToLowerInvariant();
        var normId = (id ?? "").Trim().ToLowerInvariant();
        var trimmedName = (name ?? "").Trim();
        var lowerName = trimmedName.ToLowerInvariant();

        if (normWin is "5h" or "five_hour" or "five-hour" or "5_hour" or "5-hour" or "session" ||
            normId.EndsWith("-5h", StringComparison.Ordinal) ||
            normId.EndsWith("_5h", StringComparison.Ordinal) ||
            normId.EndsWith("-session", StringComparison.Ordinal) ||
            lowerName.Contains("five hour", StringComparison.Ordinal) ||
            lowerName.Contains("5-hour", StringComparison.Ordinal) ||
            lowerName.Contains("5 hour", StringComparison.Ordinal))
        {
            return (0, "5 hours");
        }

        if (normWin is "weekly" or "7d" or "7_day" or "7-day" or "seven_day" or "seven-day" ||
            normId.EndsWith("-weekly", StringComparison.Ordinal) ||
            normId.EndsWith("_weekly", StringComparison.Ordinal) ||
            normId.EndsWith("-7d", StringComparison.Ordinal) ||
            lowerName.Contains("weekly", StringComparison.Ordinal) ||
            lowerName.Contains("7 day", StringComparison.Ordinal) ||
            lowerName.Contains("7-day", StringComparison.Ordinal))
        {
            return (1, "7 days");
        }

        var fallback = trimmedName;
        foreach (var suffix in new[] { " Limit Remaining", " limit remaining", " Remaining", " remaining" })
        {
            if (fallback.EndsWith(suffix, StringComparison.Ordinal))
            {
                fallback = fallback[..^suffix.Length].Trim();
                break;
            }
        }
        if (fallback.Length == 0)
            fallback = (id ?? "").Trim();
        return (2, fallback.Length == 0 ? "Quota" : fallback);
    }

    private static bool TryExtractAgyRemainingFraction(JsonElement bucket, out double fraction)
    {
        if (TryGetFiniteDouble(bucket, "remaining_fraction", out fraction) ||
            TryGetFiniteDouble(bucket, "remainingFraction", out fraction))
        {
            return true;
        }

        if (bucket.TryGetProperty("remaining", out var nested) && nested.ValueKind == JsonValueKind.Object)
        {
            if (TryGetFiniteDouble(nested, "remaining_fraction", out fraction) ||
                TryGetFiniteDouble(nested, "remainingFraction", out fraction))
            {
                return true;
            }
            if (nested.TryGetProperty("case", out var caseEl) &&
                string.Equals(caseEl.GetString(), "remainingFraction", StringComparison.Ordinal) &&
                TryGetFiniteDouble(nested, "value", out fraction))
            {
                return true;
            }
        }

        fraction = 0;
        return false;
    }

    private static DateTimeOffset? ParseAgyResetTime(JsonElement bucket)
    {
        foreach (var prop in new[] { "reset_time", "resetTime" })
        {
            if (!bucket.TryGetProperty(prop, out var el))
                continue;

            if (el.ValueKind == JsonValueKind.String)
            {
                var raw = el.GetString();
                if (TryParseResetTimestamp(raw, out var dt))
                    return dt;
            }
            else if (el.ValueKind == JsonValueKind.Number && el.TryGetDouble(out var sec) && double.IsFinite(sec) && sec > 0)
            {
                return DateTimeOffset.FromUnixTimeMilliseconds((long)Math.Round(sec * 1000.0));
            }
        }
        return null;
    }

    private static bool TryParseResetTimestamp(string? raw, out DateTimeOffset timestamp)
    {
        timestamp = default;
        if (string.IsNullOrWhiteSpace(raw))
            return false;

        if (DateTimeOffset.TryParse(raw, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var parsed))
        {
            if (parsed.ToUnixTimeSeconds() <= 0)
                return false;
            timestamp = parsed;
            return true;
        }

        if (double.TryParse(raw, NumberStyles.Float, CultureInfo.InvariantCulture, out var epochSeconds) &&
            double.IsFinite(epochSeconds) &&
            epochSeconds > 0)
        {
            timestamp = DateTimeOffset.FromUnixTimeMilliseconds((long)Math.Round(epochSeconds * 1000.0));
            return true;
        }

        return false;
    }

    private static bool TryGetFiniteDouble(JsonElement obj, string key, out double value)
    {
        value = 0;
        return obj.TryGetProperty(key, out var el) &&
               el.ValueKind == JsonValueKind.Number &&
               el.TryGetDouble(out value) &&
               double.IsFinite(value);
    }

    private static string? GetFirstString(JsonElement obj, params string[] keys)
    {
        foreach (var key in keys)
        {
            if (obj.TryGetProperty(key, out var el) && el.ValueKind == JsonValueKind.String)
            {
                var s = el.GetString();
                if (!string.IsNullOrWhiteSpace(s))
                    return s;
            }
        }
        return null;
    }

    private static async Task<(string? Token, bool Expired, bool FoundAny)> ReadClaudeAccessTokenAsync(
        ExecutionLocation location,
        DateTimeOffset now,
        CancellationToken cancellation)
    {
        var sources = new List<byte[]>();
        try
        {
            if (location.Kind == HostKind.Wsl)
            {
                var home = location with { Directory = "~" };
                var res = await CommandRunner.Execute(
                    home.Command([], "/bin/sh", "-c", "cat -- \"${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json\" 2>/dev/null"),
                    seconds: 5,
                    maxOutputBytes: 1_048_576,
                    cancellation: cancellation).ConfigureAwait(false);
                if (res.ExitCode == 0 && res.Stdout.Length > 0)
                    sources.Add(res.Stdout);
            }
            else
            {
                if (OperatingSystem.IsMacOS() && File.Exists("/usr/bin/security"))
                {
                    var kc = await CommandRunner.Execute(
                        new ConsoleCommand("/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"]),
                        seconds: 5,
                        maxOutputBytes: 1_048_576,
                        cancellation: cancellation).ConfigureAwait(false);
                    if (kc.ExitCode == 0 && kc.Stdout.Length > 0)
                        sources.Add(kc.Stdout);
                }

                var configRoot = Environment.GetEnvironmentVariable("CLAUDE_CONFIG_DIR");
                var claudeDir = string.IsNullOrWhiteSpace(configRoot)
                    ? Path.Combine(ExecutionLocation.Home.Directory, ".claude")
                    : configRoot;
                var credentialsPath = Path.Combine(claudeDir, ".credentials.json");
                if (File.Exists(credentialsPath) && new FileInfo(credentialsPath).Length <= 1_048_576)
                    sources.Add(await File.ReadAllBytesAsync(credentialsPath, cancellation).ConfigureAwait(false));
            }

            var sawExpired = false;
            var sawAny = false;
            var nowMs = now.ToUnixTimeMilliseconds();

            foreach (var bytes in sources)
            {
                try
                {
                    using var doc = JsonDocument.Parse(bytes);
                    if (doc.RootElement.ValueKind != JsonValueKind.Object ||
                        !doc.RootElement.TryGetProperty("claudeAiOauth", out var oauth) ||
                        oauth.ValueKind != JsonValueKind.Object ||
                        !oauth.TryGetProperty("accessToken", out var tokenEl) ||
                        tokenEl.ValueKind != JsonValueKind.String)
                    {
                        continue;
                    }

                    var token = tokenEl.GetString();
                    if (string.IsNullOrWhiteSpace(token))
                        continue;

                    sawAny = true;
                    if (oauth.TryGetProperty("expiresAt", out var expEl) &&
                        expEl.ValueKind == JsonValueKind.Number &&
                        expEl.TryGetDouble(out var expiresAtMs) &&
                        expiresAtMs <= nowMs)
                    {
                        sawExpired = true;
                        continue;
                    }

                    return (token, Expired: false, FoundAny: true);
                }
                catch (JsonException)
                {
                    // Try next credential source.
                }
            }

            return (null, sawExpired, sawAny);
        }
        finally
        {
            foreach (var buf in sources)
                Array.Clear(buf);
        }
    }

    private static string? TryFindLocalExecutable(string name, string? skipDirectory)
    {
        var found = Executable.TryFind(name, skipDirectory: skipDirectory);
        if (found is null)
            return null;

        var baseDir = Path.TrimEndingDirectorySeparator(Path.GetFullPath(AppContext.BaseDirectory));
        var foundDir = Path.TrimEndingDirectorySeparator(Path.GetFullPath(Path.GetDirectoryName(found) ?? ""));
        if (string.Equals(foundDir, baseDir, OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal))
        {
            return Executable.TryFind(name, skipDirectory: baseDir);
        }
        return found;
    }

    private static ConsoleCommand? TryResolveCliCommand(
        ExecutionLocation location,
        string binaryName,
        IReadOnlyList<string> arguments,
        string? skipDirectory)
    {
        if (location.Kind == HostKind.Wsl)
        {
            var script = WslCleanPathScript + "\n" +
                         "bin=$(command -v \"$1\" 2>/dev/null || true)\n" +
                         "[ -n \"$bin\" ] && [ -x \"$bin\" ] || exit 127\n" +
                         "shift\n" +
                         "exec \"$bin\" \"$@\"";
            return (location with { Directory = "~" }).Command([], "/bin/sh", ["-c", script, "mimpli", binaryName, .. arguments]);
        }

        var found = TryFindLocalExecutable(binaryName, skipDirectory);
        if (found is null)
            return null;

        return BuildLocalCommand(found, arguments, ExecutionLocation.Home.Directory, null);
    }

    private static ConsoleCommand BuildLocalCommand(
        string resolvedExecutable,
        IReadOnlyList<string> arguments,
        string workingDirectory,
        IReadOnlyDictionary<string, string?>? environment)
    {
        if (OperatingSystem.IsWindows() &&
            (resolvedExecutable.EndsWith(".cmd", StringComparison.OrdinalIgnoreCase) ||
             resolvedExecutable.EndsWith(".bat", StringComparison.OrdinalIgnoreCase) ||
             resolvedExecutable.EndsWith(".ps1", StringComparison.OrdinalIgnoreCase)))
        {
            var powershell = Executable.Find(
                "pwsh.exe",
                Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe"));
            var quotedExe = "'" + resolvedExecutable.Replace("'", "''") + "'";
            var quotedArgs = string.Join(' ', arguments.Select(a => "'" + a.Replace("'", "''") + "'"));
            var psScript = $"[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); & {quotedExe} {quotedArgs}; exit $LASTEXITCODE";
            var encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(psScript));
            return new ConsoleCommand(powershell, ["-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded], workingDirectory, environment);
        }

        return new ConsoleCommand(resolvedExecutable, arguments, workingDirectory, environment);
    }

    private static string PrepareLocalNoopBrowserShims(string tempDir)
    {
        if (OperatingSystem.IsWindows())
        {
            var noopCmd = Path.Combine(tempDir, "noop-browser.cmd");
            File.WriteAllText(noopCmd, "@exit /b 1\r\n", Encoding.ASCII);
            File.WriteAllText(Path.Combine(tempDir, "open.cmd"), "@exit /b 1\r\n", Encoding.ASCII);
            File.WriteAllText(Path.Combine(tempDir, "xdg-open.cmd"), "@exit /b 1\r\n", Encoding.ASCII);
            return noopCmd;
        }

        var openPath = Path.Combine(tempDir, "open");
        var xdgOpenPath = Path.Combine(tempDir, "xdg-open");
        var content = "#!/bin/sh\nexit 1\n"u8.ToArray();
        File.WriteAllBytes(openPath, content);
        File.WriteAllBytes(xdgOpenPath, content);
        TrySetUnixMode(openPath, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        TrySetUnixMode(xdgOpenPath, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        return openPath;
    }

    private static void TrySetUnixMode(string path, UnixFileMode mode)
    {
        if (OperatingSystem.IsWindows())
            return;
        try { File.SetUnixFileMode(path, mode); }
        catch { }
    }

    private static async Task<byte[]> RunJsonRpcResponseAsync(
        ConsoleCommand command,
        string inputPayload,
        int targetResponseId,
        int timeoutSeconds,
        CancellationToken cancellation)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        deadline.CancelAfter(TimeSpan.FromSeconds(timeoutSeconds));

        var info = new ProcessStartInfo(command.Executable)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(false),
            StandardOutputEncoding = Encoding.UTF8
        };

        if (!string.IsNullOrEmpty(command.Directory) && Directory.Exists(command.Directory))
            info.WorkingDirectory = command.Directory;

        if (command.Environment is not null)
        {
            foreach (var (k, v) in command.Environment)
            {
                if (v is null) info.Environment.Remove(k);
                else info.Environment[k] = v;
            }
        }

        foreach (var arg in command.Arguments)
            info.ArgumentList.Add(arg);

        using var process = Process.Start(info) ?? throw new InvalidOperationException("Agent CLI could not be started.");
        process.ErrorDataReceived += (_, _) => { };
        process.BeginErrorReadLine();

        try
        {
            await process.StandardInput.WriteAsync(inputPayload.AsMemory(), deadline.Token).ConfigureAwait(false);
            await process.StandardInput.FlushAsync(deadline.Token).ConfigureAwait(false);

            var totalBytes = 0;
            while (await process.StandardOutput.ReadLineAsync(deadline.Token).ConfigureAwait(false) is { } line)
            {
                totalBytes += line.Length;
                if (totalBytes > 2 * 1024 * 1024)
                    throw new IOException("Agent JSON-RPC output exceeded maximum size.");

                if (string.IsNullOrWhiteSpace(line) || line[0] != '{')
                    continue;

                try
                {
                    using var doc = JsonDocument.Parse(line);
                    if (doc.RootElement.ValueKind == JsonValueKind.Object &&
                        doc.RootElement.TryGetProperty("id", out var idEl) &&
                        idEl.ValueKind == JsonValueKind.Number &&
                        idEl.TryGetInt32(out var idVal) &&
                        idVal == targetResponseId)
                    {
                        return Encoding.UTF8.GetBytes(line);
                    }
                }
                catch (JsonException)
                {
                    // Skip non-JSON diagnostic lines.
                }
            }

            throw new IOException("Agent JSON-RPC response was not returned.");
        }
        catch (OperationCanceledException) when (!cancellation.IsCancellationRequested)
        {
            throw new TimeoutException("Agent usage request timed out.");
        }
        finally
        {
            if (!process.HasExited)
            {
                try { process.Kill(entireProcessTree: true); }
                catch { }
            }
        }
    }
}
