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

| Tool | Art | Mindeststufe | Zweck |
|---|---|---|---|
| `ma3_info` | nur lesend | View | Version, Host, User/Profil, Showfile-Name und -Status, Rechtestufe des MCP-Users |
| `ma3_list_pool` | nur lesend | View | Belegte Einträge eines Pools (Sequences, Groups, Macros, Presets/4, Pages, Views, Users …) mit Nummer, Name, Notiz, Appearance; Filter from/to, Blättern mit next_from |
| `ma3_get_sequence` | nur lesend | View | Eine Sequenz: Einstellungen, läuft sie?, aktuelle Cue, alle Cues mit Trigger, Zeiten und Command je Part |
| `ma3_get_patch` | nur lesend | View | Gepatchte Fixtures mit FID/CID, Fixture-Typ, Mode, DMX-Adresse, Stage; Sub-Fixtures optional |
| `ma3_playback_state` | nur lesend | View | Executors einer Page (Standard: aktuelle) mit Objekt, aktueller Cue, Master-Fader, aktiv? |
| `ma3_get_cue` | nur lesend | View | Eine Cue im Detail: Eigenschaften je Part und Inhalt als Recipe-Zeilen |
| `ma3_get_executor` | nur lesend | View | Ein Executor im Detail mit allen Faderwerten; ohne `exec` Liste aller Pages |
| `ma3_get_pool_item` | nur lesend | View | Ein Pool-Eintrag im Detail: Preset-Werte, Gruppen-Fixtures, Makro-Zeilen, Plugin-Komponenten, Timecode/Layout/View-Unterbaum |
| `ma3_get_fixture` | nur lesend | View | Ein Fixture (FID/CID/Name) mit Typ, Mode, Patch, Sub-Fixtures und DMX-Kanälen samt aktuellem Wert |
| `ma3_get_fixture_type` | nur lesend | View | Fixture-Typen, DMX-Modes, Kanäle; mit `attributes` die Attribut-Definitionen |
| `ma3_get_dmx` | nur lesend | View | DMX-Ausgangswerte eines Universums oder eines Fixtures |
| `ma3_programmer` | nur lesend | View | Aktuelle Selection (FID, Grid-Position), Selection-/MAtricks- und Programmer-Eigenschaften |
| `ma3_system_state` | nur lesend | View | Abschnitte overview, users, masters, dmx_universes, network, timecode_slots, cmdlines |
| `ma3_search` | nur lesend | View | Namenssuche über alle Pools, Preset-Pools und den Patch |
| `ma3_get_object` | nur lesend | View | Roher Objektbaum (ShowData, Root oder DataPool, Pfad oder MA-Adresse); `all_properties` listet alle Eigenschaften |
| `ma3_check_command` | nur lesend | View | Prüft einen Befehl, ohne ihn auszuführen: benötigte Stufe, auslösendes Wort, erlaubt?, braucht confirm? |
| `ma3_command` | ändert Daten | je nach Befehl | Befehl ausführen. Ergebnis z. B. `OK` / `Syntax Error` / `Illegal Command` / `Object not found`. Gefährliche Befehle brauchen zusätzlich `confirm=true` |

Schreib-Tools (ab 0.5.0). Sie bauen den Befehl aus geprüften Parametern (Zahlen, Auswahllisten, Namen ohne verbotene Zeichen), prüfen die Stufe des Tools **und** die Einstufung des fertigen Befehls wie `ma3_command`, verlangen für Löschen/Überschreiben `confirm=true` und liefern den gesendeten Befehl, die Rückmeldung von grandMA3 und das betroffene Objekt vorher/nachher:

