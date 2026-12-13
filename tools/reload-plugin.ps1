# Kopiert das Plugin in den grandMA3-Plugin-Ordner und laedt es im laufenden grandMA3 neu (Hot-Reload),
# ohne erneuten Import. Voraussetzung: "MA3 MCP" ab 0.4.0 laeuft.
#   .\tools\reload-plugin.ps1            # kopieren + neu laden
#   .\tools\reload-plugin.ps1 -NoCopy    # nur neu laden
param(
    [string]$BaseUrl = "http://127.0.0.1:8765",
    [string]$PluginDir = (Join-Path $env:ProgramData "MALightingTechnology\gma3_library\datapools\plugins\ma3_mcp"),
    [switch]$NoCopy
)
$ErrorActionPreference = "Stop"
$src = Join-Path (Split-Path -Parent $PSScriptRoot) "plugins\ma3_mcp"
if (-not $NoCopy) {
    Copy-Item (Join-Path $src "ma3_mcp.lua"), (Join-Path $src "ma3_mcp.xml") -Destination $PluginDir -Force
    Write-Host "Kopiert nach $PluginDir"
}
$tokenFile = Join-Path $PluginDir "reload.token"
if (-not (Test-Path $tokenFile)) { Write-Error "Kein reload.token in $PluginDir (laeuft das Plugin ab 0.4.0?)"; exit 1 }
$token = (Get-Content -Raw $tokenFile).Trim()
try {
    $r = Invoke-WebRequest -Uri "$BaseUrl/reload" -Method Post -Headers @{ "X-MA3-MCP-Admin" = $token } -UseBasicParsing -TimeoutSec 15
    Write-Host $r.Content
} catch {
    $resp = $_.Exception.Response
    if ($resp) {
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
        Write-Error ("Reload abgelehnt: " + $reader.ReadToEnd())
    } else {
        Write-Error "Plugin nicht erreichbar unter $BaseUrl : $($_.Exception.Message)"
    }
    exit 1
}
Start-Sleep -Milliseconds 800
$info = Invoke-WebRequest -Uri "$BaseUrl/tools.json" -UseBasicParsing -TimeoutSec 10
$n = ($info.Content | ConvertFrom-Json).tools.Count
Write-Host "Laeuft wieder, $n Tools."
