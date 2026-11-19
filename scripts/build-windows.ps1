[CmdletBinding()]
param([switch]$Run, [switch]$Smoke, [string]$Distribution)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    $target = (& swift -print-target-info | ConvertFrom-Json).target.triple
    if ($LASTEXITCODE -ne 0) { throw 'Swift target detection failed.' }
    $runtime = switch -Regex ($target) {
        '^x86_64-.*windows' { 'win-x64'; break }
        '^(aarch64|arm64)-.*windows' { 'win-arm64'; break }
        default { throw "A Windows Swift toolchain is required. Found $target." }
    }
    & swift build --configuration release --product MimpliTerminalNative
    if ($LASTEXITCODE -ne 0) { throw 'Terminal engine build failed.' }
    $bin = (& swift build --configuration release --show-bin-path | Select-Object -Last 1).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'Swift build path lookup failed.' }

    $output = Join-Path $root "dist/windows/$runtime"
    & dotnet publish Windows/Mimpli.Windows/Mimpli.Windows.csproj -c Release -r $runtime --self-contained false -o $output
    if ($LASTEXITCODE -ne 0) { throw 'Mimpli build failed.' }
    $engine = Join-Path $bin 'MimpliTerminalNative.dll'
    Copy-Item -LiteralPath $engine -Destination $output -Force

    $runtimeDirs = @((Get-Command swiftc).Source | Split-Path)
    foreach ($entry in $env:Path -split [IO.Path]::PathSeparator) {
        if ($entry -and (Test-Path -LiteralPath (Join-Path $entry 'swiftCore.dll'))) { $runtimeDirs += $entry }
    }
    foreach ($entry in $runtimeDirs | Select-Object -Unique) {
        Get-ChildItem -LiteralPath $entry -File -Filter 'swift*.dll' | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination $output -Force
        }
        foreach ($name in @('BlocksRuntime.dll', 'dispatch.dll')) {
            $file = Join-Path $entry $name
            if (Test-Path -LiteralPath $file) { Copy-Item -LiteralPath $file -Destination $output -Force }
        }
    }
    if ($Smoke) {
        $smokeOutput = Join-Path $root "dist/windows/smoke-$runtime"
        & dotnet publish Windows/Mimpli.Smoke/Mimpli.Smoke.csproj -c Release -r $runtime --self-contained false -o $smokeOutput
        if ($LASTEXITCODE -ne 0) { throw 'Smoke test build failed.' }
        Get-ChildItem -LiteralPath $output -Filter '*.dll' | Where-Object Name -ne 'Mimpli.dll' |
            Copy-Item -Destination $smokeOutput -Force
        $testArguments = @()
        if ($Distribution) { $testArguments += @('--wsl', $Distribution) }
        & (Join-Path $smokeOutput 'Mimpli.Smoke.exe') @testArguments
        if ($LASTEXITCODE -ne 0) { throw 'Windows smoke test failed.' }
    }
    $app = Join-Path $output 'Mimpli.exe'
    if ($Run) { Start-Process -FilePath $app }
    Write-Output $app
}
finally {
    Pop-Location
}
