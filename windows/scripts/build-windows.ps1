[CmdletBinding()]
param(
    [switch]$Release,
    [switch]$SkipTests,
    [switch]$FetchRuntime
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-BuildTool([string]$Tool, [string[]]$Arguments) {
    Write-Host "> $Tool $Arguments"
    & $Tool @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Tool $Arguments failed with exit code $LASTEXITCODE" }
}

if ($env:OS -ne 'Windows_NT') { throw 'Run this script on Windows with the x64 MSVC toolchain.' }
foreach ($tool in 'cargo', 'node', 'npm', 'pnpm') {
    if (!(Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Missing build tool: $tool" }
}

$oldPath = $env:PATH
Push-Location (Split-Path -Parent $PSScriptRoot)
try {
    $target = 'x86_64-pc-windows-msvc'
    $profile = if ($Release) { 'release' } else { 'debug' }
    $targetDir = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { 'target' }
    $targetDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($targetDir)
    if ($FetchRuntime) { & (Join-Path $PSScriptRoot 'fetch-sherpa-runtime.ps1') }

    Invoke-BuildTool pnpm @('install', '--frozen-lockfile')
    # package.json provides the "tauri" script but no CLI dependency.
    $cli = Join-Path $targetDir 'tauri-cli'
    Invoke-BuildTool npm @('install', '--prefix', $cli, '--no-save', '--no-package-lock', '@tauri-apps/cli@2.13.1')
    $env:PATH = (Join-Path $cli 'node_modules/.bin') + ";$oldPath"

    if (!$SkipTests) {
        Invoke-BuildTool cargo @('test', '--workspace')
        Invoke-BuildTool cargo @('clippy', '--workspace', '--all-targets', '--', '-D', 'warnings')
        Invoke-BuildTool pnpm @('test')
    }
    # tauri.conf.json runs pnpm build via beforeBuildCommand.
    $build = @('tauri', 'build', '--bundles', 'nsis,msi', '--target', $target)
    if (!$Release) { $build += '--debug' }
    $started = [DateTime]::UtcNow
    Invoke-BuildTool pnpm $build

    $daemonBuild = @('build', '-p', 'earpiece-daemon', '--target', $target)
    if ($Release) { $daemonBuild += '--release' }
    Invoke-BuildTool cargo $daemonBuild

    $bundle = Join-Path $targetDir "$target/$profile/bundle"
    $installers = foreach ($pattern in 'nsis/*-setup.exe', 'msi/*.msi') {
        $found = @(Get-ChildItem -Path (Join-Path $bundle $pattern) -File |
            Where-Object { $_.Length -gt 0 -and $_.LastWriteTimeUtc -ge $started })
        if (!$found.Count) { throw "No new installer matching $pattern under $bundle" }
        $found
    }
    $daemonExe = Join-Path $targetDir "$target/$profile/earpiece-daemon.exe"
    if (!(Test-Path -LiteralPath $daemonExe)) { throw "Missing daemon binary: $daemonExe" }
    $daemonZipPath = Join-Path $bundle 'earpiece-daemon-win32-x64.zip'
    if (Test-Path -LiteralPath $daemonZipPath) { Remove-Item -LiteralPath $daemonZipPath -Force }
    Compress-Archive -LiteralPath $daemonExe -DestinationPath $daemonZipPath -Force
    $releaseFiles = @($installers) + @(Get-Item -LiteralPath $daemonZipPath)

    $sums = foreach ($installer in $releaseFiles) {
        Write-Host $installer.FullName
        $hash = (Get-FileHash -LiteralPath $installer.FullName -Algorithm SHA256).Hash
        "$($hash.ToLowerInvariant())  $($installer.Name)"
    }
    $manifest = Join-Path $bundle 'SHA256SUMS.txt'
    [IO.File]::WriteAllLines($manifest, [string[]]$sums, [Text.UTF8Encoding]::new($false))
    Write-Host $manifest
} finally {
    $env:PATH = $oldPath
    Pop-Location
}
