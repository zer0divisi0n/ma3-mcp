# MCP Socket Test – HTTP-Server im grandMA3-Lua-Plugin

Ein kurzer Test für grandMA3 onPC 2.5.0.3. Er prüft, ob ein Lua-Plugin einen eigenen HTTP-Port öffnen, Anfragen beantworten und einen JSON-Body empfangen kann, ohne dass die Oberfläche hängt. Das ist die Voraussetzung, um den kompletten MCP-Server als Plugin zu bauen.

Das Plugin lauscht nur auf `127.0.0.1:8765`, also nur auf dem eigenen Rechner. Es stoppt nach 120 Sekunden, bei `/stop` oder wenn man es ein zweites Mal startet.

## Dateien

| Datei | Inhalt |
|---|---|
| `mcp_socket_test.xml` | Plugin-Beschreibung für den Import (gleiches Format wie MAs eigene Beispiel-Plugins in 2.5, `DataVersion="0.8.84.0"`) |
| `mcp_socket_test.lua` | Der Plugin-Code |

## Installation

1. Den Ordner `mcp_socket_test` (beide Dateien) nach
   `C:\ProgramData\MALightingTechnology\gma3_library\datapools\plugins\`
   kopieren. Laut Handbuch (*Folder Structure* und *Plugins → Import a Plugin*) müssen Plugin-Dateien dort liegen. **Auf diesem Rechner ist das schon erledigt.**
2. In grandMA3 ein Plugin-Pool-Fenster öffnen (Add Window → Pools → Plugins).
3. Ein leeres Plugin-Feld editieren → **Import** → Laufwerk wählen → `mcp_socket_test/mcp_socket_test.xml` → **Import**.
   Falls die Datei dort nicht angezeigt wird, die beiden Dateien direkt in den Ordner `plugins` legen (ohne Unterordner) und im XML `Path="/mcp_socket_test"` auf `Path=""` ändern.
4. Wird die Komponente in der Liste rot (*SyntaxError = Yes*), bitte Bescheid sagen.
5. Nach Änderungen an der `.lua`-Datei in der Befehlszeile `ReloadAllPlugins` eingeben.

## Starten

Das Plugin im Pool antippen oder in der Befehlszeile eingeben:

```
Plugin "MCP Socket Test"
```

In der Command Line History bzw. im System Monitor sollte dann Folgendes erscheinen:
`[MCP-Test] lauscht auf http://127.0.0.1:8765/ …`

## Testen (innerhalb der 120 Sekunden)

1. **Browser:** http://127.0.0.1:8765/ öffnen. Es sollte JSON mit `"ok":true`, Version, HostOS und so weiter erscheinen.
2. **PowerShell (POST mit JSON-RPC):**

```powershell
Invoke-RestMethod -Method Post -Uri http://127.0.0.1:8765/mcp -ContentType 'application/json' -Body '{"jsonrpc":"2.0","id":1,"method":"ping"}'
```

   Im Feld `echo` muss der gesendete JSON-Text zurückkommen.
3. **Stoppen:** http://127.0.0.1:8765/stop aufrufen oder das Plugin noch einmal starten.

## Bitte zurückmelden

- Die Ausgabe aus der **Command Line History / System Monitor** (alle Zeilen mit `[MCP-Test]`)
- Die **Antwort im Browser** und die **Ausgabe von PowerShell**
- Ob die **Oberfläche flüssig blieb**, solange der Server lief (Fenster wechseln, Fader bewegen)
- Den Wert von `json_lib` in der Antwort. `true` heißt, dass MAs mitgelieferte JSON-Bibliothek nutzbar ist.
- Falls Windows eine Firewall-Abfrage zeigt: welche (bei `127.0.0.1` ist eigentlich keine zu erwarten)