| Tool | Mindeststufe | Zweck |
|---|---|---|
| `ma3_playback` | Playback | go, go_back, goto (Cue, Fade), top, pause, off, on, kill auf Sequenz oder Executor |
| `ma3_fader` | Playback | Fader eines Executors (Master, X, Temp, Rate, Speed, Time) auf Prozentwert, optional mit Fade |
| `ma3_programmer_set` | Program | Fixtures/Gruppe auswählen und Wert (optional Attribut) oder Preset setzen |
| `ma3_clear` | Program | Clear, ClearSelection, ClearActive, ClearAll |
| `ma3_object` | Presets/Program | Pool-Objekte store/label/delete/copy/move (Sequence, Group, Macro, Preset, Timecode, Timer, World, Filter, MAtricks, Layout, View, Appearance, Page) |
| `ma3_cue` | Program | Cue store/update/label/delete, Zeiten, Trigger |
| `ma3_set_property` | Presets/Program | Eine Eigenschaft eines Pool-Objekts setzen (Set … Property) |
| `ma3_macro` | Program | Makro mit Befehlszeilen anlegen/ersetzen (führt es nicht aus) |
| `ma3_assign` | Program | Objekt auf Executor legen, Appearance zuweisen, Zuweisung entfernen |
| `ma3_patch` | Setup | DMX-Adresse setzen/entfernen, Fixture umbenennen (Anlegen/Löschen nur im Patch-Menü) |
| `ma3_save_show` | Admin | Show unter ihrem Namen speichern (nur mit confirm) |

Bewusst nicht als eigenes Tool: NewShow, LoadShow, Shutdown, Login, Lua, Oops (per Lua ohne sichtbare Wirkung und unvorhersehbar) – nur über `ma3_command` mit `confirm=true` und Admin.

Welche Bereiche lesbar sind und was die API nicht hergibt: [docs/analysis/read-inventory.md](docs/analysis/read-inventory.md).

Ein neues Tool ist ein einziger `registerTool({...})`-Eintrag in `plugins/ma3_mcp/ma3_mcp.lua` (mit `minLevel` und `covers`).

### CRUD-Abdeckung

Welche Bereiche (Sequenzen, Cues, Presets, Patch, Executors …) mit welchen Operationen (Create, Read, Update, Delete) schon ein eigenes Tool haben, zeigt das Plugin selbst:

- **http://127.0.0.1:8765/coverage**: Tabelle Bereiche × C/R/U/D. Grün = eigenes Tool, gelb schraffiert = nur über `ma3_command` / `ma3_get_object`, grau = nicht abgedeckt. Dazu je Tool die Mindeststufe und die CRUD-Zusammenfassung.
- **http://127.0.0.1:8765/coverage.json**: dasselbe als JSON.
- Schnappschuss im Repo: [docs/mcp-coverage.html](docs/mcp-coverage.html) (und `docs/mcp-coverage.json`).

Die Tabelle entsteht aus dem Feld `covers` jedes Tools und der Bereichsliste `AREAS` im Plugin. **Nach jedem neuen Tool** (Plugin neu importieren, starten) den Schnappschuss aktualisieren:

```powershell
.\tools\update-coverage.ps1
```

## Rechte über den User „MCP“

Das Plugin läuft in grandMA3 immer mit den Rechten des an der Station eingeloggten Users. Einen eigenen User nur für das Plugin lässt grandMA3 nicht zu: Getestet am 13.12.2026, die Eigenschaft `User` der Befehlszeilen ist aus Lua nicht änderbar. Deshalb bildet das Plugin die Rechtestufen selbst nach:

- Bei **jedem** Tool-Aufruf liest das Plugin die Eigenschaft *Rights* des Show-Users **„MCP“**.
- Gibt es keinen User „MCP“, gilt **View**, also nur lesen. Das Plugin legt den User nie selbst an.
- Stufen in aufsteigender Reihenfolge: **View < Playback < Presets < Program < Setup < Admin**. Bedeutung laut Handbuch (*Users and Profiles Configuration*): View = nur Views, Playback = Show abspielen, Presets = Presets updaten / Store /Merge, Program = Programmieren, Setup = Setup, Admin = alles.
- Abgelehnte Aufrufe kommen als Tool-Fehler zurück. Sie nennen die nötige Stufe, die aktuelle Stufe von „MCP“ und das Wort, das die Ablehnung ausgelöst hat.
- Der `confirm`-Schutz für gefährliche Befehle gilt **zusätzlich**.

