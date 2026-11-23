$global:MimpliOriginalPrompt = $function:prompt
$global:MimpliPreviousDirectory = $null
function global:prompt {
    $code = $global:LASTEXITCODE
    $location = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.Path
    if ($location -ne $global:MimpliPreviousDirectory) {
        $global:MimpliPreviousDirectory = $location
        $uri = [Uri]::new($location, [UriKind]::Absolute)
        [Console]::Write([char]27 + "]7;$($uri.AbsoluteUri)" + [char]7)
    }
    $global:LASTEXITCODE = $code
    if ($global:MimpliOriginalPrompt) { & $global:MimpliOriginalPrompt }
    else { "PS $location> " }
}

function global:mimpli {
    & $env:MIMPLI_CONTROL_EXE @args
}

function global:mimpli-codex {
    $target = Get-Command codex -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $target) { Write-Error 'Codex is not on PATH.'; return }
    $options = @('-c', 'tui.terminal_title=["app-name","session-id"]')
    if ($env:MIMPLI_BROWSER_TOKEN) {
        $exe = ConvertTo-Json -InputObject $env:MIMPLI_CONTROL_EXE -Compress
        $options += @('-c', "mcp_servers.mimpli_browser.command=$exe", '-c',
            'mcp_servers.mimpli_browser.args=["browser-mcp"]', '-c', 'mcp_servers.mimpli_browser.enabled=true')
    }
    try { & $target.Source @options @args }
    finally { [Console]::Write([char]27 + ']7501;state=clear:app=codex' + [char]7 + [char]27 + ']0;Mimpli' + [char]7) }
}

function global:mimpli-claude {
    $target = Get-Command claude -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $target) { Write-Error 'Claude Code is not on PATH.'; return }
    $options = @()
    if ($env:MIMPLI_BROWSER_TOKEN) {
        $config = @{ mcpServers = @{ mimpli_browser = @{ type = 'stdio'; command = $env:MIMPLI_CONTROL_EXE; args = @('browser-mcp') } } }
        $options += @('--no-chrome', '--mcp-config', (ConvertTo-Json -InputObject $config -Depth 8 -Compress))
    }
    try { & $target.Source @options @args }
    finally {
        [Console]::Write([char]27 + ']7501;state=clear:app=claude' + [char]7 + [char]27 +
            ']7501;state=clear:app=claude-code' + [char]7 + [char]27 + ']0;Mimpli' + [char]7)
    }
}

function global:mimpli-agy {
    $target = Get-Command agy -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $target) { Write-Error 'AGY is not on PATH.'; return }
    try { & $target.Source @args }
    finally {
        if (-not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected) {
            [Console]::Write([char]27 + ']7501;state=clear:app=antigravity' + [char]7)
        }
    }
}

if (-not (Get-Command codex -CommandType Alias,Function -ErrorAction SilentlyContinue)) {
    Set-Alias -Scope Global codex mimpli-codex
}
if (-not (Get-Command claude -CommandType Alias,Function -ErrorAction SilentlyContinue)) {
    Set-Alias -Scope Global claude mimpli-claude
}
if (-not (Get-Command agy -CommandType Alias,Function -ErrorAction SilentlyContinue)) {
    Set-Alias -Scope Global agy mimpli-agy
}
if ($env:MIMPLI_RESUME_THREAD) {
    $thread = $env:MIMPLI_RESUME_THREAD
    Remove-Item Env:MIMPLI_RESUME_THREAD
    mimpli-codex resume $thread --cd $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.Path
}
