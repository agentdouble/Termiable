import Foundation

/// Builds safe, encoding-clean Windows PowerShell commands for OpenSSH hosts
/// (compatible with PowerShell 5.1, PowerShell 7+, and cmd.exe as OpenSSH DefaultShell).
public enum WindowsRemoteShell {
    /// Forces silent progress (avoids CLIXML stderr pollution) and UTF-8 without BOM
    /// so JSON and accented file names work reliably on PowerShell 5.1 (whose default console
    /// code page is often `ibm850` / `cp437`).
    public static let utf8Header = """
    $ProgressPreference = 'SilentlyContinue'
    [Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false)
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    """

    /// Shared PowerShell helper resolving `~`, `~/...`, `~\...`, and `%ENV%` paths.
    public static let resolvePathHelper = """
    function Resolve-TermiaPath([string]$raw) {
        $p = $raw.Trim()
        if ($p -eq '~') {
            $p = $HOME
        } elseif ($p.StartsWith('~/') -or $p.StartsWith('~\\')) {
            $p = Join-Path $HOME $p.Substring(2)
        }
        $p = [Environment]::ExpandEnvironmentVariables($p)
        return $p
    }
    """

    /// Shared PowerShell helper resolving a CLI agent executable (`claude`, `agy`, `codex`)
    /// preferring native `.exe` over `.cmd`/`.bat` and `.ps1` wrappers.
    public static let resolveAgentHelper = """
    function Resolve-TermiaAgent([string]$agentName) {
        $all = @(Get-Command $agentName -CommandType Application,ExternalScript -All -ErrorAction SilentlyContinue | Where-Object { $_.Source })
        $exe = $all | Where-Object { $_.Source -match '\\.exe$' } | Select-Object -First 1
        if ($exe) { return $exe.Source }
        $cmd = $all | Where-Object { $_.Source -match '\\.(cmd|bat)$' } | Select-Object -First 1
        if ($cmd) { return $cmd.Source }
        $ps1 = $all | Where-Object { $_.Source -match '\\.ps1$' } | Select-Object -First 1
        if ($ps1) { return $ps1.Source }
        $any = $all | Select-Object -First 1
        if ($any) { return $any.Source }
        return $null
    }
    """

    /// Embeds an arbitrary string inside PowerShell using Base64 UTF-8 decoding.
    /// Completely immune to quoting, Unicode curly quotes, `$` interpolation, backticks,
    /// and newlines in PowerShell 5.1+.
    public static func literalExpression(_ value: String) -> String {
        let encoded = Data(value.utf8).base64EncodedString()
        return "[System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('\(encoded)'))"
    }

    /// Encodes a PowerShell script as UTF-16LE Base64 for `-EncodedCommand`.
    /// Because Base64 uses only `[A-Za-z0-9+/=]`, this command works identically whether the
    /// remote OpenSSH DefaultShell is `powershell.exe`, `pwsh.exe`, or `cmd.exe`.
    public static func encodedCommand(
        _ script: String,
        nonInteractive: Bool = true,
        noExit: Bool = false
    ) -> String {
        let fullScript = nonInteractive ? (utf8Header + "\n" + script) : script
        let utf16LE = encodeUTF16LE(fullScript)
        let payload = utf16LE.base64EncodedString()
        if noExit {
            return "powershell.exe -NoLogo -NoExit -EncodedCommand \(payload)"
        }
        if nonInteractive {
            return "powershell.exe -NoProfile -NonInteractive -EncodedCommand \(payload)"
        }
        return "powershell.exe -NoProfile -EncodedCommand \(payload)"
    }