**User anlegen und Stufe setzen** (in grandMA3, als Admin):

```
Store User "MCP"
Set User "MCP" Property "Rights" "Program"
```

oder über Menu → Settings → User Configuration. Die Stufe kann jederzeit geändert werden und gilt sofort, ohne Neustart.

### Wie ma3_command eingestuft wird

Die Einstufung steht in **einer** Tabelle im Plugin (`KW`, Abschnitt „Rechte“). Sie ist unsere Annäherung an MAs Rechte, keine Prüfung durch grandMA3.

- Text in Anführungszeichen wird ignoriert. Mehrere Befehle (`;`) werden einzeln bewertet; es gilt der höchste.
- Abkürzungen werden über die offiziellen Kurzformen aus dem Handbuch aufgelöst (`D`/`Del` → Delete, `S` → Store, `F`/`Fix` → Fixture, `R` → Reboot). Sonst gilt ein Wortanfang; passt er auf mehrere Wörter, gilt die höchste Stufe.
- **Unbekannte Wörter → Admin** (fail closed).

| Stufe | Funktionen (Auswahl) | Objekte ohne Funktion (Auswahl) |
|---|---|---|
| View | List, Version, Help, Menu, Echo, Chat, Call/Select auf Views | View, ViewButton, Display, ScreenConfiguration |
| Playback | Go/Go+/Go-, GoTo, Pause, Off, On, Toggle, Flash, Temp, Swap, Kill, Solo, Black, Top, Learn, Load, Release, Press, Fader…, Freeze, `At` nur auf Executor/Sequence/Master (Faderwert) | Sequence, Cue, Executor, Page, Master, Timecode, Timer, Sound, World, Filter, Layout |
| Presets | Update / PresetUpdate auf Presets, Store … /Merge auf Presets | – |
| Program | At, Clear…, Store, Edit, Copy, Move, Assign, Label, Insert, Delete, Remove, Cut, Paste, Update auf Cues, Record, Knockin/out, Highlight, Blind, Park, Lock, Set, Oops, Block … | Fixture, Channel, Group, Selection, Preset, Programmer, Matricks, Appearance … |
| Setup | Patch, MultiPatch, Import, Export, Cleanup, EditSetting, ReloadUI, Resync … | FixtureType, DMX-Adressen, Interface, IP, Station, Drive, Library, Root |
| Admin | Login, Logout, Lua, LuaFile, NewShow, LoadShow, SaveShow, Shutdown, Reboot, Restart, ReloadAllPlugins, Software-Update/-Wechsel, RemoteCommand, RemoteHID, Session-Befehle, SendOSC/SendMIDI/SendMVR, Variablen löschen | User, UserProfile, Plugin, Session; **Makros/Quickeys/Agenda ausführen** (Inhalt unbekannt; bearbeiten = Program) |

Sonderregeln: Wird ein Objekt mit Mindeststufe (z. B. `User`, `Plugin`, `FixtureType`) mit einer ändernden Funktion benutzt, gilt dessen Stufe, z. B. `Set User "MCP" Property "Rights" "Admin"` → Admin. Optionen wie `/Overwrite` oder `/Remove` brauchen mindestens Program. Nur Zahlen ohne Schlüsselwort gelten als Programmer-Eingabe (Program).

## Updates ohne erneuten Import (Hot-Reload, ab 0.4.0)

Der in grandMA3 importierte Code ist nur noch der Starter: Beim Start lädt er die aktuelle `ma3_mcp.lua` aus dem Plugin-Ordner (`%ProgramData%\MALightingTechnology\gma3_library\datapools\plugins\ma3_mcp`) und startet diese. Im Betrieb lädt `POST /reload` die Datei neu, ohne Import:

```powershell
.\tools\reload-plugin.ps1
```

Das Skript kopiert das Plugin in den Plugin-Ordner und ruft `/reload` mit dem Token aus `reload.token` auf. Das Token schreibt das Plugin bei jedem Start neu. `/reload` ist kein MCP-Tool, die KI kann es also nicht auslösen. Lässt sich der neue Code nicht laden (z. B. Syntaxfehler), läuft der alte weiter und das Skript zeigt den Fehler.

