# Mirror is a release directory containing the same archive as GitHub.
[CmdletBinding()]
param(
    [uri]$Mirror = 'https://github.com/k2-fsa/sherpa-onnx/releases/download/v1.12.14/',
    [string]$DataDir = $env:EARPIECE_DATA_DIR
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (!$Mirror.IsAbsoluteUri -or $Mirror.Scheme -ne 'https' -or $Mirror.Query -or $Mirror.Fragment) {
    throw 'Specify an HTTPS release directory without a query or fragment.'
}
if ([string]::IsNullOrWhiteSpace($DataDir)) {
    if (!$env:APPDATA) { throw 'APPDATA is unavailable. Supply -DataDir.' }
    $DataDir = Join-Path $env:APPDATA 'Earpiece'
}
$tar = (Get-Command tar.exe -CommandType Application).Source
$package = 'sherpa-onnx-v1.12.14-win-x64-shared'
$expected = '78fa331bac4d20828a867b14283950727ce668fe751d1a792352b7e035b0ffe1'
$dlls = @('sherpa-onnx-c-api.dll', 'onnxruntime.dll')
$url = $Mirror.AbsoluteUri.TrimEnd('/') + "/$package.tar.bz2"
$temp = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
$null = New-Item -ItemType Directory -Path $temp
try {
    $archive = Join-Path $temp "$package.tar.bz2"
    Write-Host "Downloading $url"
    Invoke-WebRequest -Uri $url -OutFile $archive -UseBasicParsing -TimeoutSec 300
    if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ne $expected) {
        throw 'SHA256 mismatch. Refusing to install the runtime.'
    }

    # The archive also has a bin/onnxruntime.dll. Use the matching lib pair.
    $members = foreach ($dll in $dlls) { "$package/lib/$dll" }
    & $tar -xf $archive -C $temp @members
    if ($LASTEXITCODE -ne 0) { throw "tar failed with exit code $LASTEXITCODE" }
    $files = foreach ($member in $members) {
        $file = Get-Item -LiteralPath (Join-Path $temp $member)
        if (!$file.Length) { throw "Empty runtime file: $member" }
        $file
    }

    # AppPaths::runtime_dir() currently reads <data>/runtime.
    foreach ($relative in 'models/runtime', 'runtime') {
        $dest = Join-Path $DataDir $relative
        $null = New-Item -ItemType Directory -Path $dest -Force
        foreach ($file in $files) {
            Copy-Item -LiteralPath $file.FullName -Destination $dest -Force
        }
        Write-Host "Installed sherpa-onnx v1.12.14 in $dest"
    }
} finally {
    Remove-Item -LiteralPath $temp -Recurse -Force
}
