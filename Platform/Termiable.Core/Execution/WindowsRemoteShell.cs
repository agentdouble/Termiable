using System.Text;
using System.Text.RegularExpressions;

namespace Termiable.Core.Execution;

/// <summary>
/// Builds safe, encoding-clean Windows PowerShell commands for OpenSSH hosts
/// (compatible with PowerShell 5.1, PowerShell 7+, and cmd.exe as OpenSSH DefaultShell).
/// Mirrors <c>Sources/RemoteSSH/WindowsRemoteShell.swift</c>.
/// </summary>
public static partial class WindowsRemoteShell
{
    public const string Utf8Header = """
        $ProgressPreference = 'SilentlyContinue'
        [Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false)
        [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
        $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
        """;

    public const string ResolvePathHelper = """
        function Resolve-TermiaPath([string]$raw) {
            $p = $raw.Trim()
            if ($p -eq '~') {
                $p = $HOME
            } elseif ($p.StartsWith('~/') -or $p.StartsWith('~\')) {
                $p = Join-Path $HOME $p.Substring(2)
            }
            $p = [Environment]::ExpandEnvironmentVariables($p)
            return $p
        }
        """;

    public static bool LooksLikeWindowsPath(string? path)
    {
        if (string.IsNullOrWhiteSpace(path))
            return false;
        var p = path.Trim();
        return (p.Length >= 2 && char.IsAsciiLetter(p[0]) && p[1] == ':') ||
               p.StartsWith(@"\\", StringComparison.Ordinal);
    }

    /// <summary>
    /// Embeds an arbitrary string inside PowerShell using Base64 UTF-8 decoding.
    /// Immune to quoting, curly quotes, <c>$</c> interpolation, backticks, and newlines.
    /// </summary>
    public static string LiteralExpression(string value)
    {
        var encoded = Convert.ToBase64String(Encoding.UTF8.GetBytes(value));
        return $"[System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('{encoded}'))";
    }

    /// <summary>
    /// Encodes a PowerShell script as UTF-16LE Base64 for <c>-EncodedCommand</c>.
    /// Works identically whether the remote OpenSSH DefaultShell is powershell.exe, pwsh.exe, or cmd.exe.
    /// </summary>
    public static string EncodedCommand(string script, bool nonInteractive = true, bool noExit = false)
    {
        var fullScript = nonInteractive ? Utf8Header + "\n" + script : script;
        var payload = Convert.ToBase64String(Encoding.Unicode.GetBytes(fullScript));
        if (noExit)
            return $"powershell.exe -NoLogo -NoExit -EncodedCommand {payload}";
        if (nonInteractive)
            return $"powershell.exe -NoProfile -NonInteractive -EncodedCommand {payload}";
        return $"powershell.exe -NoProfile -EncodedCommand {payload}";
    }

    public static string? DecodeEncodedCommand(string command)
    {
        const string marker = "-EncodedCommand ";
        var idx = command.IndexOf(marker, StringComparison.OrdinalIgnoreCase);
        if (idx < 0)
            return null;
        var base64 = command[(idx + marker.Length)..].Trim();
        try
        {
            var bytes = Convert.FromBase64String(base64);
            return Encoding.Unicode.GetString(bytes);
        }
        catch
        {
            return null;
        }
    }

    public static string ProbeCommand() =>
        EncodedCommand("""
            $name = $env:COMPUTERNAME
            if (-not $name) { $name = [System.Net.Dns]::GetHostName() }
            [Console]::Out.WriteLine($name)
            """, nonInteractive: true, noExit: false);

    public static string PrepareCommand() =>
        EncodedCommand("[Console]::Out.WriteLine('ok')", nonInteractive: true, noExit: false);

    public static string ValidateFolderCommand(string path)
    {
        var pathExpr = LiteralExpression(path);
        var missingMessage = LiteralExpression("Le dossier distant n’existe pas.");
        var script = $$"""
            {{ResolvePathHelper}}
            $target = Resolve-TermiaPath ({{pathExpr}})
            if (-not (Test-Path -LiteralPath $target -PathType Container)) {
                [Console]::Error.WriteLine({{missingMessage}})
                exit 1
            }
            $item = Get-Item -LiteralPath $target -Force -ErrorAction Stop
            [Console]::Out.WriteLine($item.FullName)
            """;
        return EncodedCommand(script, nonInteractive: true, noExit: false);
    }

