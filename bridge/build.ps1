# Baut die Bridge fuer alle Zielplattformen nach ..\dist\
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$version = if ($env:VERSION) { $env:VERSION } else { '0.1.0' }
$out = Join-Path $PSScriptRoot '..\dist'
New-Item -ItemType Directory -Force $out | Out-Null
go vet ./...
if ($LASTEXITCODE -ne 0) { throw 'go vet fehlgeschlagen' }
$targets = @('windows/amd64', 'darwin/arm64', 'darwin/amd64', 'linux/amd64')
$env:CGO_ENABLED = '0'
foreach ($t in $targets) {
    $os, $arch = $t.Split('/')
    $ext = if ($os -eq 'windows') { '.exe' } else { '' }
    $name = "ma3-mcp-bridge-$os-$arch$ext"
    Write-Host "-> $name"
    $env:GOOS = $os; $env:GOARCH = $arch
    go build -trimpath -ldflags "-s -w -X main.version=$version" -o (Join-Path $out $name) .
    if ($LASTEXITCODE -ne 0) { throw "Build fuer $t fehlgeschlagen" }
}
Remove-Item Env:GOOS, Env:GOARCH, Env:CGO_ENABLED
