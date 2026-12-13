# grandMA3 MCP

Ein MCP-Server für **grandMA3 onPC** (getestet mit 2.5.0.3), mit dem KI-Clients wie Claude die Lichtsoftware steuern und Showdaten lesen können.

## Architektur

```
Claude Code / MCP Inspector ──HTTP──────────────────────────┐
                                                             ▼
Claude Desktop ──stdio──► ma3-mcp-bridge (Go) ──HTTP──► Lua-Plugin "MA3 MCP" in grandMA3
                                                        127.0.0.1:8765/mcp
```

- **Der MCP-Server selbst ist ein Lua-Plugin** (`plugins/ma3_mcp/`). Er läuft in grandMA3 und nutzt die eingebaute LuaSocket-Bibliothek. Er spricht MCP über *Streamable HTTP* (JSON-RPC 2.0, Protokoll 2025-11-25) und hat direkten Zugriff auf die Lua-API: `Cmd()` mit Rückgabewert, den Objektbaum, Patch, DMX und so weiter.
- **Die Go-Bridge** (`bridge/`) ist nur ein kleiner Übersetzer zwischen stdio und HTTP. Sie wird für Clients gebraucht, die nur stdio können (Claude Desktop). Sie kennt keine Tools und lässt sich jederzeit austauschen.
- Hintergrund zur Wahl der Schnittstelle: [docs/analysis/schnittstellen-matrix.md](docs/analysis/schnittstellen-matrix.md)

## Tools

| Tool | Art | Zweck |
|---|---|---|
| `ma3_info` | nur lesend | Version, Host, User/Profil, Showfile-Status |
| `ma3_command` | ändert Daten | Befehl in der Befehlszeile ausführen, Ergebnis `OK` / `Syntax Error` / `Illegal Command`. Gefährliche Befehle (Delete, NewShow, LoadShow, Shutdown, Lua, `/Overwrite` …) brauchen `confirm=true` |
| `ma3_get_object` | nur lesend | Objektbaum durchsuchen (ShowData, Root oder DataPool, Pfad oder MA-Adresse) |

Ein neues Tool ist ein einziger `registerTool({...})`-Eintrag in `plugins/ma3_mcp/ma3_mcp.lua`.

## Übersicht aller Tools (wie Swagger UI)

Solange das Plugin läuft:

- **http://127.0.0.1:8765/**: Übersichtsseite, die live aus der Tool-Tabelle erzeugt wird. Sie zeigt jedes Tool mit Beschreibung, Hinweisen (nur lesend / ändert Daten) und dem `inputSchema`, dazu ein Formular zum direkten Aufrufen.
- **http://127.0.0.1:8765/tools.json**: das `tools/list`-Ergebnis als JSON.
- **MCP Inspector**, das übliche Entwicklungswerkzeug für MCP-Server:
  ```powershell
  npx @modelcontextprotocol/inspector
  ```
  Dort *Transport Type: Streamable HTTP* wählen, URL `http://127.0.0.1:8765/mcp` eintragen und auf *Connect* klicken.

MCP beschreibt sich selbst: Jeder Client fragt die Tools mit `tools/list` ab, samt Beschreibung und JSON-Schema. Eine eigene Dokumentation wie OpenAPI braucht es deshalb nicht. Die Übersichtsseite und der Inspector sind die Ansicht für Menschen.

## Plugin installieren

1. Den Ordner `plugins/ma3_mcp` (mit `ma3_mcp.lua` und `ma3_mcp.xml`) nach
   `C:\ProgramData\MALightingTechnology\gma3_library\datapools\plugins\ma3_mcp\` kopieren.
2. In grandMA3 im Plugin-Pool ein leeres Plugin editieren → **Import** → `ma3_mcp/ma3_mcp.xml` → **Import**.
3. Nach Änderungen an der `.lua`-Datei in der Befehlszeile `ReloadAllPlugins` eingeben.

## Starten und Stoppen

- Starten: Plugin im Pool antippen oder `Plugin "MA3 MCP"` eingeben.
  In der Command Line History erscheint `[MA3-MCP] MCP-Server 0.1.0 laeuft: http://127.0.0.1:8765/mcp`.
- Stoppen: das Plugin noch einmal starten, oder
  ```powershell
  Invoke-RestMethod -Method Post -Uri http://127.0.0.1:8765/stop
  ```

Der Port steht oben in `ma3_mcp.lua` (`PORT = 8765`).

## Mit Claude verbinden

**Claude Code** (direkt per HTTP, ohne Bridge):

```powershell
claude mcp add --transport http ma3 http://127.0.0.1:8765/mcp
```

**Claude Desktop** (über die Bridge), in `%APPDATA%\Claude\claude_desktop_config.json`:

```json
{
  "mcpServers": {
    "grandma3": {
      "command": "C:\\Tools\\ma3-mcp-bridge-windows-amd64.exe",
      "args": ["-url", "http://127.0.0.1:8765/mcp"]
    }
  }
}
```

## Bridge bauen

Dafür muss Go (1.22 oder neuer) installiert sein.

```powershell
.\bridge\build.ps1
```

oder unter macOS/Linux `./bridge/build.sh`. Die Binaries landen in `dist/`:
`ma3-mcp-bridge-windows-amd64.exe`, `-darwin-arm64`, `-darwin-amd64`, `-linux-amd64`.
Die URL lässt sich mit `-url` oder der Umgebungsvariable `MA3_MCP_URL` setzen.

## Sicherheit

- Der Server lauscht **nur auf 127.0.0.1**. Es gibt **keine Authentifizierung**: Jedes Programm auf diesem Rechner kann Befehle schicken. Setze `HOST` nicht auf eine Netzwerkadresse.
- Anfragen mit einem fremden `Origin`-Header werden abgelehnt (Schutz gegen DNS-Rebinding aus dem Browser).
- `ma3_command` verlangt bei gefährlichen Schlüsselwörtern `confirm=true`. Das ist eine Sicherung gegen Versehen, keine echte Rechteprüfung. Die Erkennung arbeitet mit Wortanfängen, damit auch Abkürzungen wie `Del` erfasst werden. Sie kann trotzdem nicht jede Schreibweise abdecken.
- `Cmd()` läuft synchron. Laut Handbuch kann ein fehlerhafter Befehl das System blockieren (`lua_objectfree_cmd`).
- Befehle laufen mit den Rechten des Users, der in grandMA3 eingeloggt ist.

## Ordner

| Pfad | Inhalt |
|---|---|
| `plugins/ma3_mcp/` | der MCP-Server als Lua-Plugin |
| `plugins/mcp_socket_test/` | erster Machbarkeitstest (HTTP-Server im Plugin) |
| `bridge/` | stdio↔HTTP-Bridge in Go |
| `docs/analysis/` | Auswertung des Handbuchs |
| `docs/2.5/` | lokale Kopie des Handbuchs (nicht im Git) |
