$global:MimpliOriginalPrompt = $function:prompt
$global:MimpliPreviousDirectory = $null

function global:prompt {
    $code = $global:LASTEXITCODE
    $location = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.Path
    if ($location -ne $global:MimpliPreviousDirectory) {
        $global:MimpliPreviousDirectory = $location
        try {
            $uri = [Uri]::new($location, [UriKind]::Absolute)
            [Console]::Write([char]27 + "]7;$($uri.AbsoluteUri)" + [char]7)
        } catch {}
    }
    $global:LASTEXITCODE = $code
    if ($global:MimpliOriginalPrompt) { & $global:MimpliOriginalPrompt }
    else { "PS $location> " }
}

function global:_mimpli-invoke-control {
    if (-not $env:MIMPLI_CONTROL_EXE) {
        Write-Error 'Termiable control executable is not configured in this shell.'
        return
    }
    $hasExplicitTarget = ($args -contains '--dev') -or ($args -contains '--prod') -or ($args -contains '--config')
    $prefixArgs = @()
    if (-not $hasExplicitTarget -and $env:MIMPLI_CONTROL_CONFIG) {
        $prefixArgs = @('--config', $env:MIMPLI_CONTROL_CONFIG)
    }
    if ($env:MIMPLI_CONTROL_EXE.EndsWith('.dll', [System.StringComparison]::OrdinalIgnoreCase)) {
        & dotnet $env:MIMPLI_CONTROL_EXE @prefixArgs @args
    } else {
        & $env:MIMPLI_CONTROL_EXE @prefixArgs @args
    }
}

function global:mimpli {
    _mimpli-invoke-control @args
}

function global:cta {
    if ($args.Count -gt 0 -and ($args[0] -eq '-h' -or $args[0] -eq '--help')) {
        Write-Output 'Usage: cta [--split|-s] [--tab|-t] [--cto] [agy|claude|codex|opencode|pi] [prompt...]'
        Write-Output ''
        Write-Output 'Open a Chatable or CTO tab in Termiable for the current directory.'
        Write-Output '  --split, -s       Split the Chatable tab beside the current terminal'
        Write-Output '  --tab, -t         Open Chatable as a tab in the current dock group'
        Write-Output '  --cto             Open the CTO orchestrator view'
        Write-Output '  agy|claude|codex|opencode|pi  Select the initial agent (default: AGY)'
        return
    }

    $split = $false
    $ctoMode = $false
    $agent = $null
    $index = 0
    while ($index -lt $args.Count) {
        $token = [string]$args[$index]
        if ($token -eq '--split' -or $token -eq '-s') {
            $split = $true
            $index++
        } elseif ($token -eq '--tab' -or $token -eq '-t') {
            $split = $false
            $index++
        } elseif ($token -eq '--cto') {
            $ctoMode = $true
            $index++
        } elseif ($token -eq '--') {
            $index++
            break
        } elseif (-not $agent -and (@('agy', 'claude', 'codex', 'opencode', 'pi') -contains $token)) {
            $agent = $token
            $index++
        } else {
            break
        }
    }

    $promptParts = @()
    while ($index -lt $args.Count) {
        $promptParts += [string]$args[$index]
        $index++
    }
    $promptText = ($promptParts -join ' ').Trim()
    $cwd = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.Path

    if ($env:MIMPLI_CONTROL_CONFIG -and (Test-Path -LiteralPath $env:MIMPLI_CONTROL_CONFIG) -and
        $env:MIMPLI_CONTROL_EXE -and (Test-Path -LiteralPath $env:MIMPLI_CONTROL_EXE)) {
        $controlPayload = [ordered]@{ directory = $cwd }
        if ($ctoMode) { $controlPayload['mode'] = 'cto' }
        $parsedPane = [Guid]::Empty
        if ($env:MIMPLI_PANE_ID -and [Guid]::TryParse($env:MIMPLI_PANE_ID, [ref]$parsedPane)) {
            $controlPayload['pane_id'] = $parsedPane.ToString('D')
        }
        if ($agent) { $controlPayload['agent'] = $agent }
        if ($promptText) { $controlPayload['prompt'] = $promptText }
        if ($split) { $controlPayload['split'] = $true }
        $json = ConvertTo-Json -InputObject $controlPayload -Compress
        $output = if ($env:MIMPLI_CONTROL_EXE.EndsWith('.dll', [System.StringComparison]::OrdinalIgnoreCase)) {
            & dotnet $env:MIMPLI_CONTROL_EXE --config $env:MIMPLI_CONTROL_CONFIG call chatable_open $json 2>&1
        } else {
            & $env:MIMPLI_CONTROL_EXE --config $env:MIMPLI_CONTROL_CONFIG call chatable_open $json 2>&1
        }
        if ($LASTEXITCODE -eq 0) { return }
    }

    $oscPayload = [ordered]@{ cwd = $cwd; directory = $cwd }
    if ($agent) { $oscPayload['agent'] = $agent }
    if ($promptText) { $oscPayload['prompt'] = $promptText }
    if ($split) { $oscPayload['split'] = $true }
    $oscJson = ConvertTo-Json -InputObject $oscPayload -Compress
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($oscJson))
    [Console]::Write([char]27 + "]7503;$encoded" + [char]7)
}

