using System.Globalization;
using System.IO;
using System.Text;
using System.Text.Json;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Terminal;

namespace Termiable.Core.Chatable;

public enum ChatableTriggerKind
{
    File,
    Slash,
    Project
}

public sealed record ChatableAutocompleteTrigger(
    ChatableTriggerKind Kind,
    string Query,
    int StartOffset,
    int Length);

public enum ChatableSlashActionKind
{
    NewConversation,
    Compact,
    Plan,
    OpenModelPicker,
    OpenEffortPicker,
    OpenHistory,
    OpenTerminal,
    Skill,
    Goal,
    Help
}

public sealed record ChatableSlashCommand(
    string Command,
    string Subtitle,
    string Symbol,
    ChatableSlashActionKind Action,
    string? SkillName = null,
    string? SkillPath = null);

public sealed record ChatableAutocompleteItem(
    ChatableTriggerKind Kind,
    string Title,
    string? Subtitle,
    string? RelativePath = null,
    ChatableSlashCommand? SlashCommand = null)
{
    public static ChatableAutocompleteItem ForFile(string relativePath)
    {
        var normalized = relativePath.Replace('\\', '/');
        var slash = normalized.LastIndexOf('/');
        var name = slash >= 0 ? normalized[(slash + 1)..] : normalized;
        var dir = slash > 0 ? normalized[..slash] : null;
        return new ChatableAutocompleteItem(ChatableTriggerKind.File, name, dir, RelativePath: relativePath);
    }

    public static ChatableAutocompleteItem ForSlash(ChatableSlashCommand cmd) =>
        new(ChatableTriggerKind.Slash, cmd.Command, cmd.Subtitle, SlashCommand: cmd);
}

/// <summary>
/// Provides <c>@file</c> project indexing &amp; ranked fuzzy matching (1,800 local / 1,200 WSL &amp; SSH files)
/// and <c>/command</c> + <c>SKILL.md</c> YAML frontmatter discovery across Local, WSL, and SSH.
/// </summary>
public static class ChatableAutocomplete
{
    public const int MaxLocalIndexedFiles = 1800;
    public const int MaxRemoteIndexedFiles = 1200;
    public const int DefaultMaxWalkDepth = 5;

    private static readonly HashSet<string> IgnoredDirectories = new(StringComparer.OrdinalIgnoreCase)
    {
        ".git", "node_modules", "bin", "obj", ".build", ".swiftpm",
        "dist", "build", "target", "__pycache__", ".venv", "venv",
        ".next", ".turbo", ".cache", ".DS_Store", "DerivedData",
        "Pods", ".gradle", ".vs", ".idea", "coverage", "out"
    };

    private static readonly string[] RelativeSkillRoots =
    [
        ".work-environment/skills/skills",
        ".work-environment/skills",
        "Skillz/skills",
        ".agents/skills",
        ".claude/skills",
        ".codex/skills",
        ".gemini/antigravity-cli/builtin/skills"
    ];

    public static IReadOnlyList<ChatableSlashCommand> BuiltInCommands { get; } =
    [
        new("/compact", "Summarize and compact the current context", "arrow.down.right.and.arrow.up.left", ChatableSlashActionKind.Compact),
        new("/plan", "Ask for a step-by-step plan before implementing", "list.bullet.clipboard", ChatableSlashActionKind.Plan),
        new("/new", "Start a new conversation", "plus.bubble", ChatableSlashActionKind.NewConversation),
        new("/clear", "Clear and start over", "arrow.counterclockwise", ChatableSlashActionKind.NewConversation),
        new("/history", "Resume a previous conversation in this folder", "clock.arrow.circlepath", ChatableSlashActionKind.OpenHistory),
        new("/model", "Switch agent model", "cpu", ChatableSlashActionKind.OpenModelPicker),
        new("/effort", "Switch reasoning effort", "gauge.with.dots.needle.67percent", ChatableSlashActionKind.OpenEffortPicker),
        new("/terminal", "Resume in an interactive terminal", "terminal", ChatableSlashActionKind.OpenTerminal)
    ];

