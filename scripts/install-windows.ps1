<#
Installs a build of scripts/build-windows.ps1 for the current user, with its shortcuts.
The version it replaces stays next to it, in "<Destination>.previous".
#>
[CmdletBinding()]
param(
    [string]$Source,
    [string]$Destination = (Join-Path $env:LOCALAPPDATA 'Programs\Termiable')
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (-not $Source) { $Source = Join-Path $root 'dist\windows\win-x64' }
$Destination = $Destination.TrimEnd('\')

foreach ($file in 'Mimpli.exe', 'Mimpli.Control.exe', 'Mimpli.Voice.exe', 'MimpliTerminalNative.dll') {
    if (-not (Test-Path -LiteralPath (Join-Path $Source $file))) { throw "The build is incomplete: $file is missing from $Source." }
}
if (-not (Test-Path -Path (Join-Path $Source 'models\*.bin'))) { throw "The build is incomplete: the dictation models are missing from $Source." }

# Terminals may be at work: ask the window to close, never kill it.
$running = @(Get-Process -Name 'Mimpli', 'Mimpli.Voice' -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -and $_.Path.StartsWith("$Destination\", [StringComparison]::OrdinalIgnoreCase) })
foreach ($process in $running) { [void]$process.CloseMainWindow() }
foreach ($process in $running) {
    if (-not $process.WaitForExit(15000)) { throw "Termiable is still open (process $($process.Id)). Close it, then run this script again." }
}

$incoming = "$Destination.incoming"
$previous = "$Destination.previous"
if (Test-Path -LiteralPath $incoming) { Remove-Item -LiteralPath $incoming -Recurse -Force }
Copy-Item -LiteralPath $Source -Destination $incoming -Recurse

if (Test-Path -LiteralPath $Destination) {
    if (Test-Path -LiteralPath $previous) { Remove-Item -LiteralPath $previous -Recurse -Force }
    Move-Item -LiteralPath $Destination -Destination $previous
}
try {
    Move-Item -LiteralPath $incoming -Destination $Destination
} catch {
    if ((Test-Path -LiteralPath $previous) -and -not (Test-Path -LiteralPath $Destination)) {
        Move-Item -LiteralPath $previous -Destination $Destination
    }
    throw
}

$app = Join-Path $Destination 'Mimpli.exe'
$shell = New-Object -ComObject WScript.Shell
foreach ($folder in [Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('Programs')) {
    $shortcut = $shell.CreateShortcut((Join-Path $folder 'Termiable.lnk'))
    $shortcut.TargetPath = $app
    $shortcut.WorkingDirectory = $Destination
    $shortcut.IconLocation = Join-Path $Destination 'Artwork\Mimpli.ico'
    $shortcut.Save()
}

# The first run on a graphics card takes several seconds: spend them here rather than on the first dictation.
& (Join-Path $Destination 'Mimpli.Voice.exe') warm
if ($LASTEXITCODE -ne 0) { Write-Warning 'The dictation engine could not be prepared.' }

Write-Output $app