function global:_mimpli-clear-agent([string]$appName) {
    if (-not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected) {
        [Console]::Write([char]27 + "]7501;state=clear:app=$appName" + [char]7)
        if ($appName -eq 'claude') {
            [Console]::Write([char]27 + ']7501;state=clear:app=claude-code' + [char]7)
        }
        [Console]::Write([char]27 + ']0;Termiable' + [char]7)
    }
}

function global:mimpli-codex {
    $target = Get-Command codex -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $target) { Write-Error 'Codex is not on PATH.'; return }
    $options = @('-c', 'tui.terminal_title=["app-name","session-id"]')
    if ($env:MIMPLI_BROWSER_TOKEN -and $env:MIMPLI_CONTROL_EXE) {
        $exeJson = ConvertTo-Json -InputObject $env:MIMPLI_CONTROL_EXE -Compress
        $mcpArgs = if ($env:MIMPLI_CONTROL_CONFIG) { @('--config', $env:MIMPLI_CONTROL_CONFIG, 'browser-mcp') } else { @('browser-mcp') }
        $argsJson = ConvertTo-Json -InputObject $mcpArgs -Compress
        $options += @(
            '-c', "mcp_servers.mimpli_browser.command=$exeJson",
            '-c', "mcp_servers.mimpli_browser.args=$argsJson",
            '-c', 'mcp_servers.mimpli_browser.enabled=true'
        )
        $codexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
        $codexCfg = Join-Path $codexHome 'config.toml'
        if (Test-Path -LiteralPath $codexCfg) {
            try {
                $toml = Get-Content -LiteralPath $codexCfg -Raw -ErrorAction Stop
                foreach ($conflict in @('devtools', 'chrome-devtools', 'playwright')) {
                    if ($toml.Contains("[mcp_servers.$conflict]") -or $toml.Contains("[mcp_servers.`"$conflict`"]")) {
                        $options += @('-c', "mcp_servers.`"$conflict`".enabled=false")
                    }
                }
            } catch {}
        }
    }
    try { & $target.Source @options @args }
    finally { _mimpli-clear-agent 'codex' }
}

function global:mimpli-claude {
    $target = Get-Command claude -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $target) { Write-Error 'Claude Code is not on PATH.'; return }
    $options = @()
    $skipMcp = ($args -contains '--help') -or ($args -contains '-h') -or ($args -contains '--version') -or ($args -contains '-v')
    if (-not $skipMcp -and $env:MIMPLI_BROWSER_TOKEN -and $env:MIMPLI_CONTROL_EXE) {
        $mcpArgs = if ($env:MIMPLI_CONTROL_CONFIG) { @('--config', $env:MIMPLI_CONTROL_CONFIG, 'browser-mcp') } else { @('browser-mcp') }
        $config = @{
            mcpServers = @{
                mimpli_browser = @{
                    type = 'stdio'
                    command = $env:MIMPLI_CONTROL_EXE
                    args = $mcpArgs
                }
            }
        }
        $options += @('--no-chrome', '--mcp-config', (ConvertTo-Json -InputObject $config -Depth 8 -Compress))
    }
    try { & $target.Source @options @args }
    finally { _mimpli-clear-agent 'claude' }
}