## Übersicht aller Tools (wie Swagger UI)

Solange das Plugin läuft:

- **http://127.0.0.1:8765/**: Übersichtsseite, die live aus der Tool-Tabelle erzeugt wird. Sie zeigt jedes Tool mit Beschreibung, Hinweisen (nur lesend / ändert Daten) und dem `inputSchema`, dazu ein Formular zum direkten Aufrufen.
- **http://127.0.0.1:8765/tools.json**: das `tools/list`-Ergebnis als JSON.
- **http://127.0.0.1:8765/coverage**: CRUD-Abdeckung (siehe oben).
- **MCP Inspector**, das übliche Entwicklungswerkzeug für MCP-Server:
  ```powershell
  npx @modelcontextprotocol/inspector
  ```
  Dort *Transport Type: Streamable HTTP* wählen, URL `http://127.0.0.1:8765/mcp` eintragen und auf *Connect* klicken.

MCP beschreibt sich selbst: Jeder Client fragt die Tools mit `tools/list` ab, samt Beschreibung und JSON-Schema. Eine eigene Dokumentation wie OpenAPI braucht es deshalb nicht. Die Übersichtsseite und der Inspector sind die Ansicht für Menschen.

## Download

Fertige Pakete stehen unter **Releases**:

| Datei | Inhalt |
|---|---|
| `ma3-mcp-plugin-<version>.zip` | das grandMA3-Plugin (`ma3_mcp/ma3_mcp.lua`, `ma3_mcp/ma3_mcp.xml`) |
| `ma3-mcp-bridge-<version>-<os>-<arch>.zip` / `.tar.gz` | die optionale stdio-Bridge für Windows, macOS (arm64/amd64) und Linux |
| `SHA256SUMS.txt` | Prüfsummen |

## Plugin installieren

1. Den Ordner `ma3_mcp` (mit `ma3_mcp.lua` und `ma3_mcp.xml`) nach
   `C:\ProgramData\MALightingTechnology\gma3_library\datapools\plugins\ma3_mcp\` kopieren
   (auf einer Konsole per USB-Stick in den Plugin-Ordner der Bibliothek).
2. In grandMA3 im Plugin-Pool ein leeres Plugin editieren → **Import** → `ma3_mcp/ma3_mcp.xml` → **Import**.
   Das ist **einmalig** nötig: Danach lädt das Plugin beim Start immer die aktuelle `ma3_mcp.lua` aus dem Ordner (siehe Hot-Reload).
3. In der Show einen User **„MCP“** anlegen und seine Rechte setzen (siehe „Rechte über den User „MCP““). Ohne ihn darf der Server nur lesen.

## Starten und Stoppen

- Starten: Plugin im Pool antippen oder `Plugin "MA3 MCP"` eingeben.
  In der Command Line History erscheint `[MA3-MCP] MCP-Server 0.6.1 laeuft: http://127.0.0.1:8765/mcp`.
- Stoppen: das Plugin noch einmal starten, oder
  ```powershell
  Invoke-RestMethod -Method Post -Uri http://127.0.0.1:8765/stop
  ```

Standard-Port ist 8765; ändern mit `SetGlobalVariable "MA3MCP_PORT" "<Port>"`.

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

## Netzwerk-Modus (Plugin auf einer Konsole, ab 0.6.0)

Standard ist **nur lokal** (127.0.0.1). Damit ein anderer Rechner (z. B. ein Laptop mit Claude) das Plugin auf einer Konsole erreicht, auf der keine zusätzliche Software installiert werden kann, schaltet man den Netzwerk-Modus ein – ohne Dateien zu bearbeiten:

| Wie | Wirkung |
|---|---|
| Plugin mit Argument starten: `Plugin "MA3 MCP" "net"` | lauscht auf allen Schnittstellen (0.0.0.0), merkt sich das in der globalen Variable `MA3MCP_BIND` (wird mit der Show gespeichert) |
| `Plugin "MA3 MCP" "net=192.168.1.5"` | nur auf dieser Adresse |
| `Plugin "MA3 MCP" "local"` | zurück auf 127.0.0.1 |
| `Plugin "MA3 MCP" "newtoken"` | neues Token erzeugen (alte Clients sind ausgesperrt) |
| `Plugin "MA3 MCP" "token"` | Adresse, Token und Claude-Code-Befehl als Meldung in grandMA3 anzeigen; der Server läuft weiter |
| `SetGlobalVariable "MA3MCP_BIND" "0.0.0.0"` | wie `net`, wirkt beim nächsten Start/Reload |
| `SetGlobalVariable "MA3MCP_PORT" "8765"` | anderer Port |
| `SetGlobalVariable "MA3MCP_ALLOW" "192.168.1.,10.0.0.7"` | nur Clients, deren IP mit einem dieser Präfixe beginnt |

Im Netzwerk-Modus ist ein **Token Pflicht**:

- Beim ersten Start wird ein zufälliges Token (48 Hex-Zeichen) erzeugt und in `network.token` im Plugin-Ordner gespeichert (geht das nicht, in der globalen Variable `MA3MCP_TOKEN`). Bei jedem Start im Netzwerk-Modus steht es in der **Command Line History** („Authorization: Bearer …“).
- **Token anzeigen:** Beim Start mit `net`, `net=…` oder `newtoken` öffnet grandMA3 eine Meldung mit URL, Token (in 8er-Gruppen zum Ablesen, eingegeben wird es ohne Bindestriche) und dem fertigen `claude mcp add`-Befehl; bis „OK“ gedrückt ist, warten Anfragen. Jederzeit erneut mit `Plugin "MA3 MCP" "token"`. Auf der Übersichtsseite gibt es zusätzlich einen Kasten „Netzwerk-Modus“ mit Token (verdeckt, Anzeigen/Kopieren), **QR-Codes** für Token und Claude-Code-Befehl (zum Abscannen mit dem Handy) und den Befehlen für Claude Code und die Bridge – aber nur, wenn die Seite über **127.0.0.1** geöffnet wird, nie für Geräte im Netz. Der QR-Code wird im Browser von einem eingebauten Encoder erzeugt (keine externen Dateien, funktioniert offline). Über MCP-Tools, `/tools.json` oder `/coverage` ist das Token nie abrufbar.
- **Von diesem Rechner (127.0.0.1) braucht es kein Token** – lokal läuft der Server ohnehin ohne Token. Ist der Server auf eine einzelne LAN-Adresse gebunden (`net=192.168.1.5`), lauscht er dafür zusätzlich auf `127.0.0.1` am selben Port. Anfragen über die LAN-Adresse brauchen das Token immer, auch vom selben Rechner.
- Jede Anfrage von einem anderen Gerät braucht den Header `Authorization: Bearer <Token>`, sonst `401` mit `WWW-Authenticate`. Der Vergleich läuft mit konstanter Laufzeit.
- Die Übersichtsseite `http://<Konsole>:8765/` und `/coverage` zeigen ohne Token eine Anmeldeseite; das Token bleibt im `sessionStorage` des Browsers und geht nur per Header raus, nie in der URL.
- `/reload` ist auch im Netzwerk-Modus nur vom eigenen Rechner erreichbar (eigener Admin-Token).
- Die Rechte des Users „MCP“ gelten unverändert.

Verbinden:

```powershell
claude mcp add --transport http ma3 http://<Konsolen-IP>:8765/mcp --header "Authorization: Bearer <Token>"
```

Bridge (Claude Desktop): `"args": ["-url", "http://<Konsolen-IP>:8765/mcp", "-token", "<Token>"]` oder Umgebungsvariable `MA3_MCP_TOKEN`.

Hinweise:

- Auf einem Windows-PC mit grandMA3 onPC fragt die Windows-Firewall beim ersten Lauschen auf einer Netzwerkadresse eventuell nach, ob grandMA3 Verbindungen annehmen darf (Port 8765/TCP). Ohne Freigabe kommen andere Rechner nicht durch.
- Getestet auf diesem PC (onPC 2.5.0.3): Bindung an die LAN-Adresse, Anfragen über die LAN-Adresse ohne Token → 401, falsches Token → 401, mit Token → 200; Bridge mit `MA3_MCP_TOKEN` → funktioniert, ohne → 401; danach zurück auf lokal. Ein Test von einem zweiten Gerät und auf einer echten Konsole steht noch aus (z. B. Übersichtsseite im Handy-Browser öffnen und das Token eingeben).

## Bridge bauen

Dafür muss Go (1.22 oder neuer) installiert sein.

```powershell
.\bridge\build.ps1
```

oder unter macOS/Linux `./bridge/build.sh`. Die Binaries landen in `dist/`:
`ma3-mcp-bridge-windows-amd64.exe`, `-darwin-arm64`, `-darwin-amd64`, `-linux-amd64`.
Die URL lässt sich mit `-url` oder der Umgebungsvariable `MA3_MCP_URL` setzen.

## Sicherheit

- Standard: Der Server lauscht **nur auf 127.0.0.1** ohne Authentifizierung – jedes Programm auf diesem Rechner kann Befehle schicken.
- Netzwerk-Modus: **unverschlüsseltes HTTP** mit Bearer-Token. Nur in einem abgeschotteten Show-Netz verwenden, nie ins Internet freigeben und nicht in fremden WLANs; wer den Verkehr mitlesen kann, sieht das Token. Mit `MA3MCP_ALLOW` auf bekannte Rechner beschränken, nach der Show `local` setzen. Bei Verdacht `newtoken`.
- Anfragen mit einem fremden `Origin`-Header werden abgelehnt (Schutz gegen DNS-Rebinding aus dem Browser).
- `ma3_command` verlangt bei gefährlichen Schlüsselwörtern `confirm=true`. Das ist eine Sicherung gegen Versehen, keine echte Rechteprüfung. Die Erkennung arbeitet mit Wortanfängen, damit auch Abkürzungen wie `Del` erfasst werden. Sie kann trotzdem nicht jede Schreibweise abdecken.
- `Cmd()` läuft synchron. Laut Handbuch kann ein fehlerhafter Befehl das System blockieren (`lua_objectfree_cmd`).
- Was der Server darf, bestimmt die Rechtestufe des Users „MCP“ in der Show (bei jedem Aufruf neu gelesen). Die Befehle selbst laufen in der Sitzung des in grandMA3 eingeloggten Users. Das Plugin legt keine User an und ändert keine Rechte.
- Passwörter und andere geheime Eigenschaften werden von den Lese-Tools nie ausgegeben und von `ma3_set_property` nicht gesetzt.

## Ordner

| Pfad | Inhalt |
|---|---|
| `plugins/ma3_mcp/` | der MCP-Server als Lua-Plugin |
| `plugins/mcp_socket_test/` | erster Machbarkeitstest (HTTP-Server im Plugin) |
| `bridge/` | stdio↔HTTP-Bridge in Go |
| `docs/analysis/` | Auswertung des Handbuchs |
| `docs/2.5/` | lokale Kopie des Handbuchs (nicht im Git) |
| `tools/` | Hilfsskripte (Hot-Reload, Coverage-Snapshot, QR-Test) |

## Branches

- `dev`: Entwicklung (Standard-Branch, hierhin gehen Pushes und Pull Requests).
- `main`: nur Releases. Ein Release ist ein Merge `dev` → `main` plus Tag `vX.Y.Z` und GitHub-Release mit den Paketen.

## Lizenz

MIT, siehe [LICENSE](LICENSE). Keine Fremdbibliotheken: Das Plugin nutzt nur, was grandMA3 mitbringt (LuaSocket, `json.lua`), der QR-Encoder auf der Übersichtsseite ist eine eigene Umsetzung, die Bridge nutzt nur die Go-Standardbibliothek.

grandMA3 ist eine Marke der MA Lighting Technology GmbH. Dieses Projekt ist kein offizielles Produkt von MA Lighting.