    // -------------------------------------------------------------------------
    // Trigger Detection & Replacement
    // -------------------------------------------------------------------------

    /// <summary>
    /// Detects an active <c>/command</c> at the beginning of input or an <c>@file</c> mention immediately preceding <paramref name="caretOffset"/>.
    /// </summary>
    public static ChatableAutocompleteTrigger? DetectTrigger(string text, int caretOffset)
    {
        if (string.IsNullOrEmpty(text)) return null;
        var safeCaret = Math.Clamp(caretOffset, 0, text.Length);
        if (safeCaret == 0) return null;

        var prefix = text.AsSpan(0, safeCaret);

        // 1. Slash command at the start of input (single token without whitespace).
        if (prefix[0] == '/')
        {
            var afterSlash = prefix[1..];
            var hasWhitespace = false;
            foreach (var ch in afterSlash)
            {
                if (char.IsWhiteSpace(ch)) { hasWhitespace = true; break; }
            }
            if (!hasWhitespace)
                return new ChatableAutocompleteTrigger(ChatableTriggerKind.Slash, afterSlash.ToString(), 0, safeCaret);
        }

        // 2. @file mention immediately before caret (preceded by start of text, whitespace, '(' or '[').
        var scan = safeCaret;
        while (scan > 0)
        {
            var ch = text[scan - 1];
            if (char.IsWhiteSpace(ch))
                break;

            if (ch == '@')
            {
                var atPos = scan - 1;
                var boundaryOk = atPos == 0 ||
                                 char.IsWhiteSpace(text[atPos - 1]) ||
                                 text[atPos - 1] is '(' or '[';
                if (boundaryOk)
                {
                    var query = text[(atPos + 1)..safeCaret];
                    return new ChatableAutocompleteTrigger(ChatableTriggerKind.File, query, atPos, safeCaret - atPos);
                }
                break;
            }
            scan--;
        }

        return null;
    }

