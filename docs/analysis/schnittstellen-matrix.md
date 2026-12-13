# grandMA3 2.5 – Schnittstellen-Matrix für externe Steuerung

Quelle: grandMA3 User Manual 2.5, lokal gespeichert in `docs/2.5/` (1574 Seiten).
Dateinamen in Klammern bzw. Fußnoten verweisen auf `docs/2.5/<name>.html`.
Aussagen, die nicht wörtlich im Handbuch stehen, sondern aus mehreren Stellen geschlossen wurden, sind mit **(abgeleitet)** markiert.

Ziel: herausfinden, über welche Verbindung externe Software (z. B. ein MCP-Server) die meisten Funktionen von grandMA3 onPC ansprechen kann.

> **Wichtig vorab:** Das 2.5-Handbuch erwähnt **Telnet nirgends** (0 Treffer in allen 1574 Seiten). Ein Telnet-/Remote-Login-Zugang zur Befehlszeile ist in dieser Version also nicht dokumentiert. Der dokumentierte Weg zur Befehlszeile von außen ist **OSC mit der Adresse `/cmd`**.

---

## 1. Gefundene Protokolle und Schnittstellen

| Protokoll | Richtung | Was es ist / was es kann | Aktivieren in MA3 | Quelle |
|---|---|---|---|---|
| **OSC** (Open Sound Control) | In + Out | Netzwerkprotokoll (UDP oder TCP, Standard-Port 8000). Eingehend: Fader/Encoder/Keys von Executors, Playback von Pool-Objekten (Sequenzen, Masters, Gruppen, Presets, Plugins, Timer …) und über `/cmd,s,<Befehl>` **„die gesamte Befehlszeile“**. Ausgehend: `SendOSC`-Befehl, gesendete Befehlszeilen und *Object Playback Feedback* (Key gedrückt, Faderwert, ausgelöste Cue). | Menu → In & Out → OSC: *Enable Input/Output*, pro Zeile *Receive*, *Send*, *Receive Command*, *Send Command*, Port, Mode (UDP/TCP), Prefix | `remote_inputs_osc`, `osc_advanced_examples`, `keyword_sendosc`, `keyword_osc`, `network_design_protocols` |
| **Lua / Plugins** (Object-Free API + Object API) | intern (In + Out über andere Kanäle) | Skriptsprache in der Software; 133 dokumentierte Object-Free-Funktionen und 19 Object-API-Funktionen: Befehle ausführen mit Rückgabewert (`Cmd`), Objektbaum lesen/schreiben (`ShowData`, `ObjectList`, `Get`, `Set`, `Children`), Patch (`Patch`, `AddFixtures`), DMX lesen (`GetDMXValue`), Änderungen beobachten (`HookObjectChange`), Export/Import (JSON/CSV/XML). Lua-Socket- und Dateisystem-Bibliotheken sind enthalten (Versionsnummern zeigt der `Version`-Befehl). Lua ist **kein Netzwerkprotokoll**: externe Software erreicht es nur über einen Träger, z. B. OSC `/cmd` + `Lua "…"` oder ein Plugin. | Plugin-Pool (Plugins anlegen) oder Befehl `Lua "<Code>"`; Dateien in `gma3_library/datapools/plugins`, neu laden mit `ReloadAllPlugins` | `plugins`, `keyword_lua`, `lua_objectfree`, `lua_object`, `lua_objectfree_cmd`, `lua_objectfree_hookobjectchange`, `keyword_version`, `rn_otherenhancements-2-5` |
| **Web Remote** | In + Out (Bild) | Browser-Fernbedienung (HTTP Port 80, Websocket Port 8080). Zeigt Bildschirm 1 und Encoder-Leiste wie onPC; alle Fenster/Views nutzbar, Befehlszeile kann mit der Host-Befehlszeile gekoppelt werden. Login per URL `?user=…&password=…`. Für Menschen gedacht; **keine dokumentierte maschinenlesbare API**. | Network Menu bzw. Station Control → *Web Remote* On; onPC bis 5 gleichzeitige Verbindungen | `network_webremote`, `network_station_control`, `network_design_protocols` |
| **MIDI Remotes** (Note / CC) | In (+ Out über `SendMIDI`) | MIDI-Noten oder Control Changes lösen einen Key oder Fader eines Ziels aus (World, Sequence, Macro, Group, Plugin, View, Master). Ausgang: `SendMIDI` (Note, Control, Program). Auf onPC auch mit USB-MIDI-Geräten von Fremdherstellern. | Menu → In & Out → MIDI Remotes; *MIDI Data Mode* in Connector Configuration; onPC: Settings → onPC Settings → MIDI In/Out Device | `remote_inputs_midi`, `keyword_remote`, `keyword_sendmidi`, `remote_inputs` |
| **MSC** (MIDI Show Control) | In + Out | Standardisierte Showsteuerung über 5-pol. MIDI: Go, Stop (Pause), Resume, Timed_Go, Set (Fader), Fire (Makro 1–127, nur Eingang), Go_Off. Läuft unter dem User-Profil *Remote*. MSC über Ethernet wird nicht unterstützt. | Menu → In & Out → MSC (*Enable Input/Output*, Device/Group, Executor Mapping) | `remote_inputs_msc`, `rn_features-2-4` |
| **DMX Remotes** (DMX-In, auch über Art-Net/sACN) | In | DMX-Kanal (8/16/24 bit) löst Key oder Fader eines Ziels aus, gleiche Ziele wie bei MIDI. Art-Net/sACN liefern zusätzlich den DMX-Ausgang (Out). | Menu → In & Out → DMX Remotes; Ports in Connector Configuration | `remote_inputs_dmx`, `dmx`, `dmx_ethernet_artnet`, `dmx_ethernet_sacn` |
| **DC Remotes** (Kontakteingang) | In | 7 analoge bzw. Kontakt-Eingänge an Konsole, onPC Command Wing oder I/O Node. Beim onPC Command Wing nur Ein/Aus, kein Fade. | Menu → In & Out → DC Remotes; *DC Start* in Connector Configuration | `remote_inputs_dc`, `fs_connect_dc_remote_in` |
| **Timecode** (SMPTE/LTC, MTC, ArtTimeCode) | In + Out | Zeitquelle für Timecode-Slots und Timecode-Shows. LTC und MTC können auch gesendet werden. | Connector Configuration: *SMPTE Mode*, *MIDI TC Mode*; Timecode-Slot-Einstellungen | `timecode_external_connections`, `timecode_slots`, `keyword_timecode` |
| **PSN** (PosiStageNet) | In | Tracking-Positionsdaten (3D) für Tracker- bzw. Marker-Fixtures. | Menu → In & Out → PSN | `remote_inputs_psn` |
| **MVR-xchange** | In + Out | Austausch von MVR-Dateien (Rig/Patch-Daten) über das Netzwerk (TCP 42424). | Menu → In & Out → MVR (*Enable*) | `remote_inputs_mvr`, `network_design_protocols` |
| **SFTP** | In + Out (Dateien) | Dateizugriff (Port 22, Benutzer und Passwort `madata`) auf `gma3_library` (Exporte, Showfiles, Screenshots). Im Handbuch für **Konsolen** beschrieben; bei onPC liegen die Dateien ohnehin auf dem PC **(abgeleitet)**. | Station Control → *SFTP Access* bzw. `Set Root "MANetSocket" Property "EnableSFTP"` | `fm_sftp`, `network_station_control`, `fm_folder_structure` |
| **MA-Net3 / RemoteCommand / RemoteHID** | MA-intern | Proprietäres Session-Protokoll zwischen MA-Stationen (UDP Multicast 30020). `RemoteCommand` schickt Befehle an andere MA-Stationen, `RemoteHID` steuert Maus/Tastatur einer anderen Station. **Für Fremdsoftware nicht offen dokumentiert**, deshalb nicht in der Matrix. | Network Menu (Session, Remote HID) | `network_design_protocols`, `keyword_remotecommand`, `comad_remotehid` |