    public static string ListFoldersCommand(string path)
    {
        var pathExpr = LiteralExpression(path);
        var missingMessage = LiteralExpression("Le dossier distant n’existe pas.");
        var script = $$"""
            {{ResolvePathHelper}}
            $target = Resolve-TermiaPath ({{pathExpr}})
            if (-not (Test-Path -LiteralPath $target -PathType Container)) {
                [Console]::Error.WriteLine({{missingMessage}})
                exit 1
            }
            try {
                $item = Get-Item -LiteralPath $target -Force -ErrorAction Stop
                $full = $item.FullName
                $parent = if ($item.Parent) { $item.Parent.FullName } else { $full }
            } catch {
                [Console]::Error.WriteLine($_.Exception.Message)
                exit 1
            }
            $dirs = @(Get-ChildItem -LiteralPath $full -Directory -Force -ErrorAction SilentlyContinue | Sort-Object { $_.Name.ToLowerInvariant() } | ForEach-Object { $_.Name })
            $json = @{ path = $full; parent = $parent; folders = @($dirs) } | ConvertTo-Json -Compress -Depth 4
            [Console]::Out.WriteLine($json)
            """;
        return EncodedCommand(script, nonInteractive: true, noExit: false);
    }

    public static string CreateFolderCommand(string root, string name)
    {
        var rootExpr = LiteralExpression(root);
        var nameExpr = LiteralExpression(name);
        var existsMessage = LiteralExpression("Ce dossier existe déjà sur la machine distante.");
        var script = $$"""
            {{ResolvePathHelper}}
            $rootPath = Resolve-TermiaPath ({{rootExpr}})
            $folderName = {{nameExpr}}
            try {
                if (-not (Test-Path -LiteralPath $rootPath -PathType Container)) {
                    New-Item -ItemType Directory -Path $rootPath -Force -ErrorAction Stop | Out-Null
                }
                $rootFull = (Get-Item -LiteralPath $rootPath -Force -ErrorAction Stop).FullName
                $dest = Join-Path $rootFull $folderName
                if (Test-Path -LiteralPath $dest) {
                    [Console]::Error.WriteLine({{existsMessage}})
                    exit 1
                }
                $created = New-Item -ItemType Directory -Path $dest -ErrorAction Stop
                [Console]::Out.WriteLine($created.FullName)
            } catch {
                [Console]::Error.WriteLine($_.Exception.Message)
                exit 1
            }
            """;
        return EncodedCommand(script, nonInteractive: true, noExit: false);
    }

    public static string InteractiveTerminalCommand(string directory)
    {
        var dirExpr = LiteralExpression(directory);
        var script = $$"""
            $ProgressPreference = 'SilentlyContinue'
            $env:TERM_PROGRAM = 'Termiable'
            $env:COLORTERM = 'truecolor'
            {{ResolvePathHelper}}
            $target = Resolve-TermiaPath ({{dirExpr}})
            if (Test-Path -LiteralPath $target -PathType Container) {
                try { Set-Location -LiteralPath $target -ErrorAction Stop } catch {}
            } else {
                Write-Warning ("Dossier introuvable : " + $target)
            }
            [Console]::Write("$([char]27)]0;Mimpli remote ready$([char]7)")
            """;
        return EncodedCommand(script, nonInteractive: false, noExit: true);
    }