function global:mimpli-agy {
    $target = Get-Command agy -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $target) { Write-Error 'AGY is not on PATH.'; return }
    $options = @()
    if ($env:MIMPLI_AGY_BROWSER_DIR -and (Test-Path -LiteralPath $env:MIMPLI_AGY_BROWSER_DIR -PathType Container)) {
        $nonChat = @('acp','agent','agents','auth','changelog','conversations','help','install','login','logout','mcp','mic-serve','models','plugin','plugins','remote-control','update','usage','version')
        $first = if ($args.Count -gt 0) { [string]$args[0] } else { '' }
        $skip = ($nonChat -contains $first) -or
                ($args -contains '--help') -or ($args -contains '-h') -or
                ($args -contains '--version') -or ($args -contains '-v') -or ($args -contains '-V') -or
                ($args -contains '--mcp-config') -or
                ($null -ne ($args | Where-Object { ([string]$_).StartsWith('--mcp-config=') } | Select-Object -First 1))
        if (-not $skip) {
            $options += @('--add-dir', $env:MIMPLI_AGY_BROWSER_DIR)
        }
    }
    try { & $target.Source @options @args }
    finally { _mimpli-clear-agent 'antigravity' }
}

function global:mimpli-pi {
    $target = Get-Command pi -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $target) { Write-Error 'Pi is not on PATH.'; return }
    $options = @()
    if ($env:MIMPLI_PI_BROWSER_EXT -and (Test-Path -LiteralPath $env:MIMPLI_PI_BROWSER_EXT -PathType Leaf)) {
        $nonChat = @('auth','config','help','install','list','mcp','remove','uninstall','update','version')
        $first = if ($args.Count -gt 0) { [string]$args[0] } else { '' }
        $skip = ($nonChat -contains $first) -or
                ($args -contains '--help') -or ($args -contains '-h') -or
                ($args -contains '--version') -or ($args -contains '-v') -or
                ($args -contains '--list-models') -or ($args -contains '--no-mcp')
        if (-not $skip) {
            $options += @('-e', $env:MIMPLI_PI_BROWSER_EXT)
        }
    }
    try { & $target.Source @options @args }
    finally { _mimpli-clear-agent 'pi' }
}

function global:mimpli-opencode {
    $target = Get-Command opencode -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $target) { Write-Error 'OpenCode is not on PATH.'; return }
    try { & $target.Source @args }
    finally { _mimpli-clear-agent 'opencode' }
}

foreach ($pair in @(
    @('codex', 'mimpli-codex'),
    @('claude', 'mimpli-claude'),
    @('agy', 'mimpli-agy'),
    @('pi', 'mimpli-pi'),
    @('opencode', 'mimpli-opencode'),
    @('termia', 'mimpli'),
    @('termish', 'mimpli'),
    @('termia-codex', 'mimpli-codex'),
    @('termia-claude', 'mimpli-claude'),
    @('termia-agy', 'mimpli-agy'),
    @('termia-pi', 'mimpli-pi'),
    @('termia-opencode', 'mimpli-opencode'),
    @('termish-codex', 'mimpli-codex'),
    @('termish-claude', 'mimpli-claude'),
    @('termish-agy', 'mimpli-agy'),
    @('termish-pi', 'mimpli-pi'),
    @('termish-opencode', 'mimpli-opencode')
)) {
    if (-not (Get-Command $pair[0] -CommandType Alias,Function -ErrorAction SilentlyContinue)) {
        Set-Alias -Scope Global $pair[0] $pair[1]
    }
}

$resumeAgent = $env:MIMPLI_RESUME_AGENT
$resumeId = $env:MIMPLI_RESUME_ID
if (-not $resumeId -and $env:MIMPLI_RESUME_THREAD) {
    $resumeAgent = 'codex'
    $resumeId = $env:MIMPLI_RESUME_THREAD
}
Remove-Item Env:MIMPLI_RESUME_AGENT -ErrorAction SilentlyContinue
Remove-Item Env:MIMPLI_RESUME_ID -ErrorAction SilentlyContinue
Remove-Item Env:MIMPLI_RESUME_THREAD -ErrorAction SilentlyContinue

if ($resumeId) {
    $normalizedAgent = if ($resumeAgent) { $resumeAgent.Trim().ToLowerInvariant() } else { 'codex' }
    $currentDir = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.Path
    switch ($normalizedAgent) {
        'claude' { mimpli-claude --resume $resumeId }
        'claude-code' { mimpli-claude --resume $resumeId }
        'agy' { mimpli-agy --resume $resumeId }
        'antigravity' { mimpli-agy --resume $resumeId }
        'opencode' { mimpli-opencode --session $resumeId }
        'pi' { mimpli-pi --session $resumeId }
        default { mimpli-codex resume $resumeId --cd $currentDir }
    }
}