---

## 2. Funktionsmatrix

**Legende:** ✅ = vollständig/direkt · ◐ = teilweise oder indirekt (siehe Fußnote) · ❌ = nicht möglich bzw. nicht dokumentiert

Hinweis zu den **Trigger-Protokollen** (MIDI, DMX, DC, MSC): Mit dem Ziel *Macro* oder *Plugin* können sie indirekt alles auslösen, was vorher als Makro oder Plugin gespeichert wurde. Das zählt nur in Zeile 1 bzw. 9, nicht überall. Für freie, nicht vorbereitete Aktionen taugen sie nicht.

| # | Funktionsbereich | OSC | Lua/Plugin | Web Remote | MIDI | MSC | DMX-Remote / Art-Net / sACN | DC-Remote | Timecode (LTC/MTC/ArtTC) | PSN | MVR-xchange | SFTP |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 1 | Beliebigen Befehlszeilen-Befehl ausführen | ✅ [^cmd] | ✅ [^luacmd] | ✅ [^web] | ◐ [^macro] | ◐ [^mscfire] | ◐ [^macro] | ◐ [^macro] | ◐ [^tcev] | ❌ | ❌ | ❌ |
| 2 | Lua-Code ausführen / Plugins aufrufen | ✅ [^osclua] | ✅ [^plugins] | ✅ [^web] | ◐ [^target] | ❌ | ◐ [^target] | ◐ [^target] | ❌ | ❌ | ❌ | ◐ [^sftplua] |
| 3 | Showdaten / Objektbaum **lesen** | ❌ [^noreturn] | ✅ [^luaread] | ◐ [^webvisual] | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ◐ [^sftpexp] |
| 4 | Fixtures patchen | ✅ [^oscpatch] | ✅ [^luapatch] | ✅ [^web] | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ◐ [^mvr] | ❌ |
| 5 | Cues & Sequenzen anlegen/bearbeiten (Store, Edit, Update) | ✅ [^oscstore] | ✅ [^luacmd] | ✅ [^web] | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| 6 | Playback-Steuerung (Go/Pause/Fader/Keys/Encoder von Executors) | ✅ [^oscexec] | ✅ [^luafader] | ✅ [^web] | ✅ [^remote] | ✅ [^msccmd] | ✅ [^remote] | ◐ [^dc] | ◐ [^tcshow] | ❌ | ❌ | ❌ |
| 7 | Programmer: Selektion & Attributwerte (z. B. `Fixture 1 At 75`) | ✅ [^cmd] | ✅ [^luaprog] | ✅ [^web] | ◐ [^keyfn] | ❌ | ◐ [^keyfn] | ◐ [^keyfn] | ❌ | ◐ [^psn] | ❌ | ❌ |
| 8 | Presets / Gruppen / Worlds aufrufen | ✅ [^oscpool] | ✅ [^luacmd] | ✅ [^web] | ◐ [^targetlist] | ❌ | ◐ [^targetlist] | ◐ [^targetlist] | ❌ | ❌ | ❌ | ❌ |
| 9 | Makros / Plugins starten | ✅ [^oscpool] | ✅ [^plugins] | ✅ [^web] | ✅ [^remote] | ◐ [^mscfire] | ✅ [^remote] | ✅ [^remote] | ◐ [^tcev] | ❌ | ❌ | ❌ |
| 10 | Rückmeldung Playback-Zustand (Faderwert, Key, ausgelöste Cue) | ✅ [^oscfb] | ✅ [^luastate] | ◐ [^webvisual] | ◐ [^midiout] | ◐ [^mscout] | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| 11 | Rückgabe von Befehlen (OK / Syntax Error / Illegal Command) | ❌ [^noreturn] | ✅ [^luacmd] | ◐ [^webvisual] | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| 12 | DMX-Ausgangswerte lesen | ❌ | ✅ [^luadmx] | ◐ [^webvisual] | ❌ | ❌ | ◐ [^dmxout] | ❌ | ❌ | ❌ | ❌ | ❌ |
| 13 | Timecode (Shows starten/stoppen, externe Zeit) | ✅ [^osctc] | ✅ [^luacmd] | ✅ [^web] | ◐ [^mtc] | ❌ | ❌ | ❌ | ✅ [^tc] | ❌ | ❌ | ❌ |
| 14 | Showfile-Verwaltung (SaveShow/LoadShow/NewShow) | ✅ [^oscshow] | ✅ [^luashow] | ✅ [^web] | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ◐ [^mvr] | ◐ [^sftpshow] |
| 15 | Import/Export von Objekten (XML/JSON/CSV) | ✅ [^oscshow] | ✅ [^luaexp] | ✅ [^web] | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ◐ [^mvr] | ✅ [^sftpexp] |
| 16 | Benutzer / Login / Rechte | ✅ [^osclogin] | ✅ [^luauser] | ✅ [^weblogin] | ❌ | ◐ [^mscuser] | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| 17 | Andere MA-Stationen / Session steuern | ✅ [^oscremote] | ✅ [^luacmd] | ✅ [^web] | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| 18 | Externe Geräte ansteuern (Ausgang) | ✅ [^sendosc] | ✅ [^luaout] | ❌ | ✅ [^sendmidi] | ✅ [^mscout] | ✅ [^dmxout] | ❌ | ✅ [^tc] | ❌ | ✅ [^mvr] | ❌ |
| 19 | Views / Bildschirm / Fenster | ✅ [^oscpool] | ✅ [^luaui] | ✅ [^web] | ✅ [^targetlist] | ❌ | ✅ [^targetlist] | ✅ [^targetlist] | ❌ | ❌ | ❌ | ◐ [^screenshot] |