    /// <summary>
    /// Formats a file path as an <c>@mention</c> relative to <paramref name="baseDirectory"/> when inside it.
    /// </summary>
    public static string FormatFileMention(string targetPath, string baseDirectory, bool usesWindowsPaths = false)
    {
        string display = targetPath;
        if (!string.IsNullOrWhiteSpace(baseDirectory))
        {
            if (usesWindowsPaths || (OperatingSystem.IsWindows() && targetPath.Contains('\\')))
            {
                try
                {
                    var fullTarget = Path.GetFullPath(AppChannel.ExpandHome(targetPath));
                    var fullBase = Path.TrimEndingDirectorySeparator(Path.GetFullPath(AppChannel.ExpandHome(baseDirectory)));
                    var prefix = fullBase + Path.DirectorySeparatorChar;
                    if (fullTarget.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                        display = fullTarget[prefix.Length..].Replace('\\', '/');
                    else
                        display = fullTarget;
                }
                catch
                {
                    display = targetPath;
                }
            }
            else
            {
                var cleanTarget = targetPath.Trim();
                var cleanBase = baseDirectory.Trim().TrimEnd('/');
                if (cleanBase.Length > 0 && cleanTarget.StartsWith(cleanBase + "/", StringComparison.Ordinal))
                    display = cleanTarget[(cleanBase.Length + 1)..];
            }
        }

        return display.Any(char.IsWhiteSpace) ? $"@\"{display}\"" : $"@{display}";
    }

    public static (string Text, int CaretOffset) ApplyReplacement(
        string currentText,
        ChatableAutocompleteTrigger? trigger,
        string replacementToken)
    {
        if (trigger is not null &&
            trigger.StartOffset >= 0 &&
            trigger.StartOffset + trigger.Length <= currentText.Length)
        {
            var before = currentText[..trigger.StartOffset];
            var after = currentText[(trigger.StartOffset + trigger.Length)..];
            var updated = before + replacementToken + after;
            return (updated, before.Length + replacementToken.Length);
        }

        var fallback = currentText + replacementToken;
        return (fallback, fallback.Length);
    }

    // -------------------------------------------------------------------------
    // Slash Commands & SKILL.md Frontmatter Discovery
    // -------------------------------------------------------------------------

    public static IReadOnlyList<ChatableSlashCommand> DiscoverLocalSlashCommands(string? homeDirectory = null)
    {
        var home = string.IsNullOrWhiteSpace(homeDirectory)
            ? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)
            : homeDirectory;

        var result = new List<ChatableSlashCommand>(BuiltInCommands);
        var seen = new HashSet<string>(BuiltInCommands.Select(c => c.Command), StringComparer.OrdinalIgnoreCase);
        var discovered = new List<ChatableSlashCommand>();

        foreach (var relRoot in RelativeSkillRoots)
        {
            var rootPath = Path.Combine(home, relRoot.Replace('/', Path.DirectorySeparatorChar));
            if (!Directory.Exists(rootPath))
                continue;

            IEnumerable<string> subDirs;
            try { subDirs = Directory.EnumerateDirectories(rootPath); }
            catch { continue; }

            foreach (var subDir in subDirs)
            {
                var folderName = Path.GetFileName(subDir);
                if (string.IsNullOrEmpty(folderName) || folderName.StartsWith('.'))
                    continue;

                var skillFile = Path.Combine(subDir, "SKILL.md");
                if (!File.Exists(skillFile))
                    continue;

                string? content = null;
                try { content = File.ReadAllText(skillFile, Encoding.UTF8); }
                catch { /* fallback name */ }

                var (name, description) = ParseSkillFrontmatter(content, folderName);
                var slashCommand = $"/{name}";
                if (!seen.Add(slashCommand))
                    continue;

                discovered.Add(new ChatableSlashCommand(
                    Command: slashCommand,
                    Subtitle: description,
                    Symbol: "sparkles",
                    Action: ChatableSlashActionKind.Skill,
                    SkillName: name,
                    SkillPath: skillFile));
            }
        }

        discovered.Sort((a, b) => string.Compare(a.Command, b.Command, StringComparison.OrdinalIgnoreCase));
        result.AddRange(discovered);
        return result;
    }