    public static string CreateWorktreeCommand(string projectPath, Guid projectId, Guid sessionId, string? branchOverride = null)
    {
        var projectExpr = LiteralExpression(projectPath);
        var projectIdString = projectId.ToString("D").ToLowerInvariant();
        var sessionIdString = sessionId.ToString("D").ToLowerInvariant();
        var branchExpr = LiteralExpression(string.IsNullOrWhiteSpace(branchOverride) ? $"termish/{sessionIdString}" : branchOverride);
        var missingGitMessage = LiteralExpression("Git est introuvable sur cette machine Windows.");
        var missingProjectMessage = LiteralExpression("Le dossier du projet distant n’existe pas.");

        var script = $$"""
            {{ResolvePathHelper}}
            if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
                [Console]::Error.WriteLine({{missingGitMessage}})
                exit 1
            }
            $target = Resolve-TermiaPath ({{projectExpr}})
            if (-not (Test-Path -LiteralPath $target -PathType Container)) {
                [Console]::Error.WriteLine({{missingProjectMessage}})
                exit 1
            }
            function Invoke-TermiaGit([string]$cwd, [string[]]$gitArgs) {
                $out = & git -C $cwd @gitArgs 2>&1
                if ($LASTEXITCODE -ne 0) {
                    $msg = ($out | Out-String).Trim()
                    if (-not $msg) { $msg = "La commande git a échoué ($LASTEXITCODE)." }
                    [Console]::Error.WriteLine($msg)
                    exit 1
                }
                return (($out | Out-String) -replace "`r`n$", "" -replace "`n$", "")
            }
            $repository = Invoke-TermiaGit $target @('rev-parse', '--show-toplevel')
            $commit = Invoke-TermiaGit $target @('rev-parse', '--verify', 'HEAD^{commit}')
            $prefix = Invoke-TermiaGit $target @('rev-parse', '--show-prefix')
            if ($prefix) {
                $trimmedPrefix = $prefix.TrimEnd('/')
                $null = Invoke-TermiaGit $target @('cat-file', '-e', ($commit + ':' + $trimmedPrefix))
            }
            $statusText = Invoke-TermiaGit $target @('status', '--porcelain')
            $dirty = -not [string]::IsNullOrWhiteSpace($statusText)
            $repoFull = [System.IO.Path]::GetFullPath($repository)
            $repoName = Split-Path -Leaf $repoFull
            $root = Join-Path (Join-Path (Join-Path $HOME '.local\share\termish\worktrees') '{{projectIdString}}') '{{sessionIdString}}'
            New-Item -ItemType Directory -Path $root -Force -ErrorAction Stop | Out-Null
            $destination = Join-Path $root $repoName
            $branch = {{branchExpr}}
            $addOut = & git -C $repoFull worktree add -b $branch -- $destination $commit 2>&1
            if ($LASTEXITCODE -ne 0) {
                $msg = ($addOut | Out-String).Trim()
                if (-not $msg) { $msg = "git worktree add a échoué ($LASTEXITCODE)." }
                [Console]::Error.WriteLine($msg)
                exit 1
            }
            $workPath = $destination
            if ($prefix) {
                $rel = $prefix.TrimEnd('/').Replace('/', '\')
                if ($rel) { $workPath = Join-Path $destination $rel }
            }
            $payload = @{
                repository = $repoFull
                root = $destination
                path = $workPath
                branch = $branch
                commit = $commit
                dirty = $dirty
            }
            [Console]::Out.WriteLine(($payload | ConvertTo-Json -Compress -Depth 4))
            """;
        return EncodedCommand(script, nonInteractive: true, noExit: false);
    }

    /// <summary>
    /// Strips PowerShell <c>#&lt; CLIXML</c> wrappers from stderr so error messages stay readable.
    /// </summary>
    public static string CleanStderr(string stderr)
    {
        var trimmed = stderr.Trim();
        if (!trimmed.StartsWith("#< CLIXML", StringComparison.Ordinal))
            return trimmed;

        var extracted = new List<string>();
        foreach (Match match in CliXmlErrorRegex().Matches(trimmed))
        {
            var piece = match.Groups[1].Value
                .Replace("_x000D__x000A_", "\n", StringComparison.Ordinal)
                .Replace("_x000A_", "\n", StringComparison.Ordinal)
                .Replace("&lt;", "<", StringComparison.Ordinal)
                .Replace("&gt;", ">", StringComparison.Ordinal)
                .Replace("&amp;", "&", StringComparison.Ordinal)
                .Replace("&quot;", "\"", StringComparison.Ordinal)
                .Replace("&apos;", "'", StringComparison.Ordinal);
            extracted.Add(piece);
        }
        return string.Concat(extracted).Trim();
    }

    public static string UnsupportedFeatureMessage(string feature) =>
        $"{feature} nécessite actuellement une machine distante Linux ou macOS. Les terminaux et dossiers Windows restent utilisables.";

    [GeneratedRegex(@"<S S=""Error"">(.*?)</S>", RegexOptions.Singleline)]
    private static partial Regex CliXmlErrorRegex();
}
