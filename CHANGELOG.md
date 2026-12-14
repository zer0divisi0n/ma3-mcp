# Changelog

## 0.6.1 – 2026-12-14

Erste veröffentlichte Version.

### Plugin (MCP-Server in grandMA3)
- MCP über Streamable HTTP direkt aus dem Lua-Plugin (Port 8765), Übersichtsseite `/` und CRUD-Abdeckung `/coverage`.
- 16 Lese-Tools (Show, Patch, Fixtures, Fixture-Typen, Pools, Sequenzen, Cues, Executoren, Programmer, DMX, Systemzustand, Suche).
- 12 Schreib-Tools: `ma3_command`, `ma3_playback`, `ma3_fader`, `ma3_programmer_set`, `ma3_clear`, `ma3_object`, `ma3_cue`, `ma3_set_property`, `ma3_macro`, `ma3_assign`, `ma3_patch`, `ma3_save_show`. Alle in einer Show-Kopie getestet (`docs/test-report.md`).
- Rechte über den User „MCP“ in der Show (View … Admin), bei jedem Aufruf neu gelesen; gefährliche Aktionen nur mit `confirm=true`.
- Hot-Reload: einmal importieren, danach lädt das Plugin die aktuelle Datei aus dem Plugin-Ordner.
- Netzwerk-Modus (`Plugin "MA3 MCP" "net"`) mit Bearer-Token, Allowlist (`MA3MCP_ALLOW`), Token-Anzeige in grandMA3 (`"token"`) und auf der lokalen Übersichtsseite inkl. QR-Code; von 127.0.0.1 ohne Token.
- Neustart nach Show-Wechsel erkennt einen toten vorherigen Lauf und gibt den Port frei.

### Bewusst nicht unterstützt
- `Store View` (öffnet in grandMA3 einen Dialog und blockiert das Plugin).
- Fixtures anlegen/löschen (über die Lua-API ohne Patch-Menü nicht zuverlässig) – geht im Patch-Menü.
- Oops (Wirkung nicht vorhersagbar).

### Bridge
- stdio↔HTTP-Bridge in Go für Clients ohne HTTP-Transport, mit `-token` / `MA3_MCP_TOKEN`.