    public static async Task<IReadOnlyList<ChatableSlashCommand>> DiscoverSlashCommandsAsync(
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        CancellationToken cancellation = default)
    {
        if (location.Kind == HostKind.Local)
            return DiscoverLocalSlashCommands();

        const string remoteSkillsScript = """
            import json, os
            roots = [
                "~/.work-environment/skills/skills",
                "~/.work-environment/skills",
                "~/Skillz/skills",
                "~/.agents/skills",
                "~/.claude/skills",
                "~/.codex/skills",
                "~/.gemini/antigravity-cli/builtin/skills",
            ]
            items = []
            for r in roots:
                full_r = os.path.realpath(os.path.expanduser(r))
                if not os.path.isdir(full_r):
                    continue
                try:
                    entries = sorted(os.listdir(full_r))
                except OSError:
                    continue
                for name in entries:
                    if name.startswith("."):
                        continue
                    skill_md = os.path.join(full_r, name, "SKILL.md")
                    if not os.path.isfile(skill_md):
                        continue
                    try:
                        with open(skill_md, "r", encoding="utf-8", errors="replace") as f:
                            head = "".join([next(f, "") for _ in range(30)])
                    except OSError:
                        head = ""
                    items.append({"folder": name, "path": skill_md, "head": head})
            print(json.dumps(items))
            """;

        try
        {
            var raw = await RunPosixPythonAsync(location, connections, remoteSkillsScript, [], seconds: 8, cancellation)
                .ConfigureAwait(false);
            using var doc = JsonDocument.Parse(raw);
            if (doc.RootElement.ValueKind != JsonValueKind.Array)
                return BuiltInCommands;

            var result = new List<ChatableSlashCommand>(BuiltInCommands);
            var seen = new HashSet<string>(BuiltInCommands.Select(c => c.Command), StringComparer.OrdinalIgnoreCase);
            var discovered = new List<ChatableSlashCommand>();

            foreach (var item in doc.RootElement.EnumerateArray())
            {
                var folder = item.TryGetProperty("folder", out var fEl) ? fEl.GetString() ?? "" : "";
                var path = item.TryGetProperty("path", out var pEl) ? pEl.GetString() ?? "" : "";
                var head = item.TryGetProperty("head", out var hEl) ? hEl.GetString() ?? "" : "";
                if (folder.Length == 0) continue;

                var (name, description) = ParseSkillFrontmatter(head, folder);
                var slashCommand = $"/{name}";
                if (!seen.Add(slashCommand))
                    continue;

                discovered.Add(new ChatableSlashCommand(
                    Command: slashCommand,
                    Subtitle: description,
                    Symbol: "sparkles",
                    Action: ChatableSlashActionKind.Skill,
                    SkillName: name,
                    SkillPath: path));
            }

            discovered.Sort((a, b) => string.Compare(a.Command, b.Command, StringComparison.OrdinalIgnoreCase));
            result.AddRange(discovered);
            return result;
        }
        catch
        {
            return BuiltInCommands;
        }
    }

    public static (string Name, string Description) ParseSkillFrontmatter(string? markdownText, string fallbackName)
    {
        var name = fallbackName;
        var description = "Local skill";
        if (string.IsNullOrWhiteSpace(markdownText))
            return (name, description);

        var lines = markdownText.Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n').Split('\n');
        if (lines.Length == 0 || lines[0].Trim() != "---")
            return (name, description);

        var limit = Math.Min(lines.Length, 30);
        for (var i = 1; i < limit; i++)
        {
            var trimmed = lines[i].Trim();
            if (trimmed == "---") break;
            var colon = trimmed.IndexOf(':');
            if (colon <= 0) continue;

            var key = trimmed[..colon].Trim().ToLowerInvariant();
            var value = trimmed[(colon + 1)..].Trim().Trim('"', '\'');
            if (value.Length == 0 || value is "|" or ">" or "|-" or ">-")
            {
                // Multi-line YAML scalar: read first indented line below if present.
                if (key == "description" && i + 1 < limit && (lines[i + 1].StartsWith("  ", StringComparison.Ordinal) || lines[i + 1].StartsWith('\t')))
                    value = lines[i + 1].Trim().Trim('"', '\'');
            }

            if (value.Length == 0) continue;

            if (key == "name")
            {
                name = value;
            }
            else if (key == "description")
            {
                description = value.Length > 64 ? value[..62].TrimEnd() + "…" : value;
            }
        }

        return (name, description);
    }

    public static IReadOnlyList<ChatableSlashCommand> FilterSlashCommands(
        IReadOnlyList<ChatableSlashCommand> commands,
        string? query,
        int limit = 9)
    {
        var q = (query ?? "").Trim().TrimStart('/').ToLowerInvariant();
        if (q.Length == 0)
            return commands.Take(limit).ToArray();

        var scored = new List<(ChatableSlashCommand Cmd, int Rank)>();
        foreach (var cmd in commands)
        {
            var name = cmd.Command.TrimStart('/').ToLowerInvariant();
            var sub = cmd.Subtitle.ToLowerInvariant();
            if (string.Equals(name, q, StringComparison.Ordinal))
                scored.Add((cmd, 0));
            else if (name.StartsWith(q, StringComparison.Ordinal))
                scored.Add((cmd, 1));
            else if (name.Contains(q, StringComparison.Ordinal))
                scored.Add((cmd, 2));
            else if (sub.Contains(q, StringComparison.Ordinal))
                scored.Add((cmd, 3));
            else if (TryFuzzySubsequenceScore(q, name, out var fuzzyPenalty))
                scored.Add((cmd, 4 + Math.Min(fuzzyPenalty, 50)));
        }

        scored.Sort((a, b) =>
        {
            var cmp = a.Rank.CompareTo(b.Rank);
            return cmp != 0 ? cmp : string.Compare(a.Cmd.Command, b.Cmd.Command, StringComparison.OrdinalIgnoreCase);
        });

        return scored.Take(limit).Select(x => x.Cmd).ToArray();
    }

