# Testbericht Schreib-Tools (0.5.0)

Stand 14.12.2026, grandMA3 onPC 2.5.0.3, Show-Kopie „MCP-Test“ (nie gespeichert). Testobjekte auf freien Nummern 990–992, danach gelöscht; Aufräumen per `ma3_list_pool` (985–999 in Sequences, Groups, Macros, Pages, Appearances, Presets/1, Presets/4, Timecodes, Timers, Worlds, Filters, MAtricks, Layouts, Views leer) nachgewiesen. Bestehende Objekte (Sequenz 2, Executor 201/109, Fixture 101) danach wieder im Ausgangszustand.

Rechte: zuerst User „MCP“ = Playback (alle Tools darüber korrekt abgelehnt), dann Admin.

| Tool | Aktion / Parameter | Getestet | Ergebnis |
|---|---|---|---|
| ma3_playback | go (Sequenz, Executor mit page) | ja | OK, Cue wechselt |
| | go_back | ja | OK |
| | goto + cue + fade | ja | OK |
| | top (+ fade) | ja | OK (Top startet eine ausgeschaltete Sequenz) |
| | pause, on, off, kill | ja | OK |
| | goto ohne cue, fade bei go, Executor ohne Objekt | ja | abgelehnt |
| ma3_fader | Master (+ fade) | ja | OK |
| | X, Temp, Rate, Speed, Time | ja | OK nach Fix (Objekt-API SetFader) |
| | fade bei Nicht-Master, Wert > 100 | ja | abgelehnt |
| ma3_programmer_set | fixtures {from,to} + value | ja | OK |
| | group + attribute + value | ja | OK |
| | group (Name) + preset | ja | OK |
| ma3_clear | clear, selection, active, all | ja | OK |
| ma3_object | store / label / copy / move / delete: Sequence, Group, Preset, Macro, Page, Appearance, Timecode, Timer, World, Filter, MAtricks, Layout | ja | OK; Kopie heißt „Name#2“ |
| | View: copy / label / move / delete | ja | OK |
| | View: store | ja | Dialog blockiert grandMA3 → jetzt abgelehnt |
| | store option merge / overwrite (+confirm) / remove | ja | OK; ohne Option auf belegtem Platz abgelehnt; overwrite ohne confirm abgelehnt |
| | copy auf belegtes Ziel ohne option | ja | abgelehnt |
| ma3_cue | store (+ name), store merge/overwrite/remove | ja | OK |
| | update | ja | OK |
| | label | ja | OK nach Fix (Adresse „Sequence n Cue m“) |
| | delete (ohne / mit confirm) | ja | abgelehnt / OK |
| | timing fade, out_fade, delay, out_delay | ja | OK (in Part 0 nachgelesen) |
| | trigger trig_type (Follow, Time) + trig_time | ja | OK |
| ma3_set_property | Text, Zahl, boolean | ja | OK |
| | Passwort-Eigenschaft | ja | abgelehnt |
| ma3_macro | anlegen mit Zeilen, replace (+confirm) | ja | OK, Zeilen nachgelesen |
| ma3_assign | Sequenz → Executor (page) | ja | OK |
| | Appearance → Gruppe | ja | OK |
| | unassign Executor | ja | OK nach Fix (Delete Page p.e) |
| | Executor auf aktueller Page (ohne page) | nein | bewusst nicht, um die echte Page nicht zu ändern; gleicher Codepfad wie mit page |
| ma3_patch | label | ja | OK, zurückbenannt |
| | address (mit/ohne confirm), unpatch (+confirm), wieder patchen | ja | OK, Fixture 101 wieder auf 3.001 |
| | ungültige Adresse, unbekannte FID | ja | abgelehnt |
| | add (AddFixtures) / delete | ja, verworfen | AddFixtures außerhalb des Patch-Menüs legte Test-Fixtures 9990/9991 **ohne Typ und Mode** an; `Delete Fixture n` („OK“ bzw. „Object not found“) und `Object:Delete` entfernten sie nicht → beide Aktionen wieder entfernt, Anlegen/Löschen nur im Patch-Menü |
| ma3_save_show | ohne confirm | ja | abgelehnt |
| | ohne User „MCP“ (View) | ja | abgelehnt („braucht Admin“) |
| | Speichern (ohne name) | ja, vom Nutzer über die Übersichtsseite | `MCP-Test.show` am 14.12. 01:34 UTC aktualisiert, `unsaved_changes` danach false; Original-Shows unverändert (Zeitstempel Oktober) |
| | Speichern unter neuem Namen (`name`) | nein | keine `MCP-SaveTest.show` vorhanden; mein Testlauf wartete auf Freigabe in Claude Code. Ohne lesbaren Showordner lehnt das Tool ab |
| | echt speichern | nein | Vorgabe „nie speichern“ |

## Gefundene und behobene Fehler

- Rückmeldung zeigte den alten Zustand → nach jedem Befehl 0,2 s an grandMA3 abgeben.
- `Label Cue 1 Sequence 990` benannte die Sequenz um → Cue-Adresse „Sequence n Cue m“.
- `Assign Off <Obj> At Page p.e` meldet OK ohne Wirkung → Executor leeren mit `Delete Page p.e`.
- `FaderTemp/FaderX/... Page p.e At v` bewegte den Master → andere Fader über `SetFader`.
- `Store View n` öffnet einen Dialog und blockiert das Plugin bis zur Bedienung → store für View abgelehnt.
- `Oops` per Cmd() ohne sichtbare Wirkung, Ziel nicht lesbar → `ma3_oops` entfernt.
