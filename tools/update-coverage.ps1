# Speichert die CRUD-Abdeckung des laufenden Plugins als Schnappschuss im Repo.
# Nach jedem neuen Tool ausfuehren (Plugin vorher neu importieren und starten).
#   .\tools\update-coverage.ps1
#   .\tools\update-coverage.ps1 -BaseUrl http://127.0.0.1:8765
param(
    [string]$BaseUrl = "http://127.0.0.1:8765"
)
$ErrorActionPreference = "Stop"
$docs = Join-Path (Split-Path -Parent $PSScriptRoot) "docs"
$html = Join-Path $docs "mcp-coverage.html"
$json = Join-Path $docs "mcp-coverage.json"
try {
    Invoke-WebRequest -Uri "$BaseUrl/coverage" -UseBasicParsing -TimeoutSec 15 -OutFile $html
    Invoke-WebRequest -Uri "$BaseUrl/coverage.json" -UseBasicParsing -TimeoutSec 15 -OutFile $json
} catch {
    Write-Error "Plugin nicht erreichbar unter $BaseUrl (laeuft 'MA3 MCP' in grandMA3?): $($_.Exception.Message)"
    exit 1
}
$version = (Get-Content -Raw -Encoding UTF8 $json | ConvertFrom-Json).version
Write-Host "Gespeichert: $html und $json (Plugin $version)"