    public static string ExpandSlashPrompt(
        string rawPrompt,
        IReadOnlyList<ChatableSlashCommand> commands,
        bool isRemoteSsh)
    {
        var trimmed = rawPrompt.Trim();
        if (!trimmed.StartsWith('/'))
            return trimmed;

        var firstSpace = -1;
        for (var i = 0; i < trimmed.Length; i++)
        {
            if (char.IsWhiteSpace(trimmed[i])) { firstSpace = i; break; }
        }

        var head = (firstSpace >= 0 ? trimmed[..firstSpace] : trimmed).ToLowerInvariant();
        var rest = firstSpace >= 0 ? trimmed[(firstSpace + 1)..].Trim() : "";

        if (head == "/compact")
        {
            return rest.Length == 0
                ? "Résume et compacte l’état actuel de notre travail (objectif, décisions, fichiers modifiés, prochaines étapes) pour continuer proprement."
                : $"Résume et compacte l’état actuel de notre travail en mettant l’accent sur : {rest}";
        }

        if (head == "/plan")
        {
            return rest.Length == 0
                ? "Propose un plan détaillé étape par étape avant d’implémenter."
                : $"Propose un plan détaillé étape par étape avant d’implémenter : {rest}";
        }

        var matchedSkill = commands.FirstOrDefault(c =>
            c.Action == ChatableSlashActionKind.Skill &&
            string.Equals(c.Command, head, StringComparison.OrdinalIgnoreCase));

        if (matchedSkill is { SkillName: { Length: > 0 } skillName })
        {
            var suffix = rest.Length == 0 ? "Applique ce skill au contexte courant." : rest;
            return isRemoteSsh || string.IsNullOrEmpty(matchedSkill.SkillPath)
                ? $"Utilise le skill `{skillName}`.\n\n{suffix}"
                : $"Utilise le skill `{skillName}` ({matchedSkill.SkillPath}).\n\n{suffix}";
        }

        return trimmed;
    }

    // -------------------------------------------------------------------------
    // @file Project Indexer (1,800 Local / 1,200 WSL & SSH) + Fuzzy Matcher
    // -------------------------------------------------------------------------

    public static async Task<IReadOnlyList<string>> IndexFilesAsync(
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        CancellationToken cancellation = default)
    {
        if (location.Kind == HostKind.Local)
            return await IndexLocalFilesAsync(location.Directory, MaxLocalIndexedFiles, cancellation).ConfigureAwait(false);

        return await IndexRemoteOrWslFilesAsync(location, connections, MaxRemoteIndexedFiles, cancellation).ConfigureAwait(false);
    }

