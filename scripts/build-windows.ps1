[CmdletBinding()]
param(
    [switch]$Run,
    [switch]$Smoke,
    [switch]$DesktopSmoke,
    [switch]$SelfContained,
    [string]$Distribution,
    [string]$OutputDir,
    [string]$Revision,
    [ValidateSet('dev', 'prod')][string]$Channel = 'dev'
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
try {
    # Refresh Machine + User PATH so recently installed .NET 10 / Swift toolchains are discovered in SSH sessions.
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $combinedPath = @($env:Path, $machinePath, $userPath) | Where-Object { $_ }
    $env:Path = ($combinedPath -join ';')

    $revision = $Revision
    if (-not $revision) {
        if (Test-Path -LiteralPath (Join-Path $root '.git')) {
            $revision = (& git rev-parse --short HEAD).Trim()
            if ($LASTEXITCODE -ne 0) { throw 'Commit lookup failed.' }
        } else {
            $revision = 'dev'
        }
    }
    if ($Channel -eq 'prod' -and ((& git branch --show-current).Trim() -ne 'prod' -or (& git status --short))) {
        throw 'The stable Termiable build requires a clean prod checkout.'
    }

    $target = (& swift -print-target-info | ConvertFrom-Json).target.triple
    if ($LASTEXITCODE -ne 0) { throw 'Swift target detection failed.' }
    $runtime = switch -Regex ($target) {
        '^x86_64-.*windows' { 'win-x64'; break }
        '^(aarch64|arm64)-.*windows' { 'win-arm64'; break }
        default { throw "A Windows Swift toolchain is required. Found $target." }
    }

    $sdkRoot = [Environment]::GetEnvironmentVariable('SDKROOT', 'User')
    if (-not $sdkRoot) { $sdkRoot = [Environment]::GetEnvironmentVariable('SDKROOT', 'Machine') }
    if ($sdkRoot) { $env:SDKROOT = $sdkRoot }

    $engine = $null
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & swift build --configuration release --product MimpliTerminalNative
    $swiftPmExit = $LASTEXITCODE
    $ErrorActionPreference = $prevPref

    if ($swiftPmExit -eq 0) {
        $bin = (& swift build --configuration release --show-bin-path | Select-Object -Last 1).Trim()
        if ($LASTEXITCODE -eq 0 -and $bin) {
            $engine = Get-ChildItem -LiteralPath $bin -File -Filter '*MimpliTerminalNative.dll' -ErrorAction SilentlyContinue | Select-Object -First 1
        }
    }

    if (-not $engine) {
        Write-Host 'SwiftPM manifest build unavailable on this toolchain; compiling MimpliTerminalNative.dll directly with swiftc...'
        $directBin = Join-Path $root '.build/direct-windows'
        New-Item -ItemType Directory -Path $directBin -Force | Out-Null
        $coreSources = @(Get-ChildItem -LiteralPath (Join-Path $root 'Sources/TerminalCore') -Recurse -File -Filter '*.swift' | ForEach-Object { $_.FullName })
        $abiSources = @(Get-ChildItem -LiteralPath (Join-Path $root 'Sources/MimpliTerminalNative') -Recurse -File -Filter '*.swift' | ForEach-Object { $_.FullName })
        $sdkArgs = @()
        if ($env:SDKROOT) { $sdkArgs = @('-sdk', $env:SDKROOT.TrimEnd('\')) }

        $coreMod = Join-Path $directBin 'TerminalCore.swiftmodule'
        $coreObj = Join-Path $directBin 'TerminalCore.obj'
        & swiftc -O -swift-version 5 -parse-as-library -whole-module-optimization -module-name TerminalCore -emit-module -emit-module-path $coreMod -c -o $coreObj @sdkArgs @coreSources
        if ($LASTEXITCODE -ne 0) { throw 'Direct swiftc build of TerminalCore failed.' }

        $nativeDll = Join-Path $directBin 'MimpliTerminalNative.dll'
        & swiftc -O -swift-version 5 -parse-as-library -module-name MimpliTerminalNative -emit-library -use-ld=lld -I $directBin -o $nativeDll @sdkArgs $coreObj @abiSources
        if ($LASTEXITCODE -ne 0) { throw 'Direct swiftc build of MimpliTerminalNative.dll failed.' }

        $engine = Get-Item -LiteralPath $nativeDll
    }

    $output = if ($OutputDir) {
        $OutputDir
    } elseif ($Channel -eq 'dev') {
        Join-Path $root "dist/windows/$runtime"
    } else {
        Join-Path $root "dist/windows/stable/$runtime"
    }

    $selfContainedArg = if ($SelfContained) { 'true' } else { 'false' }

    & dotnet publish Windows/Mimpli.Control/Mimpli.Control.csproj -c Release -r $runtime --self-contained $selfContainedArg -o $output "-p:MimpliChannel=$Channel" "-p:MimpliRevision=$revision"
    if ($LASTEXITCODE -ne 0) { throw 'Termiable control CLI build failed.' }

    # Before the desktop application, whose WPF assemblies must win over the plain runtime's.
    & dotnet publish Windows/Mimpli.Voice/Mimpli.Voice.csproj -c Release -r $runtime --self-contained $selfContainedArg -o $output "-p:MimpliChannel=$Channel" "-p:MimpliRevision=$revision"
    if ($LASTEXITCODE -ne 0) { throw 'Termiable dictation engine build failed.' }

    & dotnet publish Windows/Mimpli.Windows/Mimpli.Windows.csproj -c Release -r $runtime --self-contained $selfContainedArg -o $output "-p:MimpliChannel=$Channel" "-p:MimpliRevision=$revision"
    if ($LASTEXITCODE -ne 0) { throw 'Termiable Windows desktop build failed.' }

    if (-not $engine) { throw 'The Swift terminal DLL (MimpliTerminalNative.dll) is missing.' }
    Copy-Item -LiteralPath $engine.FullName -Destination (Join-Path $output 'MimpliTerminalNative.dll') -Force

    $runtimeDirs = @((Get-Command swiftc).Source | Split-Path)
    foreach ($entry in $env:Path -split [IO.Path]::PathSeparator) {
        if ($entry -and ((Test-Path -LiteralPath (Join-Path $entry 'swiftCore.dll')) -or
            (Test-Path -LiteralPath (Join-Path $entry 'swift_Core.dll')))) {
            $runtimeDirs += $entry
        }
    }
    foreach ($entry in $runtimeDirs | Select-Object -Unique) {
        # -Include only filters a path that ends with a wildcard.
        Get-ChildItem -Path (Join-Path $entry '*') -File -Include 'swift*.dll','Foundation*.dll','icu*.dll' -ErrorAction SilentlyContinue | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination $output -Force
        }
        foreach ($name in @('BlocksRuntime.dll', 'dispatch.dll', '_InternalSwiftStaticMirror.dll')) {
            $file = Join-Path $entry $name
            if (Test-Path -LiteralPath $file) {
                Copy-Item -LiteralPath $file -Destination $output -Force
            }
        }
    }

    # The terminal and dictation engines need them, and a new Windows does not have them all.
    $sys32 = [Environment]::SystemDirectory
    foreach ($vcDll in @('vcruntime140.dll', 'vcruntime140_1.dll', 'msvcp140.dll', 'concrt140.dll', 'vcomp140.dll')) {
        $src = Join-Path $sys32 $vcDll
        if (Test-Path -LiteralPath $src) {
            Copy-Item -LiteralPath $src -Destination $output -Force
        }
    }

    # The dictation models stay out of Git. They are downloaded once, checked, then shipped with every build.
    $modelCache = Join-Path $root '.build/voice-models'
    & (Join-Path $output 'Mimpli.Voice.exe') fetch $modelCache
    if ($LASTEXITCODE -ne 0) { throw 'Dictation model download failed.' }
    $models = Join-Path $output 'models'
    New-Item -ItemType Directory -Path $models -Force | Out-Null
    Copy-Item -Path (Join-Path $modelCache '*.bin') -Destination $models -Force

    $app = Join-Path $output 'Mimpli.exe'
    if ($Smoke -or $DesktopSmoke) {
        $smokeOutput = Join-Path $root "dist/windows/smoke-$runtime"
        & dotnet publish Windows/Mimpli.Smoke/Mimpli.Smoke.csproj -c Release -r $runtime --self-contained false -o $smokeOutput "-p:MimpliChannel=$Channel"
        if ($LASTEXITCODE -ne 0) { throw 'Termiable Windows smoke suite build failed.' }

        Get-ChildItem -Path (Join-Path $output '*') -File -Include 'MimpliTerminalNative.dll','swift*.dll','Foundation*.dll','icu*.dll','BlocksRuntime.dll','dispatch.dll','_InternalSwiftStaticMirror.dll' |
            Copy-Item -Destination $smokeOutput -Force

        $testArguments = @()
        if ($Distribution) { $testArguments += @('--wsl', $Distribution) }
        if ($DesktopSmoke) { $testArguments += @('--ui', $app) }
        & (Join-Path $smokeOutput 'Mimpli.Smoke.exe') @testArguments
        if ($LASTEXITCODE -ne 0) { throw 'Termiable Windows smoke suite failed.' }

        foreach ($verification in 'verify-terminal-render', 'verify-cto-conversation') {
            $verifyLog = Join-Path $smokeOutput "$verification.log"
            $verifyErr = Join-Path $smokeOutput "$verification.err"
            $verifyProc = Start-Process -FilePath $app -ArgumentList "--$verification" -Wait -PassThru -RedirectStandardOutput $verifyLog -RedirectStandardError $verifyErr
            if (Test-Path -LiteralPath $verifyLog) { Get-Content -LiteralPath $verifyLog -Encoding UTF8 | Write-Host }
            if (Test-Path -LiteralPath $verifyErr) { Get-Content -LiteralPath $verifyErr -Encoding UTF8 | Write-Host }
            if ($verifyProc.ExitCode -ne 0) { throw "Termiable Windows self-test $verification failed with exit code $($verifyProc.ExitCode)." }
        }
    }

    if ($Run) { Start-Process -FilePath $app }
    Write-Output $app
}
finally {
    Pop-Location
}
