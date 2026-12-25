# SPDX-License-Identifier: GPL-3.0-only
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$out = Join-Path $root 'dist/windows-x64'
$oldOS = $env:GOOS
$oldArch = $env:GOARCH
$oldToolchain = $env:GOTOOLCHAIN
Push-Location (Join-Path $root 'Host')
try {
    $env:GOOS = 'windows'
    $env:GOARCH = 'amd64'
    $env:GOTOOLCHAIN = 'local'
    New-Item -ItemType Directory -Force -Path $out | Out-Null
    if (-not (Test-Path 'cmd/pocketdive/rsrc_windows_amd64.syso')) {
        throw 'Pairhop Windows resources are missing. See Windows/README.md.'
    }
    go test ./...
    if ($LASTEXITCODE) { throw 'Tests failed' }
    go vet ./...
    if ($LASTEXITCODE) { throw 'Vet failed' }
    go build -trimpath -buildvcs=false -o (Join-Path $out 'PairhopHost-Windows.exe') .
    if ($LASTEXITCODE) { throw 'Host build failed' }
    go build -trimpath -buildvcs=false -ldflags '-H=windowsgui' -o (Join-Path $out 'Pairhop.exe') ./cmd/pocketdive
    if ($LASTEXITCODE) { throw 'App build failed' }
    Copy-Item (Join-Path $root 'LICENSE') $out
    Copy-Item (Join-Path $root 'ThirdParty.txt') $out
    Copy-Item (Join-Path $PSScriptRoot 'README.md') $out
    Write-Host "Built Pairhop in $out"
} finally {
    $env:GOOS = $oldOS
    $env:GOARCH = $oldArch
    $env:GOTOOLCHAIN = $oldToolchain
    Pop-Location
}