    private static async Task<IReadOnlyList<string>> IndexLocalFilesAsync(
        string directory,
        int maxFiles,
        CancellationToken cancellation)
    {
        var expanded = Path.GetFullPath(AppChannel.ExpandHome(directory));
        if (!Directory.Exists(expanded))
            return [];

        // Fast path: git ls-files -co --exclude-standard -z respects .gitignore and skips build/vendor artifacts automatically.
        var gitExe = Executable.TryFind("git");
        if (gitExe is not null)
        {
            try
            {
                var env = new Dictionary<string, string?>(StringComparer.Ordinal)
                {
                    ["GIT_OPTIONAL_LOCKS"] = "0",
                    ["GIT_TERMINAL_PROMPT"] = "0"
                };
                var cmd = new ConsoleCommand(
                    gitExe,
                    ["-C", expanded, "-c", "core.quotepath=false", "ls-files", "-co", "--exclude-standard", "-z"],
                    expanded,
                    env);
                var res = await CommandRunner.Execute(cmd, seconds: 5, maxOutputBytes: 4 * 1024 * 1024, cancellation: cancellation)
                    .ConfigureAwait(false);
                if (res.ExitCode == 0 && res.Stdout.Length > 0)
                {
                    var parsed = ParseNullSeparatedFileList(res.Stdout, maxFiles);
                    if (parsed.Count > 0)
                        return parsed;
                }
            }
            catch
            {
                // Fall back to bounded directory walk below.
            }
        }

        return await Task.Run(() => ScanLocalDirectoryWalk(expanded, maxFiles, DefaultMaxWalkDepth, cancellation), cancellation)
            .ConfigureAwait(false);
    }

    public static IReadOnlyList<string> ScanLocalDirectoryWalk(
        string directory,
        int maxFiles = MaxLocalIndexedFiles,
        int maxDepth = DefaultMaxWalkDepth,
        CancellationToken cancellation = default)
    {
        var root = Path.TrimEndingDirectorySeparator(Path.GetFullPath(AppChannel.ExpandHome(directory)));
        if (!Directory.Exists(root))
            return [];

        var results = new List<string>(Math.Min(maxFiles, 256));

        void Walk(string currentDir, int depth)
        {
            if (depth > maxDepth || results.Count >= maxFiles || cancellation.IsCancellationRequested)
                return;

            IEnumerable<FileSystemInfo> entries;
            try
            {
                entries = new DirectoryInfo(currentDir).EnumerateFileSystemInfos();
            }
            catch
            {
                return;
            }

            foreach (var entry in entries)
            {
                if (results.Count >= maxFiles || cancellation.IsCancellationRequested)
                    return;

                if (entry.LinkTarget is not null)
                    continue;

                var name = entry.Name;
                if (IgnoredDirectories.Contains(name))
                    continue;

                if ((entry.Attributes & FileAttributes.Directory) != 0)
                {
                    if (name.StartsWith('.') &&
                        !string.Equals(name, ".github", StringComparison.OrdinalIgnoreCase) &&
                        !string.Equals(name, ".vscode", StringComparison.OrdinalIgnoreCase))
                    {
                        continue;
                    }
                    Walk(entry.FullName, depth + 1);
                }
                else
                {
                    var rel = Path.GetRelativePath(root, entry.FullName).Replace('\\', '/');
                    if (rel.Length > 0 && !rel.StartsWith("../", StringComparison.Ordinal))
                        results.Add(rel);
                }
            }
        }

        Walk(root, 0);
        results.Sort(StringComparer.OrdinalIgnoreCase);
        return results;
    }