### Punktestand (✅ = 1, ◐ = 0,5; 19 Funktionsbereiche)

| Rang | Schnittstelle | ✅ | ◐ | Punkte | Bemerkung |
|---|---|---|---|---|---|
| 1 | **Lua / Plugin-API** | 19 | 0 | **19,0** | Volle Abdeckung, aber nur **innerhalb** der Software; braucht einen Träger nach außen |
| 2 | **OSC** | 16 | 0 | **16,0** | Beste **externe** Netzwerkschnittstelle; Lücken nur beim *Lesen* bzw. bei Rückgaben |
| 2 | Web Remote | 14 | 4 | 16,0 | Gleiche Punktzahl wie OSC, aber nur als Bildschirm für Menschen; keine API, deshalb für Software hinter OSC |
| 4 | MIDI (Note/CC) | 4 | 6 | 7,0 | Nur Trigger + `SendMIDI` |
| 5 | DMX-Remote / Art-Net / sACN | 4 | 5 | 6,5 | Nur Trigger + DMX-Ausgang |
| 6 | DC-Remote | 2 | 5 | 4,5 | Hardware nötig (Wing/I/O Node), 7 Eingänge |
| 7 | MSC | 2 | 4 | 4,0 | Nur Cue-Steuerung, über 5-pol. MIDI |
| 8 | Timecode | 2 | 3 | 3,5 | Nur Zeitsteuerung |
| 9 | SFTP | 1 | 4 | 3,0 | Nur Dateien |
| 10 | MVR-xchange | 1 | 3 | 2,5 | Nur Rig-/Patch-Dateien |
| 11 | PSN | 0 | 1 | 0,5 | Nur Positionsdaten |