    /// Decodes a `powershell.exe ... -EncodedCommand <base64>` string back to its script text.
    public static func decodeEncodedCommand(_ command: String) -> String? {
        guard let range = command.range(of: "-EncodedCommand ") else { return nil }
        let base64 = command[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = Data(base64Encoded: base64) else { return nil }
        return String(data: data, encoding: .utf16LittleEndian)
    }

    /// Probing a Windows host verifies PowerShell responsiveness and returns the computer name.
    public static func probeCommand() -> String {
        let script = """
        $name = $env:COMPUTERNAME
        if (-not $name) { $name = [System.Net.Dns]::GetHostName() }
        [Console]::Out.WriteLine($name)
        """
        return encodedCommand(script, nonInteractive: true, noExit: false)
    }

    /// Lightweight readiness check used by `RemoteExecution.prepare` and reconnect coalescing.
    public static func prepareCommand() -> String {
        encodedCommand("[Console]::Out.WriteLine('ok')", nonInteractive: true, noExit: false)
    }

    /// Lists subdirectories of a Windows path and emits `RemoteFolder` UTF-8 JSON.
    public static func listFoldersCommand(at path: String) -> String {
        let pathExpr = literalExpression(path)
        let missingMessage = literalExpression("Le dossier distant n’existe pas.")
        let script = """
        \(resolvePathHelper)
        $target = Resolve-TermiaPath (\(pathExpr))
        if (-not (Test-Path -LiteralPath $target -PathType Container)) {
            [Console]::Error.WriteLine(\(missingMessage))
            exit 1
        }
        try {
            $item = Get-Item -LiteralPath $target -Force -ErrorAction Stop
            $full = $item.FullName
        } catch {
            [Console]::Error.WriteLine($_.Exception.Message)
            exit 1
        }
        $dirs = @(Get-ChildItem -LiteralPath $full -Directory -Force -ErrorAction SilentlyContinue | Sort-Object { $_.Name.ToLowerInvariant() } | ForEach-Object { @{ name = $_.Name; path = $_.FullName } })
        $json = @{ path = $full; directories = @($dirs) } | ConvertTo-Json -Compress -Depth 4
        [Console]::Out.WriteLine($json)
        """
        return encodedCommand(script, nonInteractive: true, noExit: false)
    }

    /// Creates a new project directory under `root` and prints its canonical Windows path.
    public static func createFolderCommand(root: String, name: String) -> String {
        let rootExpr = literalExpression(root)
        let nameExpr = literalExpression(name)
        let existsMessage = literalExpression("Ce dossier existe déjà sur la machine distante.")
        let script = """
        \(resolvePathHelper)
        $rootPath = Resolve-TermiaPath (\(rootExpr))
        $folderName = \(nameExpr)
        try {
            if (-not (Test-Path -LiteralPath $rootPath -PathType Container)) {
                New-Item -ItemType Directory -Path $rootPath -Force -ErrorAction Stop | Out-Null
            }
            $rootFull = (Get-Item -LiteralPath $rootPath -Force -ErrorAction Stop).FullName
            $dest = Join-Path $rootFull $folderName
            if (Test-Path -LiteralPath $dest) {
                [Console]::Error.WriteLine(\(existsMessage))
                exit 1
            }
            $created = New-Item -ItemType Directory -Path $dest -ErrorAction Stop
            [Console]::Out.WriteLine($created.FullName)
        } catch {
            [Console]::Error.WriteLine($_.Exception.Message)
            exit 1
        }
        """
        return encodedCommand(script, nonInteractive: true, noExit: false)
    }

    /// Opens an interactive PowerShell session positioned in `directory` without requiring
    /// `tmux` or POSIX `session.sh`. Defines lightweight agent wrappers (`claude`, `codex`, `agy`)
    /// so interactive agents emit OSC 7501 status and appear in Termiable's Agents panel.
    public static func interactiveTerminalCommand(directory: String) -> String {
        let dirExpr = literalExpression(directory)
        let script = """
        $ProgressPreference = 'SilentlyContinue'
        $env:TERM_PROGRAM = 'Mimpli'
        $env:COLORTERM = 'truecolor'
        \(resolvePathHelper)
        \(resolveAgentHelper)
        function Invoke-TermiaInteractiveAgent([string]$cmdName, [string]$appId, [object[]]$agentArgs) {
            $exe = Resolve-TermiaAgent $cmdName
            if (-not $exe) {
                Write-Error ("La commande '" + $cmdName + "' est introuvable sur cette machine.")
                return
            }
            $esc = [char]27
            $bel = [char]7
            [Console]::Write("$esc]7501;app=$appId:state=working$bel")
            try {
                & $exe @agentArgs
            } finally {
                [Console]::Write("$esc]7501;app=$appId:state=clear$bel")
            }
        }
        function global:claude { Invoke-TermiaInteractiveAgent 'claude' 'claude' $args }
        function global:codex { Invoke-TermiaInteractiveAgent 'codex' 'codex' $args }
        function global:agy { Invoke-TermiaInteractiveAgent 'agy' 'antigravity' $args }
        $target = Resolve-TermiaPath (\(dirExpr))
        if (Test-Path -LiteralPath $target -PathType Container) {
            try { Set-Location -LiteralPath $target -ErrorAction Stop } catch {}
        } else {
            Write-Warning ("Dossier introuvable : " + $target)
        }
        [Console]::Write("$([char]27)]0;Mimpli remote ready$([char]7)")
        """
        return encodedCommand(script, nonInteractive: false, noExit: true)
    }

    /// Creates an isolated Git worktree on Windows using native `git.exe` + PowerShell.
    public static func createWorktreeCommand(projectPath: String, projectID: UUID, sessionID: UUID) -> String {
        let projectExpr = literalExpression(projectPath)
        let projectIDString = projectID.uuidString.lowercased()
        let sessionIDString = sessionID.uuidString.lowercased()
        let missingGitMessage = literalExpression("Git est introuvable sur cette machine Windows.")
        let missingProjectMessage = literalExpression("Le dossier du projet distant n’existe pas.")
        let script = """
        \(resolvePathHelper)
        if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
            [Console]::Error.WriteLine(\(missingGitMessage))
            exit 1
        }
        $target = Resolve-TermiaPath (\(projectExpr))
        if (-not (Test-Path -LiteralPath $target -PathType Container)) {
            [Console]::Error.WriteLine(\(missingProjectMessage))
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
        $root = Join-Path (Join-Path (Join-Path $HOME '.local\\share\\termish\\worktrees') '\(projectIDString)') '\(sessionIDString)'
        New-Item -ItemType Directory -Path $root -Force -ErrorAction Stop | Out-Null
        $destination = Join-Path $root $repoName
        $branch = 'termish/\(sessionIDString)'
        $addOut = & git -C $repoFull worktree add -b $branch -- $destination $commit 2>&1
        if ($LASTEXITCODE -ne 0) {
            $msg = ($addOut | Out-String).Trim()
            if (-not $msg) { $msg = "git worktree add a échoué ($LASTEXITCODE)." }
            [Console]::Error.WriteLine($msg)
            exit 1
        }
        $workPath = $destination
        if ($prefix) {
            $rel = $prefix.TrimEnd('/').Replace('/', '\\')
            if ($rel) { $workPath = Join-Path $destination $rel }
        }
        $payload = @{
            workspace = @{
                path = $workPath
                rootPath = $destination
                branch = $branch
                baseCommit = $commit
            }
            sourceHasChanges = $dirty
        }
        [Console]::Out.WriteLine(($payload | ConvertTo-Json -Compress -Depth 4))
        """
        return encodedCommand(script, nonInteractive: true, noExit: false)
    }

    /// Strips PowerShell `#< CLIXML` wrappers from stderr so error messages stay readable.
    public static func cleanStderr(_ stderr: String) -> String {
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#< CLIXML") else { return trimmed }
        var extracted: [String] = []
        let pattern = #"<S S="Error">(.*?)</S>"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) {
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            for match in regex.matches(in: trimmed, options: [], range: range) {
                if let textRange = Range(match.range(at: 1), in: trimmed) {
                    let piece = String(trimmed[textRange])
                        .replacingOccurrences(of: "_x000D__x000A_", with: "\n")
                        .replacingOccurrences(of: "_x000A_", with: "\n")
                        .replacingOccurrences(of: "&lt;", with: "<")
                        .replacingOccurrences(of: "&gt;", with: ">")
                        .replacingOccurrences(of: "&amp;", with: "&")
                        .replacingOccurrences(of: "&quot;", with: "\"")
                        .replacingOccurrences(of: "&apos;", with: "'")
                    extracted.append(piece)
                }
            }
        }
        let joined = extracted.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? "" : joined
    }

    public static func unsupportedFeatureMessage(for feature: String) -> String {
        "\(feature) nécessite actuellement une machine distante Linux ou macOS. Les terminaux et dossiers Windows restent utilisables."
    }

    private static func encodeUTF16LE(_ string: String) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(string.utf16.count * 2)
        for unit in string.utf16 {
            bytes.append(UInt8(unit & 0xFF))
            bytes.append(UInt8((unit >> 8) & 0xFF))
        }
        return Data(bytes)
    }
}