    private static async Task<IReadOnlyList<string>> IndexRemoteOrWslFilesAsync(
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        int maxFiles,
        CancellationToken cancellation)
    {
        const string remoteIndexScript = """
            import os, shutil, subprocess, sys
            root = os.path.expanduser(sys.argv[1])
            limit = int(sys.argv[2])
            skip = {
                '.git', 'node_modules', 'bin', 'obj', '.build', '.swiftpm',
                'dist', 'build', 'target', '__pycache__', '.venv', 'venv',
                '.next', '.turbo', '.cache', 'DerivedData', 'Pods', '.gradle'
            }
            if not os.path.isdir(root):
                raise SystemExit(0)
            git = shutil.which('git')
            if git:
                env = dict(os.environ)
                env['GIT_OPTIONAL_LOCKS'] = '0'
                env['GIT_TERMINAL_PROMPT'] = '0'
                try:
                    proc = subprocess.run(
                        [git, '-C', root, '-c', 'core.quotepath=false', 'ls-files', '-co', '--exclude-standard', '-z'],
                        stdin=subprocess.DEVNULL, capture_output=True, timeout=4, env=env
                    )
                    if proc.returncode == 0 and proc.stdout:
                        out = []
                        for raw in proc.stdout.split(b'\x00'):
                            if not raw: continue
                            rel = raw.decode('utf-8', 'replace')
                            first = rel.split('/', 1)[0]
                            if first in skip: continue
                            out.append(rel)
                            if len(out) >= limit: break
                        if out:
                            out.sort(key=str.casefold)
                            sys.stdout.write('\n'.join(out))
                            raise SystemExit(0)
                except Exception:
                    pass
            out = []
            base_depth = root.rstrip(os.sep).count(os.sep)
            for cur, dirs, files in os.walk(root):
                depth = cur.rstrip(os.sep).count(os.sep) - base_depth
                dirs[:] = [d for d in sorted(dirs) if d not in skip and not (d.startswith('.') and d not in {'.github', '.vscode'})]
                if depth >= 5:
                    dirs[:] = []
                for f in sorted(files):
                    if f in skip or f == '.DS_Store': continue
                    rel = os.path.relpath(os.path.join(cur, f), root).replace('\\', '/')
                    out.append(rel)
                    if len(out) >= limit:
                        sys.stdout.write('\n'.join(out))
                        raise SystemExit(0)
            out.sort(key=str.casefold)
            sys.stdout.write('\n'.join(out))
            """;

        try
        {
            var raw = await RunPosixPythonAsync(
                location,
                connections,
                remoteIndexScript,
                [location.Directory, maxFiles.ToString(CultureInfo.InvariantCulture)],
                seconds: 8,
                cancellation).ConfigureAwait(false);

            return CommandRunner.Decode(raw)
                .Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
                .Where(p => p.Length > 0)
                .ToArray();
        }
        catch
        {
            return [];
        }
    }

    private static List<string> ParseNullSeparatedFileList(byte[] stdout, int maxFiles)
    {
        var results = new List<string>(Math.Min(maxFiles, 256));
        var span = stdout.AsSpan();
        var cursor = 0;

        while (cursor < span.Length && results.Count < maxFiles)
        {
            var nul = span[cursor..].IndexOf((byte)0);
            ReadOnlySpan<byte> chunk;
            if (nul < 0)
            {
                chunk = span[cursor..];
                cursor = span.Length;
            }
            else
            {
                chunk = span.Slice(cursor, nul);
                cursor += nul + 1;
            }
            if (chunk.IsEmpty) continue;

            var rel = Encoding.UTF8.GetString(chunk).Replace('\\', '/');
            var slash = rel.IndexOf('/');
            var topSegment = slash >= 0 ? rel[..slash] : rel;
            if (IgnoredDirectories.Contains(topSegment))
                continue;

            results.Add(rel);
        }

        results.Sort(StringComparer.OrdinalIgnoreCase);
        return results;
    }