---

## 3. Ergebnis und Empfehlung für einen MCP-Server

### Welche Verbindung deckt die meisten Funktionen ab?

- **Von außen per Netzwerk erreichbar und maschinenlesbar: OSC.** Über `/cmd` erreicht OSC laut Handbuch „the entirety of the grandMA3 command line“ (`remote_inputs_osc`). Damit sind alle 358 dokumentierten Befehle (`keyword_*`-Seiten) nutzbar: Patch, Store, Edit, SaveShow, LogIn, Timecode, Export … – und über den Befehl `Lua "…"` sogar beliebiger Lua-Code **(abgeleitet)**. Dazu kommen direkte Executor-Adressen (`/Page1/Fader201`, `/Key101`, `/Encoder201`) und Playback-Feedback als Push-Nachrichten.
- **Funktional am vollständigsten: die Lua-API.** Sie ist die einzige Schnittstelle, die Daten strukturiert **lesen** kann (Objektbaum, Patch, DMX-Werte, Zustände) und Befehle mit Rückgabewert ausführt. Sie läuft aber in der Software selbst und ist kein Netzwerkprotokoll.
- **Web Remote** kann fast alles, aber nur als Bild der Bedienoberfläche. Für einen MCP-Server ist es keine sinnvolle API.
- MIDI, MSC, DMX, DC, Timecode, PSN, MVR und SFTP sind **Spezialkanäle** (Trigger, Zeit, Position, Dateien) und decken jeweils nur einen kleinen Ausschnitt ab.

### Beste Kombination für einen MCP-Server

