import AgentsCore
import Foundation
import RemoteSSH

/// Pure PowerShell (`-EncodedCommand`) builders enabling full Chatable and CTO worker support
/// on remote Windows OpenSSH hosts (PowerShell 5.1+ / 7+, no Python or POSIX shell required).
public enum WindowsRemoteAgentSupport {
    /// Stdin framing prefix for delivering launch metadata + `worker.ps1` ahead of the raw UTF-8
    /// prompt on `start` invocations, keeping the SSH `-EncodedCommand` constant-size and well
    /// below Windows' `cmd.exe` (8,191) and `CreateProcessW` (32,767) limits.
    public static let workerStdinPrefix = "__TERMIA_RUN_INIT__:"

    /// Builds the UTF-8 stdin payload for starting a detached Windows remote run:
    /// line 1 carries `workerStdinPrefix` + compact JSON (`agent`, `directory`, `cid`, `images`,
    /// `model`, `effort`, `worker_b64`, `tail_b64`), followed by `\n` and the raw UTF-8 prompt of arbitrary length.
    public static func remoteRunStdinData(
        for request: ChatableTurnRequest,
        remoteImagePaths: [String] = [],
        prompt: String
    ) -> Data {
        let meta: [String: Any] = [
            "agent": request.agent.rawValue,
            "directory": request.directory,
            "cid": request.conversationID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            "images": remoteImagePaths,
            "model": request.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            "effort": request.effort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            "worker_b64": Data(workerScriptSource.utf8).base64EncodedString(),
            "tail_b64": Data(remoteTailScript().utf8).base64EncodedString(),
        ]
        let metaData = (try? JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys])) ?? Data("{}".utf8)
        var data = Data()
        data.reserveCapacity(workerStdinPrefix.utf8.count + metaData.count + 1 + prompt.utf8.count)
        data.append(contentsOf: workerStdinPrefix.utf8)
        data.append(metaData)
        data.append(0x0a)
        data.append(contentsOf: prompt.utf8)
        return data
    }

    /// Detached worker script executed via WMI (`Win32_Process.Create`) so SSH disconnects
    /// never kill running Windows agents. Streams child stdout/stderr unbuffered into
    /// `stdout.jsonl` and `stderr.log` with `FileShare.ReadWrite` so the SSH tailer can read live.
    static let workerScriptSource = #"""
    param([Parameter(Mandatory=$true)][string]$RunDir)
    $ProgressPreference = 'SilentlyContinue'
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [Console]::InputEncoding = $utf8NoBom
    [Console]::OutputEncoding = $utf8NoBom
    $OutputEncoding = $utf8NoBom

    $configPath = Join-Path $RunDir 'config.json'
    $promptPath = Join-Path $RunDir 'prompt.txt'
    $stdoutPath = Join-Path $RunDir 'stdout.jsonl'
    $stderrPath = Join-Path $RunDir 'stderr.log'
    $metaPath = Join-Path $RunDir 'meta.json'
    $donePath = Join-Path $RunDir 'done.json'

    try {
        $runsRoot = Split-Path -Parent $RunDir
        $selfName = Split-Path -Leaf $RunDir
        $cutoff = (Get-Date).AddHours(-24)
        Get-ChildItem -LiteralPath $runsRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            if ($_.Name -ne $selfName) {
                $dm = Join-Path $_.FullName 'done.json'
                if ((Test-Path -LiteralPath $dm) -and ((Get-Item -LiteralPath $dm).LastWriteTime -lt $cutoff)) {
                    Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    } catch {}

    function Write-AtomicUtf8([string]$path, [string]$content) {
        $tmp = $path + '.' + $PID + '.tmp'
        [System.IO.File]::WriteAllText($tmp, $content, $utf8NoBom)
        for ($attempt = 0; $attempt -lt 5; $attempt++) {
            try {
                if (Test-Path -LiteralPath $path) {
                    [System.IO.File]::Delete($path)
                }
                [System.IO.File]::Move($tmp, $path)
                return
            } catch {
                if ($attempt -eq 4) {
                    [System.IO.File]::WriteAllText($path, $content, $utf8NoBom)
                    try { [System.IO.File]::Delete($tmp) } catch {}
                    return
                }
                Start-Sleep -Milliseconds 25
            }
        }
    }

    function Write-Done([int]$rc, [bool]$cancelled = $false) {
        if (Test-Path -LiteralPath $donePath) { return }
        $epoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $json = (@{ exit_code = $rc; cancelled = $cancelled; finished_at = $epoch } | ConvertTo-Json -Compress)
        Write-AtomicUtf8 $donePath $json
    }

    function ConvertTo-Win32Arg([string]$arg) {
        if ($null -eq $arg -or $arg.Length -eq 0) { return '""' }
        if ($arg -notmatch '[\s"\\]') { return $arg }
        $sb = [System.Text.StringBuilder]::new()
        $null = $sb.Append('"')
        $bsCount = 0
        for ($i = 0; $i -lt $arg.Length; $i++) {
            $ch = $arg[$i]
            if ($ch -eq '\') {
                $bsCount++
            } elseif ($ch -eq '"') {
                $null = $sb.Append('\', $bsCount * 2 + 1)
                $null = $sb.Append('"')
                $bsCount = 0
            } else {
                if ($bsCount -gt 0) {
                    $null = $sb.Append('\', $bsCount)
                    $bsCount = 0
                }
                $null = $sb.Append($ch)
            }
        }
        if ($bsCount -gt 0) {
            $null = $sb.Append('\', $bsCount * 2)
        }
        $null = $sb.Append('"')
        return $sb.ToString()
    }

    $outStream = $null
    $errStream = $null
    try {
        $cfg = [System.IO.File]::ReadAllText($configPath, $utf8NoBom) | ConvertFrom-Json
        $prompt = [System.IO.File]::ReadAllText($promptPath, $utf8NoBom)
        $agent = [string]$cfg.agent
        $exe = [string]$cfg.exe
        $target = [string]$cfg.target
        $cid = if ($cfg.cid) { [string]$cfg.cid } else { '' }
        $model = if ($cfg.model) { [string]$cfg.model } else { '' }
        $effort = if ($cfg.effort) { [string]$cfg.effort } else { '' }
        $images = @()
        if ($cfg.images) { $images = @($cfg.images | ForEach-Object { [string]$_ } | Where-Object { $_ }) }
        $addDirs = @()
        if ($cfg.add_dirs) { $addDirs = @($cfg.add_dirs | ForEach-Object { [string]$_ } | Where-Object { $_ }) }
        if ($cfg.path_env -and [string]$cfg.path_env) {
            $env:PATH = [string]$cfg.path_env
        }
        $env:AGY_CLI_DISABLE_AUTO_UPDATE = 'true'
        if (-not $env:AGY_CLI_FORCE_FILE_TOKEN_STORAGE) {
            $env:AGY_CLI_FORCE_FILE_TOKEN_STORAGE = '1'
        }

        $cliArgs = [System.Collections.Generic.List[string]]::new()
        $useStdin = $false
        if ($agent -eq 'agy') {
            $cliArgs.Add('--output-format'); $cliArgs.Add('stream-json')
            if ($cid) { $cliArgs.Add('--conversation'); $cliArgs.Add($cid) }
            if ($model) { $cliArgs.Add('--model'); $cliArgs.Add($model) }
            if ($effort) { $cliArgs.Add('--effort'); $cliArgs.Add($effort) }
            foreach ($d in $addDirs) { $cliArgs.Add('--add-dir'); $cliArgs.Add($d) }
            $cliArgs.Add('-p'); $cliArgs.Add($prompt)
            $useStdin = $false
        } elseif ($agent -eq 'claude') {
            $cliArgs.Add('-p')
            $cliArgs.Add('--output-format'); $cliArgs.Add('stream-json')
            $cliArgs.Add('--verbose')
            $cliArgs.Add('--include-partial-messages')
            if ($cid) { $cliArgs.Add('--resume'); $cliArgs.Add($cid) }
            if ($model) { $cliArgs.Add('--model'); $cliArgs.Add($model) }
            if ($effort) { $cliArgs.Add('--effort'); $cliArgs.Add($effort) }
            foreach ($d in $addDirs) { $cliArgs.Add('--add-dir'); $cliArgs.Add($d) }
            $useStdin = $true
        } elseif ($agent -eq 'codex') {
            if ($cid) {
                $cliArgs.Add('exec'); $cliArgs.Add('resume'); $cliArgs.Add($cid)
                $cliArgs.Add('--json'); $cliArgs.Add('--skip-git-repo-check')
            } else {
                $cliArgs.Add('exec'); $cliArgs.Add('--json'); $cliArgs.Add('--skip-git-repo-check')
                $cliArgs.Add('-C'); $cliArgs.Add($target)
            }
            if ($model) { $cliArgs.Add('-m'); $cliArgs.Add($model) }
            if ($effort) { $cliArgs.Add('-c'); $cliArgs.Add(('model_reasoning_effort="' + $effort + '"')) }
            foreach ($img in $images) { $cliArgs.Add('-i'); $cliArgs.Add($img) }
            $cliArgs.Add('-')
            $useStdin = $true
        } elseif ($agent -eq 'opencode') {
            $cliArgs.Add('run'); $cliArgs.Add('--format'); $cliArgs.Add('json'); $cliArgs.Add('--auto')
            if ($cid) { $cliArgs.Add('--session'); $cliArgs.Add($cid) }
            if ($model) {
                $modelSpec = if ($effort -and -not $model.Contains('#')) { $model + '#' + $effort } else { $model }
                $cliArgs.Add('--model'); $cliArgs.Add($modelSpec)
            }
            foreach ($img in $images) { $cliArgs.Add('--file'); $cliArgs.Add($img) }
            $cliArgs.Add('--'); $cliArgs.Add($prompt)
            $useStdin = $false
        } elseif ($agent -eq 'pi') {
            $cliArgs.Add('--mode'); $cliArgs.Add('json'); $cliArgs.Add('-p')
            if ($cid) { $cliArgs.Add('--session'); $cliArgs.Add($cid) }
            if ($model) { $cliArgs.Add('--model'); $cliArgs.Add($model) }
            if ($effort) { $cliArgs.Add('--thinking'); $cliArgs.Add($effort) }
            $cliArgs.Add('--')
            foreach ($img in $images) { $cliArgs.Add('@' + $img) }
            $cliArgs.Add($prompt)
            $useStdin = $false
        } else {
            Write-Done 2 $false
            exit 2
        }

        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.WorkingDirectory = $target
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true

        $escapedArgs = ($cliArgs | ForEach-Object { ConvertTo-Win32Arg $_ }) -join ' '
        if ($exe -match '\.(cmd|bat)$') {
            $psi.FileName = 'cmd.exe'
            $psi.Arguments = '/d /c call ' + (ConvertTo-Win32Arg $exe) + ' ' + $escapedArgs
        } elseif ($exe -match '\.ps1$') {
            $psi.FileName = 'powershell.exe'
            $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ' + (ConvertTo-Win32Arg $exe) + ' ' + $escapedArgs
        } else {
            $psi.FileName = $exe
            $psi.Arguments = $escapedArgs
        }

        $outStream = [System.IO.FileStream]::new($stdoutPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete, 1)
        $errStream = [System.IO.FileStream]::new($stderrPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete, 1)

        $proc = [System.Diagnostics.Process]::new()
        $proc.StartInfo = $psi
        $null = $proc.Start()

        $metaJson = (@{
            pid = $PID
            child_pid = $proc.Id
            started_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        } | ConvertTo-Json -Compress)
        Write-AtomicUtf8 $metaPath $metaJson

        if ($useStdin) {
            $promptBytes = $utf8NoBom.GetBytes($prompt)
            $proc.StandardInput.BaseStream.Write($promptBytes, 0, $promptBytes.Length)
            $proc.StandardInput.BaseStream.Flush()
        }
        $proc.StandardInput.Close()

        $outTask = $proc.StandardOutput.BaseStream.CopyToAsync($outStream, 4096)
        $errTask = $proc.StandardError.BaseStream.CopyToAsync($errStream, 4096)

        $proc.WaitForExit()
        try { $outTask.Wait(5000) | Out-Null } catch {}
        try { $errTask.Wait(5000) | Out-Null } catch {}
        $outStream.Flush()
        $errStream.Flush()
        $outStream.Close(); $outStream = $null
        $errStream.Close(); $errStream = $null
        Write-Done $proc.ExitCode $false
    } catch {
        try {
            $msgBytes = $utf8NoBom.GetBytes($_.Exception.Message + "`n")
            if ($errStream) {
                $errStream.Write($msgBytes, 0, $msgBytes.Length)
                $errStream.Flush()
                $errStream.Close(); $errStream = $null
            } else {
                [System.IO.File]::AppendAllText($stderrPath, $_.Exception.Message + "`n", $utf8NoBom)
            }
        } catch {}
        if ($outStream) { try { $outStream.Flush(); $outStream.Close() } catch {}; $outStream = $null }
        Write-Done 1 $false
    } finally {
        if ($outStream) { try { $outStream.Close() } catch {} }
        if ($errStream) { try { $errStream.Close() } catch {} }
    }
    """#

    /// Shared PowerShell tailer + liveness monitor for both `start` and `attach` commands.
    /// Streams complete `\n`-terminated chunks from `stdout.jsonl` at byte `$offset`,
    /// emits `__termia_remote_run_started__` once attached, and emits `__termia_remote_run_done__`
    /// once `done.json` appears or the detached worker process exits unexpectedly.
    private static func remoteTailScript() -> String {
        """
        $outRaw = [Console]::OpenStandardOutput()
        function Write-Out([byte[]]$b, [int]$n) {
            if ($n -gt 0) { try { $outRaw.Write($b, 0, $n); $outRaw.Flush() } catch [IO.IOException] { exit 0 } }
        }
        function Emit-Json([hashtable]$p) {
            $b = $u8.GetBytes(($p | ConvertTo-Json -Compress) + "`n"); Write-Out $b $b.Length
        }
        function Read-Err {
            try {
                if (-not (Test-Path -LiteralPath $errP)) { return '' }
                $s = [IO.FileStream]::new($errP, 3, 1, 7)
                try {
                    $l = $s.Length; $st = [Math]::Max([int64]0, $l - 16384); $null = $s.Seek($st, 0)
                    $b = New-Object byte[] ($l - $st); $r = $s.Read($b, 0, $b.Length)
                    return $u8.GetString($b, 0, $r).Trim()
                } finally { $s.Close() }
            } catch { return '' }
        }
        function Emit-Done([int]$rc, [string]$e = '', [bool]$m = $false) {
            Emit-Json @{ __termia_remote_run_done__ = $true; exit_code = $rc; stderr = $e; missing = $m }
        }
        $fs = $null; $pos = $offset; $pend = [IO.MemoryStream]::new(); $buf = New-Object byte[] 65536
        function Drain-Out([bool]$fin = $false) {
            if ($null -eq $script:fs -and (Test-Path -LiteralPath $outP)) {
                try { $script:fs = [IO.FileStream]::new($outP, 3, 1, 7) } catch {}
            }
            if ($null -ne $script:fs) {
                while ($true) {
                    $null = $script:fs.Seek($script:pos, 0)
                    $r = $script:fs.Read($buf, 0, $buf.Length)
                    if ($r -le 0) { break }
                    $script:pos += $r
                    $nl = [Array]::LastIndexOf($buf, [byte]10, $r - 1, $r)
                    if ($nl -lt 0) { $pend.Write($buf, 0, $r) }
                    else {
                        $n = $nl + 1
                        if ($pend.Length -eq 0) { Write-Out $buf $n }
                        else { $pend.Write($buf, 0, $n); $a = $pend.ToArray(); $pend.SetLength(0); Write-Out $a $a.Length }
                        if ($n -lt $r) { $pend.Write($buf, $n, $r - $n) }
                    }
                }
            }
            if ($fin -and $pend.Length -gt 0) { $pend.WriteByte(10); $a = $pend.ToArray(); $pend.SetLength(0); Write-Out $a $a.Length }
        }
        Emit-Json @{ __termia_remote_run_started__ = $true }
        $lastA = Get-Date; $t0 = Get-Date
        try {
            while ($true) {
                Drain-Out $false
                if (Test-Path -LiteralPath $doneP) {
                    Drain-Out $true; $rc = 0
                    try { $rc = [int](([IO.File]::ReadAllText($doneP, $u8) | ConvertFrom-Json).exit_code) } catch {}
                    Emit-Done $rc (Read-Err) $false; exit 0
                }
                $now = Get-Date
                if (($now - $lastA).TotalSeconds -ge 1) {
                    $lastA = $now
                    $pf = if (Test-Path -LiteralPath $metaP) { $metaP } elseif (Test-Path -LiteralPath $spawnP) { $spawnP } else { $null }
                    if ($pf) {
                        try {
                            $wp = [int](([IO.File]::ReadAllText($pf, $u8) | ConvertFrom-Json).pid)
                            if ($wp -gt 0 -and -not (Get-Process -Id $wp -EA SilentlyContinue)) {
                                Start-Sleep -Milliseconds 150
                                if (-not (Test-Path -LiteralPath $doneP)) {
                                    Drain-Out $true; $e = Read-Err; if (-not $e) { $e = 'Le processus distant s''est arrete de facon inattendue.' }
                                    Emit-Done 1 $e $false; exit 0
                                }
                            }
                        } catch {}
                    } elseif (($now - $t0).TotalSeconds -ge 15) {
                        Drain-Out $true; $e = Read-Err; if (-not $e) { $e = 'Le processus distant s''est arrete de facon inattendue.' }
                        Emit-Done 1 $e $false; exit 0
                    }
                }
                Start-Sleep -Milliseconds 50
            }
        } finally { if ($null -ne $script:fs) { try { $script:fs.Close() } catch {} } }
        """
    }

    /// Builds an idempotent detached runner & byte-offset tail command for Windows OpenSSH hosts.
    /// - When `attachOnly == true`, emits a lean tail-only script (no worker payload, no stdin).
    /// - When `attachOnly == false`, reads launch metadata + `worker.ps1` + prompt from stdin
    ///   (`remoteRunStdinData(for:remoteImagePaths:prompt:)`), spawns a detached `Win32_Process`,
    ///   and tails from `offset`. Both modes stay well below `WindowsRemoteShell.maxCommandLength`.
    public static func remoteRunCommand(
        for request: ChatableTurnRequest,
        remoteImagePaths: [String] = [],
        runID: String = UUID().uuidString.lowercased(),
        offset: Int64 = 0,
        attachOnly: Bool = false
    ) -> String {
        let safeRunID = runID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let runIDExpr = WindowsRemoteShell.literalExpression(safeRunID)
        let tailScript = remoteTailScript()

        if attachOnly {
            let attachScript = """
            $u8 = [Text.UTF8Encoding]::new($false)
            $runId = \(runIDExpr)
            $offset = [int64]\(max(0, offset))
            if ($runId -notmatch '^[a-z0-9-]+$') { [Console]::Error.WriteLine('Identifiant de session distante invalide.'); exit 2 }
            $runDir = Join-Path (Join-Path $HOME '.local\\state\\termish\\chatable-runs') $runId
            $metaP = Join-Path $runDir 'meta.json'; $spawnP = Join-Path $runDir 'spawn.json'
            $doneP = Join-Path $runDir 'done.json'; $outP = Join-Path $runDir 'stdout.jsonl'; $errP = Join-Path $runDir 'stderr.log'
            if (-not (Test-Path -LiteralPath $runDir -PathType Container)) {
                $b = $u8.GetBytes((@{ __termia_remote_run_done__ = $true; exit_code = 1; stderr = 'La session distante n''existe plus sur cette machine.'; missing = $true } | ConvertTo-Json -Compress) + "`n")
                $o = [Console]::OpenStandardOutput(); $o.Write($b, 0, $b.Length); $o.Flush(); exit 0
            }
            \(tailScript)
            """
            return WindowsRemoteShell.encodedCommand(attachScript, nonInteractive: true, noExit: false)
        }

        let prefixLen = workerStdinPrefix.utf8.count
        let startScript = """
        \(WindowsRemoteShell.resolvePathHelper)
        \(WindowsRemoteShell.resolveAgentHelper)
        $u8 = [Text.UTF8Encoding]::new($false)
        $runId = \(runIDExpr)
        $offset = [int64]\(max(0, offset))
        if ($runId -notmatch '^[a-z0-9-]+$') { [Console]::Error.WriteLine('Identifiant de session distante invalide.'); exit 2 }
        $runsRoot = Join-Path $HOME '.local\\state\\termish\\chatable-runs'
        New-Item -ItemType Directory -Path $runsRoot -Force -EA Stop | Out-Null
        $runDir = Join-Path $runsRoot $runId
        $metaP = Join-Path $runDir 'meta.json'; $spawnP = Join-Path $runDir 'spawn.json'
        $doneP = Join-Path $runDir 'done.json'; $outP = Join-Path $runDir 'stdout.jsonl'; $errP = Join-Path $runDir 'stderr.log'
        $tailP = Join-Path $runDir 'tail.ps1'
        New-Item -ItemType Directory -Path $runDir -Force -EA Stop | Out-Null
        $created = $false
        try { $lf = [IO.File]::Open((Join-Path $runDir 'started.lock'), 1, 2); $lf.Close(); $created = $true } catch [IO.IOException] { $created = $false }
        if ($created) {
            $rd = [IO.StreamReader]::new([Console]::OpenStandardInput(), $u8)
            $fl = $rd.ReadLine()
            if ($null -eq $fl -or -not $fl.StartsWith('\(workerStdinPrefix)')) {
                Remove-Item -LiteralPath $runDir -Recurse -Force -EA SilentlyContinue
                [Console]::Error.WriteLine('Payload de demarrage distant manquant sur stdin.'); exit 2
            }
            $init = $fl.Substring(\(prefixLen)) | ConvertFrom-Json
            $prompt = $rd.ReadToEnd()
            $agent = [string]$init.agent
            $target = Resolve-TermiaPath ([string]$init.directory)
            if (-not (Test-Path -LiteralPath $target -PathType Container)) {
                Remove-Item -LiteralPath $runDir -Recurse -Force -EA SilentlyContinue
                [Console]::Error.WriteLine('Dossier introuvable : ' + $target); exit 1
            }
            $targetFull = (Get-Item -LiteralPath $target -Force -EA Stop).FullName
            $exe = Resolve-TermiaAgent $agent
            if (-not $exe) {
                Remove-Item -LiteralPath $runDir -Recurse -Force -EA SilentlyContinue
                [Console]::Error.WriteLine('La commande `' + $agent + '` est introuvable sur cette machine.'); exit 127
            }
            $imgs = @(); if ($init.images) { $imgs = @($init.images | ForEach-Object { [string]$_ } | Where-Object { $_ }) }
            $addD = @($imgs | ForEach-Object { Split-Path -Parent $_ } | Where-Object { $_ } | Sort-Object -Unique)
            [IO.File]::WriteAllText((Join-Path $runDir 'prompt.txt'), $prompt, $u8)
            if (-not (Test-Path -LiteralPath $outP)) { [IO.File]::WriteAllBytes($outP, [byte[]]@()) }
            if (-not (Test-Path -LiteralPath $errP)) { [IO.File]::WriteAllBytes($errP, [byte[]]@()) }
            $cfgJ = (@{ agent = $agent; exe = $exe; target = $targetFull; cid = [string]$init.cid; images = @($imgs); add_dirs = @($addD); model = [string]$init.model; effort = [string]$init.effort; path_env = $env:PATH } | ConvertTo-Json -Compress -Depth 4)
            [IO.File]::WriteAllText((Join-Path $runDir 'config.json'), $cfgJ, $u8)
            $wPath = Join-Path $runDir 'worker.ps1'
            [IO.File]::WriteAllText($wPath, $u8.GetString([Convert]::FromBase64String([string]$init.worker_b64)), $u8)
            [IO.File]::WriteAllText($tailP, $u8.GetString([Convert]::FromBase64String([string]$init.tail_b64)), $u8)
            $cl = 'powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $wPath + '" "' + $runDir + '"'
            $spid = 0
            try { $wr = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cl } -EA Stop; if ($wr.ReturnValue -eq 0) { $spid = [int]$wr.ProcessId } } catch {}
            if ($spid -le 0) { $sp = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-NonInteractive','-WindowStyle','Hidden','-ExecutionPolicy','Bypass','-File',$wPath,$runDir) -WindowStyle Hidden -PassThru; if ($sp) { $spid = [int]$sp.Id } }
            if ($spid -gt 0) { try { [IO.File]::WriteAllText($spawnP, (@{ pid = $spid; started_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() } | ConvertTo-Json -Compress), $u8) } catch {} }
            $dl = (Get-Date).AddSeconds(8)
            while ((Get-Date) -lt $dl -and -not (Test-Path -LiteralPath $metaP) -and -not (Test-Path -LiteralPath $doneP)) { Start-Sleep -Milliseconds 30 }
        }
        $wdl = (Get-Date).AddSeconds(8)
        while (-not (Test-Path -LiteralPath $tailP) -and (Get-Date) -lt $wdl) { Start-Sleep -Milliseconds 30 }
        if (Test-Path -LiteralPath $tailP) {
            . ([ScriptBlock]::Create([IO.File]::ReadAllText($tailP, $u8)))
        } else {
            [Console]::Error.WriteLine('Script de suivi distant introuvable.'); exit 1
        }
        """
        return WindowsRemoteShell.encodedCommand(startScript, nonInteractive: true, noExit: false)
    }

    /// Cancels a detached Windows remote run by killing its process tree and writing `done.json`.
    public static func remoteCancelCommand(runID: String) -> String {
        let runIDExpr = WindowsRemoteShell.literalExpression(runID)
        let script = """
        $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        $runId = \(runIDExpr)
        if ($runId -notmatch '^[a-z0-9-]+$') { exit 0 }
        $runDir = Join-Path (Join-Path $HOME '.local\\state\\termish\\chatable-runs') $runId
        $metaPath = Join-Path $runDir 'meta.json'
        $spawnPath = Join-Path $runDir 'spawn.json'
        $donePath = Join-Path $runDir 'done.json'
        $pidFile = if (Test-Path -LiteralPath $metaPath) { $metaPath } elseif (Test-Path -LiteralPath $spawnPath) { $spawnPath } else { $null }
        if (-not $pidFile) { exit 0 }
        try {
            $meta = [System.IO.File]::ReadAllText($pidFile, $utf8NoBom) | ConvertFrom-Json
            foreach ($p in @($meta.child_pid, $meta.pid)) {
                if ($p -and ([int]$p) -gt 0) {
                    & taskkill.exe /PID ([int]$p) /T /F 2>$null | Out-Null
                }
            }
        } catch {}
        if (-not (Test-Path -LiteralPath $donePath)) {
            try {
                $tmp = $donePath + '.tmp'
                $json = (@{ exit_code = 143; cancelled = $true; finished_at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() } | ConvertTo-Json -Compress)
                [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
                [System.IO.File]::Move($tmp, $donePath)
            } catch {}
        }
        """
        return WindowsRemoteShell.encodedCommand(script, nonInteractive: true, noExit: false)
    }

    /// Uploads a binary attachment from stdin to `$HOME\.local\state\termish\chatable-attachments\<filename>`.
    public static func uploadImageCommand(filename: String) -> String {
        let nameExpr = WindowsRemoteShell.literalExpression(filename)
        let script = """
        $root = Join-Path $HOME '.local\\state\\termish\\chatable-attachments'
        New-Item -ItemType Directory -Path $root -Force -ErrorAction Stop | Out-Null
        $dest = Join-Path $root (\(nameExpr))
        $inStream = [Console]::OpenStandardInput()
        $outStream = [System.IO.File]::Open($dest, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
        try {
            $inStream.CopyTo($outStream)
        } finally {
            $outStream.Close()
        }
        [Console]::Out.WriteLine($dest)
        """
        return WindowsRemoteShell.encodedCommand(script, nonInteractive: true, noExit: false)
    }

    /// Resolves `requestedPath` strictly inside `rootDirectory` on Windows, returning JSON
    /// `{"directory": "<canonical>", "relative_path": "<rel>"}` or `{"error": "...", "path": "..."}`.
    public static func resolveRemoteScopeCommand(requestedPath: String?, rootDirectory: String) -> String {
        let rootExpr = WindowsRemoteShell.literalExpression(rootDirectory)
        let reqExpr = WindowsRemoteShell.literalExpression((requestedPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        let script = """
        \(WindowsRemoteShell.resolvePathHelper)
        function Normalize-WinDir([string]$p) {
            $full = [System.IO.Path]::GetFullPath($p)
            while ($full.Length -gt 3 -and $full.EndsWith('\\')) {
                $full = $full.Substring(0, $full.Length - 1)
            }
            return $full
        }
        $rootRaw = \(rootExpr)
        $req = \(reqExpr)
        $rootExpanded = Resolve-TermiaPath $rootRaw
        if (-not (Test-Path -LiteralPath $rootExpanded -PathType Container)) {
            [Console]::Out.WriteLine((@{ error = 'root_not_found'; path = $rootRaw } | ConvertTo-Json -Compress))
            exit 0
        }
        $root = Normalize-WinDir (Get-Item -LiteralPath $rootExpanded -Force -ErrorAction Stop).FullName
        if (-not $req -or $req -eq '.') {
            $candidate = $root
        } elseif ($req.StartsWith('~') -or $req.StartsWith('%') -or [System.IO.Path]::IsPathRooted($req)) {
            $candidate = Resolve-TermiaPath $req
        } else {
            $candidate = Join-Path $root ($req -replace '/', '\\')
        }
        try {
            $target = Normalize-WinDir $candidate
        } catch {
            [Console]::Out.WriteLine((@{ error = 'target_not_found'; path = $(if ($req) { $req } else { '.' }) } | ConvertTo-Json -Compress))
            exit 0
        }
        $rootLower = $root.ToLowerInvariant()
        $targetLower = $target.ToLowerInvariant()
        $rootPrefix = if ($rootLower.EndsWith('\\')) { $rootLower } else { $rootLower + '\\' }
        if ($targetLower -ne $rootLower -and -not $targetLower.StartsWith($rootPrefix)) {
            [Console]::Out.WriteLine((@{ error = 'outside_root'; path = $(if ($req) { $req } else { $target }) } | ConvertTo-Json -Compress))
            exit 0
        }
        if (-not (Test-Path -LiteralPath $target -PathType Container)) {
            [Console]::Out.WriteLine((@{ error = 'target_not_found'; path = $(if ($req) { $req } else { '.' }) } | ConvertTo-Json -Compress))
            exit 0
        }
        $targetReal = Normalize-WinDir (Get-Item -LiteralPath $target -Force -ErrorAction Stop).FullName
        if ($targetReal.ToLowerInvariant() -eq $rootLower) {
            $rel = '.'
        } else {
            $rel = $targetReal.Substring($rootPrefix.Length) -replace '\\\\', '/'
        }
        [Console]::Out.WriteLine((@{ directory = $targetReal; relative_path = $rel } | ConvertTo-Json -Compress))
        """
        return WindowsRemoteShell.encodedCommand(script, nonInteractive: true, noExit: false)
    }

    /// Discovers immediate project folders under `rootDirectory` on Windows, matching `[CTOProjectEntry]`.
    public static func discoverRemoteProjectsCommand(rootDirectory: String, maxEntries: Int = 40) -> String {
        let rootExpr = WindowsRemoteShell.literalExpression(rootDirectory)
        let script = """
        \(WindowsRemoteShell.resolvePathHelper)
        $rootExpanded = Resolve-TermiaPath (\(rootExpr))
        $limit = \(max(1, maxEntries))
        $ignored = @('.git','.svn','.hg','node_modules','.build','dist','build','DerivedData','__pycache__','.venv','venv','.next','.nuxt','.turbo')
        $entries = @()
        if (Test-Path -LiteralPath $rootExpanded -PathType Container) {
            $hasGit = [bool](Get-Command git -ErrorAction SilentlyContinue)
            foreach ($dir in (Get-ChildItem -LiteralPath $rootExpanded -Directory -ErrorAction SilentlyContinue | Sort-Object { $_.Name.ToLowerInvariant() })) {
                if ($entries.Count -ge $limit) { break }
                if ($dir.Name.StartsWith('.') -or ($ignored -contains $dir.Name)) { continue }
                $isGit = Test-Path -LiteralPath (Join-Path $dir.FullName '.git')
                $branch = $null
                if ($isGit -and $hasGit) {
                    try {
                        $b = (& git -C $dir.FullName rev-parse --abbrev-ref HEAD 2>$null | Out-String).Trim()
                        if ($LASTEXITCODE -eq 0 -and $b) { $branch = $b }
                    } catch {}
                }
                $entries += @{ name = $dir.Name; relativePath = $dir.Name; isGitRepo = $isGit; gitBranch = $branch }
            }
        }
        if ($entries.Count -eq 0) {
            [Console]::Out.WriteLine('[]')
        } else {
            [Console]::Out.WriteLine((ConvertTo-Json -InputObject @($entries) -Compress -Depth 4))
        }
        """
        return WindowsRemoteShell.encodedCommand(script, nonInteractive: true, noExit: false)
    }

    /// Loads `CTO.md` or `AGENTS.md` from a Windows CTO root directory.
    public static func loadOrchestrationGuideCommand(rootDirectory: String, maxChars: Int = 3000) -> String {
        let rootExpr = WindowsRemoteShell.literalExpression(rootDirectory)
        let script = """
        \(WindowsRemoteShell.resolvePathHelper)
        $rootExpanded = Resolve-TermiaPath (\(rootExpr))
        $limit = \(max(1, maxChars))
        foreach ($name in @('CTO.md', 'AGENTS.md')) {
            $path = Join-Path $rootExpanded $name
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                try {
                    $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8).Trim()
                    if ($text) {
                        if ($text.Length -gt $limit) {
                            $text = $text.Substring(0, $limit) + "`n... [tronque]"
                        }
                        [Console]::Out.WriteLine((@{ filename = $name; content = $text } | ConvertTo-Json -Compress))
                        exit 0
                    }
                } catch {}
            }
        }
        [Console]::Out.WriteLine('{}')
        """
        return WindowsRemoteShell.encodedCommand(script, nonInteractive: true, noExit: false)
    }

    /// Creates an isolated CTO Git worktree on Windows.
    public static func createRemoteWorktreeCommand(
        targetDirectory: String,
        tabID: UUID,
        workerID: UUID,
        branch: String
    ) -> String {
        let targetExpr = WindowsRemoteShell.literalExpression(targetDirectory)
        let branchExpr = WindowsRemoteShell.literalExpression(branch)
        let tabStr = tabID.uuidString.lowercased()
        let workerStr = workerID.uuidString.lowercased()
        let script = """
        \(WindowsRemoteShell.resolvePathHelper)
        try {
            if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
                throw 'Git est introuvable sur cette machine Windows.'
            }
            $target = Resolve-TermiaPath (\(targetExpr))
            $branch = \(branchExpr)
            function Invoke-CtoGit([string]$cwd, [string[]]$gargs) {
                $out = & git -C $cwd @gargs 2>&1
                if ($LASTEXITCODE -ne 0) {
                    $msg = ($out | Out-String).Trim()
                    if (-not $msg) { $msg = 'git error' }
                    throw $msg
                }
                return (($out | Out-String) -replace "`r`n$", '' -replace "`n$", '')
            }
            $repo = Invoke-CtoGit $target @('rev-parse', '--show-toplevel')
            $commit = Invoke-CtoGit $repo @('rev-parse', '--verify', 'HEAD')
            $prefix = Invoke-CtoGit $target @('rev-parse', '--show-prefix')
            $dirty = -not [string]::IsNullOrWhiteSpace((Invoke-CtoGit $repo @('status', '--porcelain')))
            $repoFull = [System.IO.Path]::GetFullPath($repo)
            $root = Join-Path (Join-Path (Join-Path $HOME '.local\\share\\termish\\cto-worktrees') '\(tabStr)') '\(workerStr)'
            New-Item -ItemType Directory -Path $root -Force -ErrorAction Stop | Out-Null
            $dest = Join-Path $root (Split-Path -Leaf $repoFull)
            $null = Invoke-CtoGit $repoFull @('worktree', 'add', '-b', $branch, '--', $dest, $commit)
            $eff = $dest
            if ($prefix) {
                $rel = $prefix.TrimEnd('/').Replace('/', '\\')
                if ($rel) { $eff = Join-Path $dest $rel }
            }
            [Console]::Out.WriteLine((@{ path = $eff; branch = $branch; source_has_changes = $dirty } | ConvertTo-Json -Compress))
        } catch {
            [Console]::Out.WriteLine((@{ error = $_.Exception.Message } | ConvertTo-Json -Compress))
        }
        """
        return WindowsRemoteShell.encodedCommand(script, nonInteractive: true, noExit: false)
    }

    /// Probes which CLI agents are installed and signed in on a Windows SSH host,
    /// returning the same JSON structure `{agent: [exitCode, output] | null}` as POSIX.
    public static func agentAvailabilityCommand(statusCommands: [String: [String]]) -> String {
        let jsonData = (try? JSONSerialization.data(withJSONObject: statusCommands)) ?? Data("{}".utf8)
        let commandsExpr = WindowsRemoteShell.literalExpression(String(decoding: jsonData, as: UTF8.self))
        let script = """
        \(WindowsRemoteShell.resolveAgentHelper)
        $env:AGY_CLI_DISABLE_AUTO_UPDATE = 'true'
        if (-not $env:AGY_CLI_FORCE_FILE_TOKEN_STORAGE) { $env:AGY_CLI_FORCE_FILE_TOKEN_STORAGE = '1' }
        $cmds = (\(commandsExpr)) | ConvertFrom-Json
        $out = @{}
        foreach ($prop in $cmds.PSObject.Properties) {
            $agent = $prop.Name
            $argList = @($prop.Value | ForEach-Object { [string]$_ })
            $exe = Resolve-TermiaAgent $agent
            if (-not $exe) {
                $out[$agent] = $null
                continue
            }
            try {
                $res = (& $exe @argList 2>&1 | Out-String)
                $rc = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
                if ($res.Length -gt 4000) { $res = $res.Substring(0, 4000) }
                $out[$agent] = @($rc, $res)
            } catch {
                $out[$agent] = @(0, '')
            }
        }
        [Console]::Out.WriteLine(($out | ConvertTo-Json -Compress -Depth 4))
        """
        return WindowsRemoteShell.encodedCommand(script, nonInteractive: true, noExit: false)
    }

    /// Reads agent configuration and model catalogs (`agy`, `claude`, `codex`) on Windows,
    /// returning the same JSON shape as `ChatableAgentConfigResolver.loadRemote`.
    public static func agentConfigCommand(for agent: SessionAgent) -> String {
        let agentExpr = WindowsRemoteShell.literalExpression(agent.rawValue)
        let script = """
        \(WindowsRemoteShell.resolveAgentHelper)
        $agent = \(agentExpr)
        $out = @{ model = $null; effort = $null; models_raw = '' }
        if ($agent -eq 'agy') {
            $path = Join-Path $HOME '.gemini\\antigravity-cli\\settings.json'
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                try {
                    $data = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                    if ($data.model) { $out['model'] = [string]$data.model }
                    if ($data.effort) { $out['effort'] = [string]$data.effort }
                } catch {}
            }
            $exe = Resolve-TermiaAgent 'agy'
            if ($exe) {
                try {
                    $env:AGY_CLI_DISABLE_AUTO_UPDATE = 'true'
                    if (-not $env:AGY_CLI_FORCE_FILE_TOKEN_STORAGE) { $env:AGY_CLI_FORCE_FILE_TOKEN_STORAGE = '1' }
                    $rawModels = (& $exe models 2>$null | Out-String)
                    if ($LASTEXITCODE -eq 0 -and $rawModels) { $out['models_raw'] = $rawModels }
                } catch {}
            }
        } elseif ($agent -eq 'claude') {
            $path = Join-Path $HOME '.claude\\settings.json'
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                try {
                    $data = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                    if ($data.model) { $out['model'] = [string]$data.model }
                    if ($data.effortLevel) { $out['effort'] = [string]$data.effortLevel }
                    elseif ($data.reasoningEffort) { $out['effort'] = [string]$data.reasoningEffort }
                } catch {}
            }
            $catalog = Get-ChildItem -Path (Join-Path $HOME '.claude\\cache\\model-catalog') -Filter '*-cc.json' -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending | Select-Object -First 1
            if ($catalog) {
                try { $out['claude_catalog'] = [System.IO.File]::ReadAllText($catalog.FullName, [System.Text.Encoding]::UTF8) } catch {}
            }
        } elseif ($agent -eq 'codex') {
            $path = Join-Path $HOME '.codex\\config.toml'
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                try { $out['codex_toml'] = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) } catch {}
            }
            $cachePath = Join-Path $HOME '.codex\\models_cache.json'
            if (Test-Path -LiteralPath $cachePath -PathType Leaf) {
                try {
                    $cache = [System.IO.File]::ReadAllText($cachePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                    if ($cache.models) {
                        $out['codex_models'] = @($cache.models | ForEach-Object {
                            @{
                                slug = $_.slug
                                display_name = $_.display_name
                                visibility = $_.visibility
                                supported_reasoning_levels = $_.supported_reasoning_levels
                            }
                        })
                    }
                } catch {}
            }
        } elseif ($agent -eq 'opencode') {
            foreach ($rel in @('.config\\opencode\\opencode.jsonc', '.config\\opencode\\opencode.json')) {
                $path = Join-Path $HOME $rel
                if (Test-Path -LiteralPath $path -PathType Leaf) {
                    try { $out['opencode_config'] = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) } catch {}
                    break
                }
            }
            $exe = Resolve-TermiaAgent 'opencode'
            if ($exe) {
                try {
                    $rawModels = (& $exe models 2>$null | Out-String)
                    if ($LASTEXITCODE -eq 0 -and $rawModels) { $out['models_raw'] = $rawModels }
                } catch {}
            }
        } elseif ($agent -eq 'pi') {
            $path = Join-Path $HOME '.pi\\agent\\settings.json'
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                try { $out['pi_settings'] = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) } catch {}
            }
            $exe = Resolve-TermiaAgent 'pi'
            if ($exe) {
                try {
                    $rawModels = (& $exe --list-models --offline 2>$null | Out-String)
                    if ($LASTEXITCODE -eq 0 -and $rawModels) { $out['models_raw'] = $rawModels }
                } catch {}
            }
        }
        [Console]::Out.WriteLine(($out | ConvertTo-Json -Compress -Depth 6))
        """
        return WindowsRemoteShell.encodedCommand(script, nonInteractive: true, noExit: false)
    }

    /// Reads actual used models for remote Windows worker conversations.
    /// Uses `python3`/`python` with the shared reader when available (covers sqlite for `codex` & `agy`),
    /// and falls back to pure PowerShell JSONL reading for `claude` if Python is not installed.
    public static func workerModelReaderCommand(pythonScript: String, arguments: [String]) -> String {
        let pyExpr = WindowsRemoteShell.literalExpression(pythonScript)
        let argsJSON = (try? String(data: JSONSerialization.data(withJSONObject: arguments), encoding: .utf8)) ?? "[]"
        let argsExpr = WindowsRemoteShell.literalExpression(argsJSON)
        let script = """
        $keys = @((\(argsExpr)) | ConvertFrom-Json)
        $py = (Get-Command python3 -ErrorAction SilentlyContinue).Source
        if (-not $py) { $py = (Get-Command python -ErrorAction SilentlyContinue).Source }
        if ($py) {
            try {
                $pyCode = \(pyExpr)
                $res = & $py -c $pyCode @keys 2>$null
                if ($LASTEXITCODE -eq 0 -and $res) {
                    [Console]::Out.WriteLine(($res | Out-String).Trim())
                    exit 0
                }
            } catch {}
        }
        $out = @{}
        foreach ($key in $keys) {
            $parts = $key.Split(':', 2)
            if ($parts.Length -ne 2 -or $parts[0] -ne 'claude') { continue }
            $cid = $parts[1]
            $pattern = Join-Path $HOME ('.claude\\projects\\*\\' + $cid + '.jsonl')
            foreach ($file in (Get-Item -Path $pattern -ErrorAction SilentlyContinue)) {
                try {
                    $lines = [System.IO.File]::ReadAllLines($file.FullName, [System.Text.Encoding]::UTF8)
                    for ($i = $lines.Length - 1; $i -ge 0; $i--) {
                        if ($lines[$i] -notmatch '"assistant"') { continue }
                        try {
                            $entry = $lines[$i] | ConvertFrom-Json
                            $m = $entry.message.model
                            if ($entry.type -eq 'assistant' -and -not $entry.isSidechain -and $m -and $m -ne '<synthetic>') {
                                $out[$key] = @{ model = [string]$m; effort = $entry.effort }
                                break
                            }
                        } catch {}
                    }
                } catch {}
            }
        }
        [Console]::Out.WriteLine(($out | ConvertTo-Json -Compress -Depth 4))
        """
        return WindowsRemoteShell.encodedCommand(script, nonInteractive: true, noExit: false)
    }

    /// Scans files under a Windows directory for `@` file mentions in Chatable.
    public static func scanFilesCommand(directory: String, maxFiles: Int = 1200) -> String {
        let dirExpr = WindowsRemoteShell.literalExpression(directory)
        let script = """
        \(WindowsRemoteShell.resolvePathHelper)
        $root = Resolve-TermiaPath (\(dirExpr))
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { exit 0 }
        $rootFull = (Get-Item -LiteralPath $root -Force -ErrorAction Stop).FullName.TrimEnd('\\')
        $limit = \(max(1, maxFiles))
        $skip = @('.git','.build','node_modules','dist','build','__pycache__','.venv','.next','target')
        $out = [System.Collections.Generic.List[string]]::new()
        function Walk-Dir([string]$cur, [int]$depth) {
            if ($out.Count -ge $limit) { return }
            foreach ($f in (Get-ChildItem -LiteralPath $cur -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
                if ($skip -contains $f.Name) { continue }
                $rel = $f.FullName.Substring($rootFull.Length + 1) -replace '\\\\', '/'
                $out.Add($rel)
                if ($out.Count -ge $limit) { return }
            }
            if ($depth -ge 5) { return }
            foreach ($d in (Get-ChildItem -LiteralPath $cur -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
                if (($skip -contains $d.Name) -or ($d.Name.StartsWith('.') -and $d.Name -ne '.github')) { continue }
                Walk-Dir $d.FullName ($depth + 1)
                if ($out.Count -ge $limit) { return }
            }
        }
        Walk-Dir $rootFull 0
        foreach ($line in $out) { [Console]::Out.WriteLine($line) }
        """
        return WindowsRemoteShell.encodedCommand(script, nonInteractive: true, noExit: false)
    }
}