    /// <summary>
    /// Ranked fuzzy matcher for <c>@file</c> autocomplete: prioritizes exact filename, filename prefix,
    /// path prefix, filename substring, path substring, and boundary-aware fuzzy character subsequence matches.
    /// </summary>
    public static IReadOnlyList<string> FilterFiles(
        IReadOnlyList<string> files,
        string? query,
        int limit = 10)
    {
        var q = (query ?? "").Trim().Replace('\\', '/').ToLowerInvariant();
        if (q.Length == 0)
            return files.Take(limit).ToArray();

        var scored = new List<(string Path, int Tier, int Penalty)>();
        foreach (var path in files)
        {
            var normalized = path.Replace('\\', '/');
            var lowerPath = normalized.ToLowerInvariant();
            var slash = lowerPath.LastIndexOf('/');
            var lowerName = slash >= 0 ? lowerPath[(slash + 1)..] : lowerPath;
            var origName = slash >= 0 ? normalized[(slash + 1)..] : normalized;

            if (string.Equals(lowerName, q, StringComparison.Ordinal))
            {
                scored.Add((path, 0, normalized.Length));
            }
            else if (lowerName.StartsWith(q, StringComparison.Ordinal))
            {
                scored.Add((path, 1, lowerName.Length * 4 + normalized.Length));
            }
            else if (lowerPath.StartsWith(q, StringComparison.Ordinal))
            {
                scored.Add((path, 2, normalized.Length));
            }
            else if (lowerName.Contains(q, StringComparison.Ordinal))
            {
                scored.Add((path, 3, lowerName.IndexOf(q, StringComparison.Ordinal) * 4 + normalized.Length));
            }
            else if (lowerPath.Contains(q, StringComparison.Ordinal))
            {
                scored.Add((path, 4, lowerPath.IndexOf(q, StringComparison.Ordinal) * 2 + normalized.Length));
            }
            else if (!q.Contains('/') && TryFuzzySubsequenceScore(q, origName, out var namePenalty))
            {
                scored.Add((path, 5, namePenalty + normalized.Length));
            }
            else if (TryFuzzySubsequenceScore(q, normalized, out var pathPenalty))
            {
                scored.Add((path, 6, pathPenalty + normalized.Length));
            }
        }

        scored.Sort((a, b) =>
        {
            var tierCmp = a.Tier.CompareTo(b.Tier);
            if (tierCmp != 0) return tierCmp;
            var penCmp = a.Penalty.CompareTo(b.Penalty);
            if (penCmp != 0) return penCmp;
            return string.Compare(a.Path, b.Path, StringComparison.OrdinalIgnoreCase);
        });

        return scored.Take(limit).Select(s => s.Path).ToArray();
    }

    private static bool TryFuzzySubsequenceScore(string lowerQuery, string candidate, out int penalty)
    {
        penalty = 0;
        if (lowerQuery.Length == 0 || lowerQuery.Length > candidate.Length)
            return false;

        int qi = 0, lastMatch = -1;
        for (var ci = 0; ci < candidate.Length && qi < lowerQuery.Length; ci++)
        {
            var c = candidate[ci];
            if (char.ToLowerInvariant(c) != lowerQuery[qi])
                continue;

            var isBoundary = ci == 0 ||
                             candidate[ci - 1] is '/' or '\\' or '_' or '-' or '.' ||
                             (char.IsUpper(c) && !char.IsUpper(candidate[ci - 1]));

            if (lastMatch >= 0)
            {
                var gap = ci - lastMatch - 1;
                penalty += gap == 0 ? 0 : (isBoundary ? 2 + Math.Min(gap, 8) : 6 + gap * 2);
            }
            else
            {
                penalty += isBoundary ? ci : ci + 5;
            }

            lastMatch = ci;
            qi++;
        }

        return qi == lowerQuery.Length;
    }

    private static Task<byte[]> RunPosixPythonAsync(
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        string pythonScript,
        IReadOnlyList<string> scriptArgs,
        int seconds,
        CancellationToken cancellation)
    {
        ConsoleCommand cmd;
        if (location.Kind == HostKind.Wsl)
        {
            var shellLine = ExecutionLocation.RemotePathExport +
                            Posix.Command(["python3", "-c", pythonScript, .. scriptArgs]);
            cmd = new ConsoleCommand(ExecutionLocation.WslExe,
                ["--distribution", location.Distribution!, "--cd", "~", "--exec", "/bin/sh", "-c", shellLine]);
        }
        else
        {
            var homeLoc = location with { Directory = "~" };
            cmd = homeLoc.Command(connections, "python3", ["-c", pythonScript, .. scriptArgs]);
        }

        return CommandRunner.Run(cmd, seconds: seconds, cancellation: cancellation);
    }
}