1. **Schreiben/Ausführen: OSC `/cmd`** (TCP für zuverlässige Zustellung, Port frei wählbar, Standard 8000). Jeder Befehl der Befehlszeile ist so von außen auslösbar.
2. **Lesen und Rückmeldung: ein eigenes Lua-Plugin auf der onPC**, das
   - per OSC `/cmd,s,Plugin "MCP-Bridge" …` oder `Lua "…"` aufgerufen wird **(abgeleitet)**,
   - Daten mit der Object-API liest (`ShowData()`, `ObjectList()`, `Get()`, `Children()`, `GetExecutor()`, `GetDMXValue()`),
   - Befehle über `Cmd()` mit Rückgabe ausführt (`OK` / `Syntax Error` / `Illegal Command`),
   - Ergebnisse zurückschickt – dokumentiert per `SendOSC` aus `Cmd()` **(abgeleitet)**, alternativ über die mitgelieferte Lua-Socket-Bibliothek (im Handbuch nur über die Versionsanzeige erwähnt, keine API-Doku – **abgeleitet/ungetestet**) oder als Datei (`ExportJson`) im Dateisystem des onPC-Rechners,
   - Änderungen mit `HookObjectChange()` beobachtet und als Push-Ereignisse weitergibt.
3. **Zusätzlich passiv: OSC *Object Playback Feedback*** (Faderwerte, Key-Events, ausgelöste Cue mit Sequenz- und Cue-Namen), ganz ohne Plugin.
4. **Optional:** Dateizugriff direkt auf das `gma3_library`-Verzeichnis (bei onPC lokal; bei Konsolen über SFTP), z. B. für Exporte und Showfiles.

### Wichtige Einschränkungen

