# Lese-Inventar grandMA3 2.5 → MCP-Tools

Stand: Plugin 0.4.0, 14.12.2026, alle Tools gegen die Show „MCP-Test“ getestet. Quellen: Handbuchseiten `lua_objectfree_*` und `lua_object_*` (docs/2.5) sowie der Objektbaum der laufenden Show (gelesen mit `ma3_get_object`, `all_properties`).

Alle Tools sind nur lesend (Mindeststufe View, `readOnlyHint`), rufen kein `Cmd()` auf und ändern weder Selection noch Programmer.

| Bereich | API / Ort im Objektbaum | Tool | Priorität | Status |
|---|---|---|---|---|
| System, Version, Host | `Version()`, `HostOS()`, `HostType()`, `Root/MAnetSocket` | `ma3_info`, `ma3_system_state` (overview) | hoch | ✓ |
| Showfile-Status | `GetShowFileStatus()`, `NeedShowSave()`, `MAnetSocket.ShowFile` | `ma3_info`, `ma3_system_state` | hoch | ✓ |
| Pools (Liste) | `DataPool()`, `CurrentProfile()`, `ShowData()` Kinder | `ma3_list_pool` | hoch | ✓ |
| Pool-Eintrag (Details) | Objekt-API, `PropertyCount/PropertyName` | `ma3_get_pool_item` | hoch | ✓ |
| Preset-Werte | `GetPresetData(handle, false, true)`, Attribut per `GetAttributeByUIChannel` | `ma3_get_pool_item` (Preset): Fixture, Attribut, Wert, Phaser-Steps | hoch | ✓ |
| Gruppen-Inhalt | Eigenschaft `SelectionData` (Patch-Index + Grid), `GetSubfixture()`, `Parent()` | `ma3_get_pool_item` (Group): FID/CID bzw. übergeordnete FID bei Zellen, Grid-Position | hoch | ✓ |
| Makro-Zeilen | `Macro/MacroLine` (Command, Wait, Enabled) | `ma3_get_pool_item` (Macro) | hoch | ✓ |
| Sequenz, Cues | `Sequence/Cue/Part`, `CurrentCue`, `HasActivePlayback()` | `ma3_get_sequence` | hoch | ✓ |
| Cue-Details und -Inhalt | Part-Eigenschaften, Recipes (Kinder der Parts) | `ma3_get_cue` | hoch | ✓ |
| Executors einer Page | `DataPool/Pages/<n>`, `CurrentExecPage()` | `ma3_playback_state` | hoch | ✓ |
| Executor-Details, Fader | Executor-Eigenschaften, `GetFaderText({token})` | `ma3_get_executor` | hoch | ✓ |
| Pages (Liste) | `DataPool/Pages` | `ma3_get_executor` ohne exec, `ma3_list_pool` | mittel | ✓ |
| Patch (Liste) | `LivePatch/Stages/*/Fixtures` | `ma3_get_patch` | hoch | ✓ |
| Fixture-Details, Kanäle | Fixture-Eigenschaften, `Mode` → `DMXChannels` (Coarse/Fine/DMXBreak) | `ma3_get_fixture` | hoch | ✓ |
| DMX-Ausgang | `GetDMXUniverse()`, `GetDMXValue()` | `ma3_get_dmx` | hoch | ✓ |
| Fixture-Typen, Modes, Kanäle | `LivePatch/FixtureTypes/*/DMXModes` | `ma3_get_fixture_type` | mittel | ✓ |
| Attribut-Definitionen | `LivePatch/AttributeDefinitions` (Attributes, FeatureGroups) | `ma3_get_fixture_type` (attributes) | mittel | ✓ |
| Selection | `SelectionCount/First/Next()`, `GetSubfixture()`, `Selection()` | `ma3_programmer` | hoch | ✓ |
| MAtricks-Zustand | Eigenschaften von `Selection()` | `ma3_programmer` | mittel | ✓ |
| Programmer-Objekte | `Programmer()`, `ProgrammerPart()` | `ma3_programmer` | mittel | ✓ (nur Objekt/Eigenschaften) |
| User und Profile | `ShowData/Users`, `UserProfiles` | `ma3_system_state` (users), `ma3_list_pool` | mittel | ✓ (ohne Passwörter) |
| Master (Grand, Speed, Playback, Timing) | `ShowData/Masters/*` (`NormedValue`) | `ma3_system_state` (masters) | mittel | ✓ |
| DMX-Universen (Konfiguration) | `LivePatch/DmxUniverses` (Used, Granted, PortOut) | `ma3_system_state` (dmx_universes) | mittel | ✓ |
| Netzwerk / Session | `Root/MAnetSocket`, `Sessions` | `ma3_system_state` (network) | niedrig | ✓ |
| Timecode-Slots | `Root/TimecodeSlots` | `ma3_system_state` (timecode_slots) | niedrig | ✓ |
| Befehlszeilen (User/Profil) | `Root/Temp/Cmdlines` | `ma3_system_state` (cmdlines) | niedrig | ✓ |
| Timecode-Shows, Timer, Worlds, Filter, Layouts, Views | Pool-Unterbaum | `ma3_get_pool_item` | mittel | ✓ |
| Suche nach Namen | alle Pools, Preset-Pools, Patch | `ma3_search` | hoch | ✓ |
| Roher Objektbaum | `FromAddr()`, `Ptr()`, `Get()` | `ma3_get_object` | – | ✓ |

## Nicht lesbar oder bewusst weggelassen

| Bereich | Grund |
|---|---|
| Programmer-Werte je Fixture/Attribut | Die Lua-API 2.5 hat dafür keine dokumentierte Funktion. Es gibt nur `Programmer()`/`ProgrammerPart()` als Objekte. Ersatz: Ausgangswerte über `ma3_get_dmx` / `ma3_get_fixture`. |
| Textausgabe von Befehlen (`List`, `Info`) | `Cmd()` gibt nur OK/Fehler zurück, die Ausgabe landet in der Command Line History. |
| `Dump()` | Schreibt in die Command Line History, liefert keinen String. |
| DMX bei Universen ohne Freigabe | Getestet: In der MCP-Test-Show sind die gepatchten Universen 1–3 nicht freigegeben (`Granted = No`, onPC ohne Node); `GetDMXUniverse`/`GetDMXValue` liefern dort nichts. Das Tool meldet das mit einem Hinweis. Freigegebene Universen (hier 4) lassen sich lesen. |
| Kanäle mit DMXBreak > 1 | Die Adresse weiterer Breaks steht nicht in der Eigenschaft `Patch`; diese Kanäle kommen ohne Adresse/Wert. |
| Plugin-Code | Wird nicht ausgegeben (nur Komponenten-Namen und Dateien). |
| Passwörter, PINs, Tokens | Werden nie ausgegeben (`<verborgen>`). |
| Undo/Oops-Liste | Keine Lese-Funktion in der API 2.5 gefunden. |
| Handbuch-Suche | Das Handbuch liegt nicht im Zugriff des Plugins. Idee für später: Suche in der Go-Bridge über die lokal geladenen Seiten. |