- **Keine Authentifizierung bei OSC:** Laut Handbuch gibt es nur Interface/IP, Port, Prefix und die Schalter *Receive Command*/*Send Command* (`remote_inputs_osc`). Wer das Netzwerk erreicht, kann bei aktivem *Receive Command* jeden Befehl ausführen. → Nur in einem abgeschotteten Netzwerk bzw. auf localhost nutzen. Unter welchem User OSC-Befehle laufen, steht nicht im Handbuch. Für MSC und Web Remote ist es der User *Remote*, dessen Standardrechte in 2.5 auf *Presets* gesenkt wurden (`rn_changes-2-5`).
- **Kein Rückkanal für Befehlsergebnisse über OSC:** *Send Command* schickt nur ausgeführte Befehle weiter, keine Ausgaben. Lesezugriff gibt es nur über Lua.
- **OSC-Details:** Keine OSC-Bundles. Die nummerierten Objektadressen (z. B. `/13.13.1.6.X`) können sich zwischen Softwareversionen ändern. In 2.5 wurde das Trennzeichen zwischen Sequenzname und Cue-Nummer im Feedback auf `;` geändert (`rn_changes-2-5`). Adressnamen sind case-sensitiv (`keyword_sendosc`).
- **Lua:** `Cmd()` läuft synchron und kann bei fehlerhaften Befehlen das System blockieren (`lua_objectfree_cmd`). MA bietet keinen Support für Plugins; Plugins müssen bei Versionswechseln eventuell angepasst werden (`plugins`). In 2.5 wurde Lua auf **5.5.0** aktualisiert, die Plugins-Seite nennt noch 5.4.8 (`rn_otherenhancements-2-5`).
- **Web Remote:** Max. 5 Verbindungen auf onPC; Admin-, Guest- und 3D-User können sich nicht anmelden; das Passwort steht im Klartext in der URL (`network_webremote`).
- **onPC-Hardware:** DC-Remote, LTC und 5-pol. MIDI/MSC brauchen eine onPC Command Wing (XT) oder einen I/O Node (`fs_connect_dc_remote_in`, `fs_connect_smpte_ltc`, `fs_connect_midi`). MIDI per USB-Gerät geht nur mit der onPC-Software (`remote_inputs_midi`). OSC, Lua, Web Remote und Art-Net/sACN brauchen keine Zusatzhardware **(abgeleitet)**.
- **Kein Telnet** im 2.5-Handbuch dokumentiert.

---

## Fußnoten

[^cmd]: `remote_inputs_osc` – „The entirety of the grandMA3 command line can be accessed via OSC by using the "/cmd" OSC Address“; Voraussetzung *Receive Command* = Yes. Beispiel `"/cmd,s,Fixture 1 At 75"`.
[^luacmd]: `lua_objectfree_cmd` – `Cmd()` führt beliebige Befehle aus und gibt „OK“, „Syntax Error“ oder „Illegal Command“ zurück; außerdem `CmdIndirect`, `CmdIndirectWait`.
[^web]: `network_webremote` – Bildschirm 1 inkl. Befehlszeile, „Any window or view that can be created on a console or onPC can be used in the remote“; Befehle laufen auf der Host-Station mit den Rechten des eingeloggten Users.
[^macro]: `keyword_remote`, `remote_inputs` – Ziele: „World, Sequence, Macro, Group, Plugin, View, Master“. Nur vorher gespeicherte Makros, keine freien Befehle.
[^mscfire]: `remote_inputs_msc` – „Fire (07): … trigger macros … Only macro 1 to 127“, nur als Eingang implementiert.
[^tcev]: `timecode_events`, `timecode_tracks` – Timecode-Shows lösen aufgezeichnete Events aus; das Auslösen von Makros als Event ist **(abgeleitet)**.
[^osclua]: Kombination aus `remote_inputs_osc` (`/cmd`) und `keyword_lua` (`Lua "<Code>"`) bzw. Plugin-Pool-Playback über OSC (Plugins stehen in der Liste der OSC-steuerbaren Pool-Objekte) – **(abgeleitet)**.
[^plugins]: `plugins` – „Lua code can be executed from plugins or directly in the command line using the Lua keyword.“
[^target]: `keyword_remote` – *Plugin* ist ein gültiges Remote-Ziel; nur vorbereitete Plugins.
[^sftplua]: `plugins`, `fm_sftp` – Plugin-Dateien in `gma3_library/datapools/plugins` können per Datei abgelegt und mit `ReloadAllPlugins` geladen werden (das Laden braucht einen Befehl) – **(abgeleitet)**.
[^noreturn]: `remote_inputs_osc` – *Send Command* sendet nur Befehle, *Send* nur Playback-Daten; eine Rückgabe von Befehlsausgaben (z. B. `List`) per OSC ist nicht dokumentiert.
[^luaread]: `lua_objectfree_showdata`, `lua_objectfree_objectlist`, `lua_object_get`, `lua_object_children`, `lua_object_dump`, `lua_objectfree_getapidescriptor`.
[^webvisual]: `network_webremote` – Informationen sind sichtbar (Fenster, Befehlszeilen-Historie, DMX-Sheet), aber nur als Bild, nicht maschinenlesbar.
[^sftpexp]: `fm_sftp` – Zugriff auf `gma3_library` („contains exported objects, including screenshots“). Dokumentiert für Konsolen; bei onPC lokales Dateisystem **(abgeleitet)**.
[^oscpatch]: `remote_inputs_osc` – Beispiel `SendOSC 1 "/cmd,s,Patch Fixture 1 3.42"`.
[^luapatch]: `lua_objectfree_patch`, `lua_objectfree_addfixtures`, `lua_objectfree_createmultipatch`, `lua_objectfree_checkdmxcollision`.
[^mvr]: `remote_inputs_mvr` – Austausch von MVR-Dateien (Rig/Patch) zwischen Stationen; die Übernahme in den Patch per MVR-Import ist **(abgeleitet)**.
[^oscstore]: `keyword_sendosc` – Beispiel `SendOSC 1 "/cmd,s,Store Cue 1"`.
[^oscexec]: `osc_advanced_examples` – `/PageY/FaderX`, `/EncoderX`, `/KeyX` (inkl. DataPool), Fade-Zeit möglich (`"/Page1/Fader201,ii,100,5"`, `keyword_sendosc`).
[^luafader]: `lua_object_setfader`, `lua_objectfree_getexecutor`, plus `Cmd("Go+ …")`.
[^remote]: `remote_inputs`, `keyword_remote` – *Fader*/*Key* eines Ziels (Sequence, Master, Macro, Plugin …), Trigger-Schwellen, Bereichsskalierung.
[^msccmd]: `remote_inputs_msc` – Go, Stop, Resume, Timed_Go, Set (Fader), Go_Off.
[^dc]: `remote_inputs_dc`, `remote_inputs` – 7 Signale je Gerät; onPC-Produkte „can switch on and off but do not fade“.
[^tcshow]: `timecode` – automatisierte Wiedergabe aufgezeichneter Events, keine freie Steuerung.
[^luaprog]: `lua_objectfree_selection`, `lua_objectfree_selectionfirst`, `lua_objectfree_programmer`, `lua_objectfree_programmerpart`, plus `Cmd()`.
[^keyfn]: `keyword_remote` – Key-Funktionen wie „Fix, Select, SelFix“ sind wählbar; freie Attributwerte sind nicht möglich.
[^psn]: `remote_inputs_psn` – Positionsdaten für Tracker-/Marker-Fixtures (MapX/Y/Z, Merge Mode, DMX Priority).
[^oscpool]: `remote_inputs_osc` – OSC-steuerbare Pool-Objekte: Sequences, Masters, Groups, Presets, Sounds, Worlds, Plugins, Screen Configuration, Timers (Adresse `/13.13.1.6.X` usw.); zusätzlich `/cmd` (z. B. `Go Macro 1`) **(abgeleitet)**.
[^targetlist]: `keyword_remote` – Ziele World, Group, View, Master sind direkt möglich, Presets nicht.
[^oscfb]: `remote_inputs_osc`, `osc_advanced_examples` – *Object Playback Feedback*: z. B. `/13.13.1.6.1,sis,Flash,1,Strobe 1 Cue 1`, `/13.12.1.1,si,Black,1`. Nur ereignisbasiert (bei Aktionen), keine Abfrage.
[^luastate]: `lua_objectfree_hookobjectchange`, `lua_objectfree_getcurrentcue`, `lua_object_hasactiveplayback`, `lua_object_getfadertext`.
[^midiout]: `keyword_sendmidi` – MIDI-Ausgang nur über explizite Befehle/Makros; automatisches Zustands-Feedback ist nicht dokumentiert.
[^mscout]: `remote_inputs_msc` – *Enable Output*, Output Executor, Send To Group/Device/All; Fire nur als Eingang.
[^luadmx]: `lua_objectfree_getdmxvalue`, `lua_objectfree_getdmxuniverse`.
[^dmxout]: `dmx`, `dmx_ethernet_artnet_transmit`, `dmx_ethernet_sacn` – DMX-Ausgang über Art-Net/sACN; ein externer Empfänger kann die Werte mitlesen **(abgeleitet)**.
[^osctc]: `keyword_timecode`, `keyword_timecodeslot` über `/cmd` – **(abgeleitet)**.
[^mtc]: `timecode_external_connections` – MIDI-Timecode (MTC) In/Out über den MIDI-Port.
[^tc]: `timecode_external_connections` – Empfang von SMPTE/LTC, MTC, ArtTimeCode; Senden von LTC und MTC.
[^oscshow]: `keyword_saveshow`, `keyword_loadshow`, `keyword_newshow`, `keyword_export`, `keyword_import` über `/cmd` – **(abgeleitet)**.
[^luashow]: `lua_objectfree_getshowfilestatus`, `lua_objectfree_needshowsave`, plus `Cmd("SaveShow")`.
[^sftpshow]: `fm_sftp`, `fm_folder_structure` – Showfiles kopieren; Laden braucht einen Befehl.
[^luaexp]: `lua_objectfree_exportjson`, `lua_objectfree_exportcsv`, `lua_objectfree_import`, `lua_object_export`, `lua_object_import`.
[^osclogin]: `keyword_login` über `/cmd` – **(abgeleitet)**.
[^luauser]: `lua_objectfree_currentuser`, `lua_objectfree_currentprofile`.
[^weblogin]: `network_webremote` – Login per URL `http://[IP]:8080/?user=…&password=…`; Admin/Guest/3D ausgeschlossen.
[^mscuser]: `remote_inputs_msc` – MSC nutzt fest das User-Profil *Remote*.
[^oscremote]: `keyword_remotecommand` über `/cmd` (`RemoteCommand IP … "…"`) – **(abgeleitet)**.
[^sendosc]: `keyword_sendosc` – `SendOSC [ID] "/Adresse,Typ,Wert"`, Typen i, f, b, s, T, F, N, I, t.
[^luaout]: `Cmd("SendOSC …")` / `Cmd("SendMIDI …")` aus Lua; Lua-Sockets laut `keyword_version` vorhanden – **(abgeleitet)**.
[^sendmidi]: `keyword_sendmidi` – Note, Control, Program.
[^luaui]: `lua_objectfree_getdisplaybyindex`, `lua_objectfree_getfocusdisplay`, `lua_objectfree_messagebox`, `lua_objectfree_getscreencontent`.
[^screenshot]: `fm_sftp`, `screenshot` – Screenshots liegen in `gma3_library` und sind per Datei abrufbar.
