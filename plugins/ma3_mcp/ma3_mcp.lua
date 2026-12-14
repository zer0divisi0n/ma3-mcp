-- ma3_mcp.lua
-- grandMA3 MCP-Server als Lua-Plugin (Streamable HTTP, JSON-RPC 2.0).
-- Zielversion: grandMA3 onPC 2.5.0.3 (Lua 5.5, LuaSocket 3.0-rc1).
--
--   Start:   Plugin "MA3 MCP"     (erneuter Aufruf = Stopp)
--   MCP:     POST http://127.0.0.1:8765/mcp
--   Info:    GET  http://127.0.0.1:8765/            (Uebersichtsseite mit allen Tools)
--            GET  http://127.0.0.1:8765/tools.json  (tools/list-Ergebnis)
--            GET  http://127.0.0.1:8765/coverage    (CRUD-Abdeckung je Bereich, auch /coverage.json)
--   Stopp:   POST http://127.0.0.1:8765/stop
--   Reload:  POST http://127.0.0.1:8765/reload   (Header X-MA3-MCP-Admin: Inhalt von reload.token; siehe Hot-Reload)
--
-- Aufbau und Muster nach MAs eigenem Lua-Webserver
--   gma3_2.5.0/shared/resource/lib_plugins/requirements/gma3_webserver.lua
-- JSON-Decoder: MAs mitgelieferte json.lua (rxi, requirements/json.lua).
-- Der Encoder ist eigen, weil rxi leere Tabellen immer als [] ausgibt (MCP braucht {}).
--
-- Handbuch-Quellen (docs/2.5):
--   plugins                         Plugin-Aufbau, Komponenten, ReloadAllPlugins
--   lua_interface_progressbar,      coroutine.yield(<Sekunden>) gibt Zeit an MA3 zurueck
--   lua_objectfree_gettopmodal,
--   key_rn_v2_0, key_rn_v2_1
--   lua_objectfree_cmd              Cmd() -> "OK" / "Syntax Error" / "Illegal Command"; laeuft synchron
--   lua_objectfree_hostos, lua_objectfree_hosttype, lua_objectfree_currentuser,
--   lua_objectfree_currentprofile, lua_objectfree_getshowfilestatus, lua_objectfree_needshowsave
--   lua_objectfree_showdata, lua_objectfree_root, lua_objectfree_datapool, lua_objectfree_fromaddr
--   lua_object_count, lua_object_ptr, lua_object_getclass, lua_object_addr, lua_object_get

local pluginName    = select(1, ...)
local componentName = select(2, ...)
local signalTable   = select(3, ...)
local myHandle      = select(4, ...)
local loadedFromFile = select(5, ...) == "ma3_mcp_reload"   -- true, wenn dieser Code per Hot-Reload aus der Datei kam

-- ================================================================ Konfiguration

-- Standard: nur lokal (127.0.0.1). Netzwerk-Modus (z. B. Plugin auf einer Konsole) per Plugin-Argument
-- 'net' / 'net=<IP>' oder globaler Variable MA3MCP_BIND; dann ist ein Bearer-Token Pflicht (siehe Netzwerk).
local HOST            = "127.0.0.1"
local PORT            = 8765
local CLIENT_TIMEOUT  = 1.0           -- Sekunden je Lesevorgang eines Clients
local MAX_BODY        = 1024 * 1024
local SERVER_NAME     = "grandma3-mcp"
local SERVER_TITLE    = "grandMA3 MCP Server"
local SERVER_VERSION  = "0.6.1"
local LATEST_PROTOCOL = "2025-11-25"
local SUPPORTED_PROTOCOLS = { ["2025-11-25"] = true, ["2025-06-18"] = true, ["2025-03-26"] = true }

-- ================================================================ Hilfen

local function log(fmt, ...)
	local ok, msg = pcall(string.format, "[MA3-MCP] " .. fmt, ...)
	if not ok then msg = "[MA3-MCP] " .. tostring(fmt) end
	pcall(Printf, msg)
end

local function trim(s) return (tostring(s):gsub("^%s+", ""):gsub("%s+$", "")) end

-- MA3-API-Funktion sicher aufrufen; gibt Wert oder nil zurueck
local function try(fn, ...)
	if type(fn) ~= "function" then return nil end
	local ok, v = pcall(fn, ...)
	if ok then return v end
	return nil
end

-- ================================================================ JSON

local okJson, json = pcall(require, "json")
if not okJson then json = nil end

local JSON_OBJ = { __name = "json-object" }
local JSON_ARR = { __name = "json-array" }
local function obj(t) return setmetatable(t or {}, JSON_OBJ) end
local function arr(t) return setmetatable(t or {}, JSON_ARR) end
-- explizites JSON-null (eine Lua-Tabelle kann keinen nil-Wert halten)
local JSON_NULL = setmetatable({}, { __name = "json-null" })

-- bevorzugte Schluessel-Reihenfolge (nur fuer bessere Lesbarkeit), Rest alphabetisch
local KEY_ORDER = {}
for i, k in ipairs({ "jsonrpc", "id", "method", "protocolVersion", "name", "title", "description",
	"type", "text", "enum", "default", "minimum", "maximum", "properties", "required",
	"additionalProperties", "inputSchema", "annotations", "params", "result", "error", "code", "message" }) do
	KEY_ORDER[k] = i
end

local function isArray(t)
	local mt = getmetatable(t)
	if mt == JSON_ARR then return true end
	if mt == JSON_OBJ then return false end
	local n = #t
	if n == 0 then return false end
	local count = 0
	for _ in pairs(t) do count = count + 1 end
	return count == n
end

-- MA liefert manche Texte nicht als UTF-8 (z. B. Grad-Zeichen als Latin-1); dann Bytes >= 0x80 als Latin-1 umwandeln
local function toUtf8(s)
	if utf8.len(s) then return s end
	return (s:gsub("[\128-\255]", function(c) return utf8.char(c:byte()) end))
end

local function encodeString(s)
	s = toUtf8(s)
	return '"' .. s:gsub('[%c"\\]', function(c)
		if c == '"' then return '\\"'
		elseif c == "\\" then return "\\\\"
		elseif c == "\n" then return "\\n"
		elseif c == "\r" then return "\\r"
		elseif c == "\t" then return "\\t"
		else return string.format("\\u%04x", c:byte()) end
	end) .. '"'
end

local encode
encode = function(v, depth)
	depth = depth or 0
	if depth > 64 then error("JSON zu tief verschachtelt") end
	local t = type(v)
	if v == nil or v == JSON_NULL then return "null"
	elseif t == "boolean" then return tostring(v)
	elseif t == "number" then
		if v ~= v or v == math.huge or v == -math.huge then return "null" end
		if math.type(v) == "integer" then return string.format("%d", v) end
		local i = math.tointeger(v)
		if i and math.abs(v) < 2^53 then return string.format("%d", i) end
		return string.format("%.14g", v)
	elseif t == "string" then return encodeString(v)
	elseif t == "table" then
		local parts = {}
		if isArray(v) then
			for i = 1, #v do parts[i] = encode(v[i], depth + 1) end
			return "[" .. table.concat(parts, ",") .. "]"
		end
		local keys = {}
		for k in pairs(v) do keys[#keys + 1] = tostring(k) end
		table.sort(keys, function(a, b)
			local ra, rb = KEY_ORDER[a] or 1000, KEY_ORDER[b] or 1000
			if ra ~= rb then return ra < rb end
			return a < b
		end)
		for _, k in ipairs(keys) do
			local val = v[k]
			if val == nil then val = v[tonumber(k)] end
			parts[#parts + 1] = encodeString(k) .. ":" .. encode(val, depth + 1)
		end
		return "{" .. table.concat(parts, ",") .. "}"
	else
		return encodeString(tostring(v))
	end
end

-- ================================================================ Sicherheits-Guard fuer ma3_command
-- Schluesselwoerter (Seiten keyword_*), die Showdaten loeschen/ueberschreiben, die Show wechseln,
-- die Software beenden/neu starten, User wechseln, Netzwerk-Session aendern oder beliebigen Code ausfuehren.
-- Ein Wort im Befehl gilt als Treffer, wenn es (ab 3 Zeichen) ein Anfang eines dieser Woerter ist,
-- damit auch MA-Abkuerzungen wie "Del" erkannt werden.
local DANGEROUS_KEYWORDS = {
	"delete", "remove", "cut", "import", "newshow", "loadshow",
	"shutdown", "reboot", "restart", "reloadui", "reloadallplugins",
	"softwareupdate", "softwareimport", "cancelsoftwareupdate", "deleteotherversion",
	"switchtograndma2software", "switchtograndma3software",
	"login", "logout", "user",
	"lua", "luafile", "remotecommand", "remotehid",
	"disconnect", "joinsession", "leavesession", "invite",
	"deleteglobalvariable", "deleteuservariable",
}
-- Optionen, die bestehende Daten ueberschreiben oder entfernen (z. B. Store ... /Overwrite, /Remove)
local DANGEROUS_OPTIONS = { "overwrite", "o", "remove" }

local function dangerousHits(command)
	local hits, seen = {}, {}
	local stripped = command:gsub('"[^"]*"', " ")  -- Namen in Anfuehrungszeichen ignorieren
	for opt in stripped:gmatch("/%s*(%a+)") do
		local o = opt:lower()
		for _, d in ipairs(DANGEROUS_OPTIONS) do
			if (o == d or (#o >= 2 and d:sub(1, #o) == o and #d > 1)) and not seen["/" .. d] then
				seen["/" .. d] = true
				hits[#hits + 1] = "/" .. d
			end
		end
	end
	stripped = stripped:gsub("/%s*%a+", " ")
	for word in stripped:gmatch("%a+") do
		local w = word:lower()
		if #w >= 3 then
			-- ein Treffer je Wort: exakter Treffer vor Abkuerzung (kuerzestes passendes Schluesselwort)
			local best
			for _, kw in ipairs(DANGEROUS_KEYWORDS) do
				if kw == w then best = kw break end
				if kw:sub(1, #w) == w and (best == nil or #kw < #best) then best = kw end
			end
			if best and not seen[best] then
				seen[best] = true
				hits[#hits + 1] = (best == w) and best or (word .. " (" .. best .. ")")
			end
		end
	end
	return hits
end

-- ================================================================ Objekt-Helfer (ma3_get_object)

local function hName(h) return try(function() return h.name end) end
local function hClass(h) return try(function() return h:GetClass() end) end
local function hAddr(h) return try(function() return h:Addr() end) end
local function hCount(h) return try(function() return h:Count() end) or 0 end
local function hPtr(h, i) return try(function() return h:Ptr(i) end) end
local function hGet(h, prop) return try(function() return h:Get(prop) end) end

-- Eigenschaften, die nie ausgegeben werden (im Test lieferte User-Objekte "Password" per Get())
local function isSecretProperty(name)
	local n = tostring(name):lower()
	return n:find("password", 1, true) or n:find("passwd", 1, true) or n:find("secret", 1, true)
		or n:find("token", 1, true) or n:find("pin", 1, true) == 1
end

local function describe(h, depth, maxChildren, position, props, budget)
	budget.n = budget.n + 1
	local count = hCount(h)
	local node = obj({
		name = hName(h),
		class = hClass(h),
		position = position,
		no = hGet(h, "No"),
		addr = hAddr(h),
		child_count = count,   -- Anzahl Slots laut Count(); bei Pools inkl. leerer Slots
	})
	if props and #props > 0 then
		local p = obj()
		for _, name in ipairs(props) do
			if isSecretProperty(name) then
				p[name] = "<verborgen>"
			else
				local v = hGet(h, name)
				p[name] = v ~= nil and tostring(v) or nil
			end
		end
		node.properties = p
	end
	if depth > 0 and count > 0 then
		-- Pools haben feste Slots (z. B. 1000), von denen viele leer sind: Ptr() liefert dann nil.
		-- Deshalb alle Slots durchgehen und nur belegte zaehlen, bis max_children erreicht ist.
		local children = arr()
		for i = 1, count do
			if #children >= maxChildren or budget.n >= budget.max then
				node.truncated = true
				break
			end
			local c = hPtr(h, i)
			if c then children[#children + 1] = describe(c, depth - 1, maxChildren, i, props, budget) end
		end
		node.children = children
	end
	return node
end

-- ================================================================ Rechte ueber den Show-User "MCP"
-- Das Plugin selbst laeuft immer mit den Rechten des an der Station eingeloggten Users (Test vom
-- 13.12.2026: die Eigenschaft "User" der Befehlszeilen Root/Temp/Cmdlines ist aus Lua nicht aenderbar).
-- Deshalb bildet das Plugin die MA-Rechtestufen selbst nach: Es liest bei jedem tools/call die Stufe
-- ("Rights") des Show-Users "MCP" und laesst nur Tools/Befehle zu, die diese Stufe erlaubt.
-- Gibt es keinen User "MCP", gilt "View" (nur lesen). Das Plugin legt den User nie selbst an.
--
-- Stufen laut users_and_profiles_configuration / keyword_user (2.5), aufsteigend:
--   View      Views aufrufen, kein Programmer
--   Playback  programmierte Show abspielen, nichts speichern
--   Presets   bestehende Presets updaten, Store /Merge; keine neuen Objekte, keine Cue-Inhalte
--   Program   fast alles Programmieren; Live Patch ja, voller Patch nein
--   Setup     Setup-Einstellungen
--   Admin     alles

local MCP_USER_NAME = "MCP"
local LEVELS = { "View", "Playback", "Presets", "Program", "Setup", "Admin" }
local LEVEL_NUM = {}
for i, n in ipairs(LEVELS) do LEVEL_NUM[n:lower()] = i end
LEVEL_NUM["preset"] = LEVEL_NUM["presets"]   -- keyword_user schreibt "Preset"
local VIEW, PLAYBACK, PRESETS, PROGRAM, SETUP, ADMIN = 1, 2, 3, 4, 5, 6
local function levelName(n) return LEVELS[n] or "?" end

-- Schluesselwort-Tabelle fuer ma3_command. Arten:
--   F = Funktion   (Stufe gilt immer, wenn das Wort vorkommt)
--   O = Objekt     (def = Stufe, wenn kein Funktionswort im Befehl steht, z. B. "Fixture 1" = Auswahl;
--                   min = Mindeststufe, sobald eine aendernde Funktion > View dabei ist)
--   I = "erbt"     (Call/Select: Stufe wie ohne Funktion, aber mindestens die angegebene)
--   N = neutral    (Hilfswoerter, Werte, Zeiten: beeinflussen die Stufe nicht)
-- Woerter, die hier fehlen, gelten als unbekannt -> Admin (fail closed).
-- Abkuerzungen (ab 2 Buchstaben) werden auf alle passenden Eintraege aufgeloest; bei mehreren gilt die hoechste Stufe.
local KW = {}
local function F(level, ...) for _, k in ipairs({ ... }) do KW[k] = { kind = "F", level = level } end end
local function O(def, min, ...) for _, k in ipairs({ ... }) do KW[k] = { kind = "O", def = def, min = min } end end
-- wie O, zusaetzlich run = Stufe, wenn das Objekt mit einer Playback-Funktion ausgefuehrt wird (Go Macro 1)
local function R(def, min, run, ...) for _, k in ipairs({ ... }) do KW[k] = { kind = "O", def = def, min = min, run = run } end end
local function I(level, ...) for _, k in ipairs({ ... }) do KW[k] = { kind = "I", level = level } end end
local function N(...) for _, k in ipairs({ ... }) do KW[k] = { kind = "N" } end end

-- Funktionen
F(VIEW,     "list", "listownership", "listreference", "listcrashlog", "version", "help", "helpkeyword",
            "echo", "chat", "chatjoin", "chatleave", "menu", "memoryinfo", "please")
F(PLAYBACK, "go", "goplus", "gominus", "goto", "gofastforward", "gofastbackward", "pause", "off", "on",
            "toggle", "flash", "temp", "swap", "kill", "solo", "black", "top", "learn", "learnspeed",
            "doublespeed", "halfspeed", "fadermaster", "fadertemp", "faderspeed", "faderrate", "fadertime",
            "fadercrossfade", "fadercrossfadea", "fadercrossfadeb", "hold", "load", "next", "previous",
            "nexty", "previousy", "nextz", "previousz", "stomp", "release", "press", "unpress",
            "houselights", "fog", "pyro", "freeze", "fastsync", "deactivate", "dismiss")
F(PRESETS,  "update", "presetupdate")
F(PROGRAM,  "at", "clear", "clearactive", "clearall", "clearselection", "store", "edit", "copy", "move",
            "assign", "label", "insert", "remove", "cut", "paste", "delete", "cueupdate", "extract",
            "record", "capture", "cook", "recast", "integrate", "knockin", "knockout", "blind", "highlight",
            "lowlight", "preview", "invert", "align", "aligntransition", "flip", "shuffle", "measure",
            "step", "clone", "gridstore", "gridposition", "uigridselection", "selectfixtures", "autocreate",
            "autostore", "block", "unblock", "note", "oops", "park", "unpark", "default", "zero", "normal",
            "nondim", "lock", "unlock", "set", "editrecipe", "updatecontent", "tag", "collect",
            "setuservariable", "setglobalvariable", "getuservariable", "getglobalvariable")
F(SETUP,    "patch", "multipatch", "import", "export", "cleanup", "editsetting", "eject", "networkspeedtest",
            "reconnect", "keyboardshortcut", "commanddelay", "renderquality", "reloadui", "helplua",
            "changedestination", "changemultcastbase", "dumplog", "copycrashlog", "dropownership", "resync")
F(ADMIN,    "login", "logout", "lua", "luafile", "newshow", "loadshow", "saveshow", "shutdown", "reboot",
            "restart", "reloadallplugins", "softwareupdate", "softwareimport", "cancelsoftwareupdate",
            "deleteotherversion", "switchtograndma2software", "switchtograndma3software", "remotecommand",
            "remotehid", "joinsession", "leavesession", "invite", "disconnect", "sendosc", "sendmidi",
            "sendmvr", "deleteglobalvariable", "deleteuservariable")

-- "erbende" Funktionen
I(VIEW,     "call", "select")

-- Objekte: def (ohne Funktion), min (mit aendernder Funktion)
O(PROGRAM,  VIEW,    "fixture", "channel", "group", "selection", "preset", "programmer", "part", "matricks",
                     "shape", "generator", "effect", "phaser", "attribute", "feature", "featuregroup",
                     "channelset", "uichannel", "realtimechannel", "subfixture")
O(PLAYBACK, VIEW,    "sequence", "cue", "executor", "page", "master", "specialexecutor", "timecode",
                     "timecodeslot", "timer", "sound", "soundchannel", "world", "filter", "speedmaster",
                     "layout", "camera", "stage", "marker", "media", "videos", "ndi")
O(VIEW,     VIEW,    "view", "viewbutton", "screenconfiguration", "screencontent", "display", "encoderbank",
                     "encoderbar", "colortheme", "messagecenter")
O(PROGRAM,  VIEW,    "appearance", "scribble", "gel", "image", "goboimage", "mesh", "bitmap", "colordefinition",
                     "recipe", "datapool", "configuration", "extension", "environment")
O(SETUP,    SETUP,   "fixturetype", "dmxaddress", "dmxuniverse", "dmxlayer", "fixtureclass", "fixturelayer",
                     "outputlayer", "interface", "ip", "station", "stationsettings", "console", "onpc",
                     "networknode", "processingunit", "drive", "library", "root", "keyboard", "osc",
                     "remote", "dmx", "rdm", "psr", "fixturetypes")
-- Makros, Quickeys und Agenda fuehren gespeicherte Befehle unbekannten Inhalts aus -> Ausfuehren = Admin,
-- Bearbeiten = Program. Plugins (Lua) und User/Profile/Session immer Admin.
R(ADMIN,    PROGRAM, ADMIN, "macro", "quickey", "agenda")
O(ADMIN,    ADMIN,   "user", "userprofile", "plugin", "session", "user1", "user2")

-- neutrale Hilfswoerter, Werte, Zeiten, Bedingungen
N("thru", "plus", "minus", "dot", "slash", "asterisk", "dollarsign", "if", "ifactive", "ifoutput",
  "ifprogrammer", "endif", "property", "percent", "percentfine", "decimal8", "decimal16", "decimal24",
  "hex8", "hex16", "hex24", "natural", "physical", "absolute", "relative", "seconds", "hz", "bpm", "time",
  "fade", "delay", "speed", "speed1", "acceleration", "deceleration", "phase", "width", "transition",
  "snapdelay", "cuedelay", "cuefade", "cueindelay", "cueinfade", "cueoutdelay", "cueoutfade", "cueabsolute",
  "cuerelative", "offset", "rate", "full", "currentuser", "currentuserprofile", "currentenvironment",
  "myrunningmacro", "myrunningplayback", "myrunningpreset", "myrunningsequence", "myrunningsoundfile",
  "myrunningtimecode", "myrunningtimer", "runningmacro", "runningplayback", "runningpreset",
  "runningsequence", "runningsoundfile", "runningtimecode", "runningtimer", "loaded", "index", "type",
  "readout", "dmxreadout", "grid", "equal", "semicolon", "hashsquarebrackets")

-- Optionen (nach "/"), die eine Mindeststufe erzwingen
local OPTION_MIN = { overwrite = PROGRAM, o = PROGRAM, remove = PROGRAM, r = PROGRAM }

-- Offizielle Kurzformen laut Handbuch ("Type the shortcut ..." auf den Seiten keyword_*), automatisch
-- ausgelesen. Ein Wort gilt als dieses Schluesselwort, wenn es mit der Kurzform beginnt und ein Anfang
-- des Schluesselworts ist (z. B. "Del" -> Delete, weil Delete die Kurzform "D" hat, Delay aber "Dela").
local SHORTCUTS = {
	["store"]="s",
	["absolute"]="ab", ["acceleration"]="acc", ["action"]="actio", ["activationgroup"]="ag", ["agenda"]="age", ["align"]="al",
	["aligntransition"]="alignt", ["appearance"]="ap", ["assign"]="as", ["at"]="a", ["attribute"]="att", ["autocreate"]="ac",
	["autostore"]="autos", ["bitmap"]="bi", ["black"]="bla", ["blind"]="b", ["block"]="blo", ["bpm"]="bp", ["call"]="cal", ["camera"]="cam",
	["cancelsoftwareupdate"]="can", ["capture"]="cap", ["changedestination"]="cd", ["changemultcastbase"]="changem",
	["channel"]="ch", ["channelfunctiondefault"]="channelf", ["channelset"]="channels", ["chatjoin"]="chatj", ["chatleave"]="chatl",
	["clear"]="cl", ["clearactive"]="ca", ["clearall"]="cleara", ["clearselection"]="cs", ["collect"]="coll", ["collection"]="collecti",
	["colordefinition"]="colord", ["colortheme"]="col", ["commanddelay"]="com", ["configuration"]="con", ["console"]="cons",
	["cook"]="coo", ["copy"]="co", ["cue"]="c", ["cueabsolute"]="cuea", ["cuedelay"]="cued", ["cueindelay"]="cueind", ["cueinfade"]="cuei",
	["cueoutdelay"]="cueoutd", ["cueoutfade"]="cueo", ["cuerelative"]="cuer", ["cueupdate"]="cueu", ["currentenvironment"]="curenv",
	["currentuser"]="cu", ["currentuserprofile"]="cup", ["datapool"]="da", ["deactivate"]="dea", ["deceleration"]="dec",
	["decimal16"]="decimal1", ["decimal24"]="decimal2", ["decimal8"]="deci", ["default"]="def", ["delay"]="dela", ["delete"]="d",
	["deleteglobalvariable"]="deleteg", ["deleteotherversion"]="deleteo", ["deleteuservariable"]="deleteu",
	["disconnect"]="disc", ["dismiss"]="di", ["display"]="disp", ["dmxaddress"]="dmxa", ["dmxlayer"]="dmxl", ["dmxreadout"]="dmxr",
	["dmxuniverse"]="dmx", ["doublespeed"]="ds", ["down"]="do", ["drive"]="dr", ["dropownership"]="dro", ["echo"]="ec", ["edit"]="e",
	["editrecipe"]="editr", ["editsetting"]="edits", ["effect"]="ef", ["eject"]="ej", ["encoderbank"]="encoderban", ["encoderbar"]="en",
	["endif"]="end", ["environment"]="env", ["exchange"]="exc", ["executor"]="ex", ["export"]="exp", ["extension"]="exte", ["extract"]="ext",
	["fadercrossfade"]="faderx", ["fadercrossfadea"]="faderxa", ["fadercrossfadeb"]="faderxb", ["fadermaster"]="faderm",
	["faderrate"]="faderr", ["faderspeed"]="faders", ["fadertemp"]="fadert", ["fadertime"]="faderti", ["fastsync"]="fas",
	["featuregroup"]="fg", ["filter"]="fil", ["fixture"]="f", ["flash"]="fla", ["flip"]="fli", ["fog"]="fo", ["freeze"]="fr", ["full"]="fu",
	["generator"]="gen", ["generic"]="generi", ["getglobalvariable"]="getg", ["getuservariable"]="get", ["goboimage"]="gob",
	["goplus"]="go", ["goto"]="got", ["grid"]="gri", ["gridposition"]="gridp", ["gridstore"]="gs", ["group"]="g", ["halfspeed"]="hs",
	["help"]="h", ["helpkeyword"]="helpk", ["helplua"]="helpl", ["hex16"]="hex1", ["hex24"]="hex2", ["hex8"]="hex", ["highlight"]="hi",
	["hold"]="ho", ["houselights"]="hou", ["if"]="i", ["ifactive"]="ifa", ["ifoutput"]="ifo", ["ifprogrammer"]="ifp", ["image"]="ima",
	["import"]="im", ["index"]="ind", ["insert"]="in", ["integrate"]="int", ["interface"]="inter", ["invert"]="inve", ["invite"]="inv",
	["joinsession"]="j", ["key"]="k", ["keyboard"]="keyb", ["keyboardshortcut"]="keyboards", ["kill"]="ki", ["knockin"]="kn",
	["knockout"]="knocko", ["label"]="l", ["layout"]="lay", ["learn"]="lear", ["learnspeed"]="learns", ["leavesession"]="le",
	["library"]="lib", ["list"]="li", ["listownership"]="listo", ["listreference"]="listr", ["loaded"]="loade", ["loadshow"]="lo",
	["locate"]="loca", ["lock"]="loc", ["login"]="log", ["logout"]="logo", ["lowlight"]="low", ["lua"]="lu", ["luafile"]="luaf", ["macro"]="m",
	["marker"]="mar", ["master"]="mas", ["matricks"]="mat", ["measure"]="mea", ["media"]="med", ["memoryinfo"]="me", ["menu"]="men",
	["messagecenter"]="mes", ["move"]="mo", ["multipatch"]="mu", ["myrunningpreset"]="myrunningp",
	["myrunningsoundfile"]="myrunningso", ["myrunningtimecode"]="myrunningt", ["natural"]="na", ["ndi"]="nd",
	["networkspeedtest"]="net", ["newshow"]="new", ["next"]="n", ["nondim"]="non", ["normal"]="no", ["note"]="not", ["nshot"]="ns", ["off"]="of",
	["offset"]="offs", ["onpc"]="onp", ["oops"]="o", ["osc"]="os", ["outputlayer"]="ou", ["page"]="p", ["part"]="par", ["paste"]="pas",
	["patch"]="pat", ["pause"]="pau", ["percentfine"]="percentf", ["percentword"]="pe", ["phase"]="ph", ["physical"]="phy", ["plugin"]="pl",
	["preset"]="pr", ["presetupdate"]="presetu", ["preview"]="previe", ["previous"]="prev", ["processingunit"]="pu",
	["programmer"]="pro", ["property"]="prop", ["psr"]="ps", ["pyro"]="py", ["quickey"]="q", ["rate"]="ra", ["rdm"]="rd", ["readout"]="rea",
	["realtimechannel"]="real", ["reboot"]="r", ["recast"]="reca", ["reconnect"]="recon", ["record"]="rec", ["relative"]="relativ",
	["release"]="rel", ["reloadallplugins"]="rp", ["reloadui"]="ru", ["remote"]="rem", ["remove"]="remov", ["reset"]="rese",
	["restart"]="res", ["resync"]="resy", ["root"]="ro", ["runningmacro"]="runningm", ["runningplayback"]="runningpl",
	["runningpreset"]="runningp", ["runningsequence"]="run", ["runningsoundfile"]="runningso", ["runningtimecode"]="runningt",
	["saveshow"]="sa", ["screenconfiguration"]="screenconf", ["screencontent"]="scre", ["scribble"]="scr", ["seconds"]="sec",
	["select"]="sel", ["selectfixtures"]="selectf", ["selection"]="selecti", ["sendmvr"]="sendmv", ["sendosc"]="sen", ["session"]="ses",
	["setglobalvariable"]="setg", ["setuservariable"]="setu", ["shape"]="sha", ["shuffle"]="shuf", ["shutdown"]="sh", ["snapdelay"]="sn",
	["softwareimport"]="so", ["softwareupdate"]="softwareu", ["sound"]="sou", ["soundchannel"]="sc", ["specialexecutor"]="se",
	["speed1"]="spee", ["speedmaster"]="speedm", ["stage"]="sta", ["station"]="stat", ["stationsettings"]="stations", ["stomp"]="stom",
	["swap"]="swa", ["switchtograndma2software"]="swgma2", ["switchtograndma3software"]="swgma3", ["tag"]="ta", ["temp"]="te",
	["thru"]="t", ["timecode"]="ti", ["toggle"]="to", ["topup"]="topu", ["transition"]="tr", ["type"]="ty", ["uichannel"]="ui",
	["uigridselection"]="uig", ["unblock"]="ub", ["unlock"]="ul", ["unpress"]="unpr", ["update"]="u", ["updatecontent"]="uc", ["user"]="us",
	["userprofile"]="upr", ["version"]="ve", ["videos"]="vid", ["view"]="v", ["viewbutton"]="viewb", ["width"]="wi", ["zero"]="z",
}

-- Schluesselwort aufloesen: exakt, dann ueber die MA-Kurzformen, sonst alle Eintraege mit diesem Anfang (ab 2 Zeichen)
local function resolveWord(w)
	if KW[w] then return { KW[w] }, w end
	local hit, hits = nil, 0
	for k, short in pairs(SHORTCUTS) do
		if #w >= #short and w:sub(1, #short) == short and k:sub(1, #w) == w then hits = hits + 1; hit = k end
	end
	if hits == 1 then
		if KW[hit] then return { KW[hit] }, hit end
		return nil   -- MA-Schluesselwort, das nicht in der Tabelle steht -> unbekannt -> Admin
	end
	if #w < 2 then return nil end
	local found, names = {}, {}
	for k, e in pairs(KW) do
		if k:sub(1, #w) == w then found[#found + 1] = e; names[#names + 1] = k end
	end
	if #found == 0 then return nil end
	table.sort(names, function(a, b) return #a < #b or (#a == #b and a < b) end)
	-- ist der kuerzeste Treffer Anfang aller anderen (fix -> fixture, fixturetype ...), nimm ihn
	local shortest, all = names[1], true
	for _, n in ipairs(names) do if n:sub(1, #shortest) ~= shortest then all = false break end end
	if all then return { KW[shortest] }, shortest end
	return found, table.concat(names, "/")
end

-- Klassifiziert einen Befehl. Rueckgabe: { level = n, reason = "...", parts = {...} }
local function classifyCommand(command)
	local stripped = command:gsub('"[^"]*"', " "):gsub("'[^']*'", " ")
	local overall = { level = VIEW, reason = "nur lesende Woerter" }
	local parts = {}
	for sub in (stripped .. ";"):gmatch("([^;]*);") do
	if trim(sub) ~= "" then
		local funcLevel, funcWord = nil, nil
		local inheritLevel, inheritWord = nil, nil
		local objDef, objDefWord, objMin, objMinWord = nil, nil, VIEW, nil
		local objRun, objRunWord = VIEW, nil
		local unknown = nil
		local hasStore, hasMerge, onlyPresetObjs, objCount = false, false, true, 0
		local funcWords, onlyPlaybackObjs = {}, true
		local optMin, optWord = VIEW, nil

		for opt in sub:gmatch("/%s*(%a+)") do
			local o = opt:lower()
			if o == "merge" or o == "m" then hasMerge = true end
			local need = OPTION_MIN[o]
			if need and need > optMin then optMin, optWord = need, "/" .. opt end
		end
		local words = sub:gsub("/%s*%a+", " ")
		for raw in words:gmatch("%a[%w_]*") do
			local w = raw:lower():gsub("_", "")
			local entries, name = resolveWord(w)
			if not entries then
				unknown = unknown or raw
			else
				-- bei mehrdeutigen Abkuerzungen: hoechste Stufe gewinnt
				local fl, il, od, om, isObj, isFunc = nil, nil, nil, nil, false, false
				for _, e in ipairs(entries) do
					if e.kind == "F" then isFunc = true; fl = math.max(fl or 0, e.level)
					elseif e.kind == "I" then il = math.max(il or 0, e.level)
					elseif e.kind == "O" then isObj = true; od = math.max(od or 0, e.def); om = math.max(om or 0, e.min) end
				end
				if isFunc and isObj then fl = math.max(fl, od, om) end   -- gemischt: als Funktion werten
				local label = (name == w) and raw or (raw .. " (" .. name .. ")")
				if fl then
					funcWords[name or w] = true
					if not funcLevel or fl > funcLevel then funcLevel, funcWord = fl, label end
					if w == "store" or name == "store" then hasStore = true end
				elseif il then
					if not inheritLevel or il > inheritLevel then inheritLevel, inheritWord = il, label end
				elseif od then
					objCount = objCount + 1
					if w ~= "preset" and name ~= "preset" then onlyPresetObjs = false end
					if od ~= PLAYBACK then onlyPlaybackObjs = false end
					if not objDef or od > objDef then objDef, objDefWord = od, label end
					if om > objMin then objMin, objMinWord = om, label end
					for _, e in ipairs(entries) do
						if e.run and e.run > objRun then objRun, objRunWord = e.run, label end
					end
				end
			end
		end

		local level, why
		if unknown then
			level, why = ADMIN, "unbekanntes Wort '" .. unknown .. "' (fail closed)"
		elseif funcLevel then
			level, why = funcLevel, "Funktion '" .. funcWord .. "'"
			-- Store /Merge auf bestehende Presets ist laut Handbuch schon mit "Presets" erlaubt
			if hasStore and hasMerge and objCount > 0 and onlyPresetObjs and funcLevel == PROGRAM then
				level, why = PRESETS, "Store /Merge auf Preset"
			end
			-- Update (Stufe Presets) auf etwas anderes als Presets, z. B. Cues: laut Handbuch erst ab Program
			if level == PRESETS and (objCount == 0 or not onlyPresetObjs) then
				level, why = PROGRAM, "Funktion '" .. funcWord .. "' auf Nicht-Preset"
			end
			-- "At" nur auf Playback-Objekte (z. B. Executor 201 At 50 = Faderwert) ist Abspielen, kein Programmieren
			-- auch zusammen mit Playback-Funktionen, z. B. "FaderMaster Page 1.201 At 50"
			local onlyAt = funcWords["at"] and true or false
			for fw in pairs(funcWords) do
				if fw ~= "at" and not (KW[fw] and KW[fw].kind == "F" and KW[fw].level <= PLAYBACK) then onlyAt = false end
			end
			if onlyAt and objCount > 0 and onlyPlaybackObjs and level == PROGRAM then
				level, why = PLAYBACK, "'At' auf Playback-Objekt"
			end
			if level > VIEW and objMin > level then level, why = objMin, "Objekt '" .. objMinWord .. "'" end
			if funcLevel == PLAYBACK and objRun > level then level, why = objRun, "Ausfuehren von '" .. objRunWord .. "'" end
		elseif objDef then
			level, why = objDef, "Objekt '" .. objDefWord .. "' ohne Funktion"
			if inheritLevel and inheritLevel > level then level, why = inheritLevel, "Funktion '" .. inheritWord .. "'" end
		elseif inheritLevel then
			level, why = inheritLevel, "Funktion '" .. inheritWord .. "'"
		elseif sub:match("%d") then
			level, why = PROGRAM, "nur Zahlen/Hilfswoerter (Programmer-Eingabe)"
		else
			level, why = VIEW, "leer"
		end
		if optMin > level then level, why = optMin, "Option '" .. optWord .. "'" end
		parts[#parts + 1] = obj({ command = trim(sub), level = levelName(level), reason = why })
		if level > overall.level or (#parts == 1) then overall = { level = level, reason = why } end
	end
	end
	overall.parts = parts
	return overall
end

-- liest die Stufe des Show-Users "MCP" (bei jedem Aufruf, kein Cache)
local function mcpRights()
	local users = nil
	local sd = try(ShowData)
	if sd then
		for i = 1, hCount(sd) do
			local c = hPtr(sd, i)
			if c and hName(c) == "Users" then users = c break end
		end
	end
	if users then
		for i = 1, hCount(users) do
			local u = hPtr(users, i)
			local nm = u and hName(u)
			if nm and tostring(nm):lower() == MCP_USER_NAME:lower() then
				local r = tostring(hGet(u, "Rights") or ""):lower()
				local n = LEVEL_NUM[r]
				return { present = true, level = n or VIEW, name = n and levelName(n) or ("unbekannt: " .. r .. " -> View") }
			end
		end
	end
	return { present = false, level = VIEW, name = "View" }
end

local MCP_USER_HINT = "Lege in grandMA3 einen User \"" .. MCP_USER_NAME .. "\" an (Menu -> Settings -> User Configuration "
	.. "oder Befehl: Store User \"" .. MCP_USER_NAME .. "\") und setze seine Rechte "
	.. "(z. B. Set User \"" .. MCP_USER_NAME .. "\" Property \"Rights\" \"Program\")."

local function rightsDenied(required, rights, what)
	local msg = string.format("Nicht erlaubt: %s braucht die Rechtestufe %s, der User \"%s\" hat %s.",
		what, levelName(required), MCP_USER_NAME, rights.name)
	if not rights.present then
		msg = msg .. " Es gibt keinen User \"" .. MCP_USER_NAME .. "\", daher gilt View. " .. MCP_USER_HINT
	else
		msg = msg .. " Die Stufe laesst sich in grandMA3 beim User \"" .. MCP_USER_NAME .. "\" aendern."
	end
	return msg
end

-- ================================================================ Tools
-- Ein Tool = ein Eintrag in dieser Tabelle. Felder:
--   name, title, description, inputSchema (JSON Schema), annotations (optional), minLevel (Rechtestufe,
--   Standard Admin), levelText (optional, fuer die Beschreibung), handler(args, rights),
--   covers (Liste { Bereich, "CRUD-Teilmenge" } fuer /coverage; Bereiche siehe AREAS),
--   generic (optional: Text, wenn das Tool generisch ist und deshalb nicht in covers steht)
-- handler gibt eine Tabelle (structuredContent) oder einen String zurueck;
-- bei Fehlern: return nil, "Meldung"  (oder error(...)) -> Ergebnis mit isError = true.

local TOOLS = {}
local TOOLS_BY_NAME = {}
local function registerTool(t)
	TOOLS[#TOOLS + 1] = t
	TOOLS_BY_NAME[t.name] = t
end

registerTool({
	name = "ma3_info",
	title = "System-Info",
	description = "Liefert grandMA3-Version, Host-Betriebssystem und -Typ, aktuellen User und User-Profil "
		.. "sowie den Showfile-Namen und -Status (inkl. ob ungespeicherte Aenderungen vorliegen). Zeigt ausserdem, "
		.. "ob der User \"MCP\" existiert und welche Rechtestufe der MCP-Server damit hat.",
	inputSchema = obj({ type = "object", properties = obj(), additionalProperties = false }),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = VIEW,
	covers = { { "System", "R" }, { "Showfile", "R" }, { "Rights", "R" } },
	handler = function(args, rights)
		local user, profile = try(CurrentUser), try(CurrentProfile)
		local showfile
		local root = try(Root)
		if root then
			for i = 1, hCount(root) do
				local c = hPtr(root, i)
				if c and hName(c) == "MAnetSocket" then showfile = hGet(c, "ShowFile") break end
			end
		end
		return obj({
			version = try(Version),
			host_os = try(HostOS),
			host_type = try(HostType),
			host_subtype = try(HostSubType),
			user = user and hName(user) or nil,
			user_profile = profile and hName(profile) or nil,
			showfile = showfile,
			showfile_status = try(GetShowFileStatus),
			unsaved_changes = try(NeedShowSave),
			lua = _VERSION,
			mcp_server = SERVER_NAME .. " " .. SERVER_VERSION,
			mcp_user = MCP_USER_NAME,
			mcp_user_present = rights.present,
			mcp_rights = rights.name,
			mcp_rights_hint = (not rights.present) and MCP_USER_HINT or nil,
		})
	end,
})

registerTool({
	name = "ma3_command",
	title = "Befehl ausfuehren",
	description = "Fuehrt einen Befehl in der grandMA3-Befehlszeile aus (wie getippt, ohne 'Please') und gibt "
		.. "die Rueckmeldung zurueck, z. B. 'OK', 'Syntax Error', 'Illegal Command' oder 'Object not found'. Textausgaben von Befehlen "
		.. "wie 'List' erscheinen nur in der Command Line History, nicht im Ergebnis. "
		.. "Befehle, die Daten loeschen/ueberschreiben, die Show wechseln, die Software beenden, den User "
		.. "wechseln oder Code ausfuehren (z. B. Delete, NewShow, LoadShow, Shutdown, Lua, Store /Overwrite) "
		.. "werden nur mit confirm=true ausgefuehrt. Zusaetzlich muss die Rechtestufe des Users \"MCP\" fuer den "
		.. "Befehl reichen (pruefen mit ma3_check_command). Beispiele: 'Fixture 1 At 75', 'Go+ Sequence 1', 'ClearAll'.",
	inputSchema = obj({
		type = "object",
		properties = obj({
			command = obj({ type = "string", description = "Befehl fuer die Befehlszeile, z. B. 'Fixture 1 At 75'" }),
			confirm = obj({ type = "boolean", default = false,
				description = "Muss true sein, wenn der Befehl gefaehrliche Schluesselwoerter enthaelt." }),
		}),
		required = arr({ "command" }),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = false, destructiveHint = true, idempotentHint = false, openWorldHint = false }),
	minLevel = VIEW,
	levelText = "abhaengig vom Befehl (View bis Admin, siehe ma3_check_command)",
	generic = "C/U/D ueber die Befehlszeile",
	handler = function(args, rights)
		local command = trim(args.command or "")
		if command == "" then return nil, "Leerer Befehl." end
		local cls = classifyCommand(command)
		if rights.level < cls.level then
			return nil, rightsDenied(cls.level, rights, "Der Befehl (" .. cls.reason .. ")"),
				obj({ command = command, required_level = levelName(cls.level), mcp_rights = rights.name,
					reason = cls.reason, parts = arr(cls.parts) })
		end
		local hits = dangerousHits(command)
		if #hits > 0 and args.confirm ~= true then
			return nil, "Nicht ausgefuehrt: Der Befehl enthaelt potenziell gefaehrliche Schluesselwoerter ("
				.. table.concat(hits, ", ") .. "). Wenn das wirklich gewollt ist, erneut mit confirm=true aufrufen."
		end
		local ok, res = pcall(Cmd, command)
		if not ok then return nil, "Cmd() ist fehlgeschlagen: " .. tostring(res) end
		local result = tostring(res)
		log("Befehl: %s -> %s", command, result)
		local data = obj({ command = command, result = result, ok = (result == "OK"), guarded_keywords = arr(hits),
			required_level = levelName(cls.level), mcp_rights = rights.name })
		if result ~= "OK" then return nil, "grandMA3 meldet: " .. result .. " (Befehl: " .. command .. ")", data end
		return data
	end,
})

registerTool({
	name = "ma3_get_object",
	title = "Objektbaum lesen",
	description = "Liest den grandMA3-Objektbaum (nur lesend). Liefert Name, Klasse, Position, 'No', Adresse und "
		.. "Kinder eines Objekts. Startpunkt ist 'base' (showdata, root oder datapool) und optional 'path': "
		.. "Segmente getrennt durch '/', jedes Segment ist entweder eine 1-basierte Position oder ein Kindname "
		.. "(Gross/Klein egal), z. B. 'DataPools/Default/Sequences' oder '2/1'. Alternativ 'address' mit einer "
		.. "MA-Adresse fuer FromAddr(), z. B. '14.14.1.6.1' oder 'ShowData.DataPools.Default.Sequences'.",
	inputSchema = obj({
		type = "object",
		properties = obj({
			base = obj({ type = "string", enum = arr({ "showdata", "root", "datapool" }), default = "showdata",
				description = "Startobjekt fuer 'path'" }),
			path = obj({ type = "string", description = "Pfad relativ zu base, z. B. 'DataPools/Default/Sequences'" }),
			address = obj({ type = "string", description = "Alternativ: MA-Adresse fuer FromAddr() (ab Root)" }),
			depth = obj({ type = "integer", minimum = 0, maximum = 3, default = 1,
				description = "Wie viele Ebenen Kinder mitgeliefert werden" }),
			max_children = obj({ type = "integer", minimum = 1, maximum = 500, default = 50,
				description = "Maximale Zahl Kinder je Objekt" }),
			properties = obj({ type = "array", items = obj({ type = "string" }),
				description = "Optionale Eigenschaften, die per Get() gelesen werden, z. B. ['Note','Tracking']" }),
			all_properties = obj({ type = "boolean", default = false,
				description = "Alle Eigenschaften des Startobjekts auflisten (PropertyCount/PropertyName), z. B. um Namen fuer 'properties' zu finden" }),
		}),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = VIEW,
	generic = "R (roher Objektbaum)",
	handler = function(args)
		local h, where
		if args.address and trim(args.address) ~= "" then
			where = "address '" .. args.address .. "'"
			h = try(FromAddr, args.address)
		else
			local base = args.base or "showdata"
			if base == "root" then h = try(Root)
			elseif base == "datapool" then h = try(DataPool)
			else h = try(ShowData) end
			where = base
			if not h then return nil, "Startobjekt '" .. base .. "' nicht verfuegbar." end
			for rawSeg in tostring(args.path or ""):gmatch("[^/]+") do
				local seg = trim(rawSeg)   -- Lua 5.5: Schleifenvariablen sind read-only
				local n = tonumber(seg)
				local child
				if n then
					child = hPtr(h, math.floor(n))
				else
					local want = seg:lower()
					for i = 1, hCount(h) do
						local c = hPtr(h, i)
						local nm = c and hName(c)
						if nm and tostring(nm):lower() == want then child = c break end
					end
				end
				where = where .. "/" .. seg
				if not child then return nil, "Pfadsegment nicht gefunden: " .. where end
				h = child
			end
		end
		if not h then return nil, "Objekt nicht gefunden: " .. tostring(where) end
		local props = {}
		if type(args.properties) == "table" then
			for _, p in ipairs(args.properties) do props[#props + 1] = tostring(p) end
		end
		local budget = { n = 0, max = 2000 }
		local node = describe(h, args.depth or 1, args.max_children or 50, nil, props, budget)
		node.resolved_from = where
		if args.all_properties then
			-- PropertyCount()/PropertyName(i) sind im Handbuch 2.5 nicht beschrieben, existieren aber im Objekt-API;
			-- deshalb abgesichert und 0- wie 1-basiert probiert
			local pc = try(function() return h:PropertyCount() end)
			local all = obj()
			if pc then
				for i = 0, pc do
					local pn = try(function() return h:PropertyName(i) end)
					if pn and all[pn] == nil then
						if isSecretProperty(pn) then all[pn] = "<verborgen>"
						else
							local v = hGet(h, pn)
							all[pn] = v ~= nil and tostring(v) or JSON_NULL
						end
					end
				end
				node.all_properties = all
			else
				node.all_properties_error = "PropertyCount() nicht verfuegbar"
			end
		end
		return node
	end,
})

registerTool({
	name = "ma3_check_command",
	title = "Befehl pruefen",
	description = "Prueft einen Befehl, ohne ihn auszufuehren: welche Rechtestufe er braucht (View, Playback, Presets, "
		.. "Program, Setup, Admin), welches Wort das ausloest, welche Stufe der User \"MCP\" gerade hat, ob er also "
		.. "erlaubt waere, und ob er zusaetzlich confirm=true braeuchte.",
	inputSchema = obj({
		type = "object",
		properties = obj({
			command = obj({ type = "string", description = "Zu pruefender Befehl, z. B. 'Store Macro 5'" }),
		}),
		required = arr({ "command" }),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = VIEW,
	covers = { { "Rights", "R" } },
	handler = function(args, rights)
		local command = trim(args.command or "")
		if command == "" then return nil, "Leerer Befehl." end
		local cls = classifyCommand(command)
		local hits = dangerousHits(command)
		return obj({
			command = command,
			required_level = levelName(cls.level),
			reason = cls.reason,
			parts = arr(cls.parts),
			mcp_user_present = rights.present,
			mcp_rights = rights.name,
			allowed = rights.level >= cls.level,
			needs_confirm = #hits > 0,
			guarded_keywords = arr(hits),
		})
	end,
})

-- ================================================================ Lese-Helfer fuer die strukturierten Tools (0.3.0)
-- Alle Zugriffe laufen ueber try()/hGet(): fehlende Eigenschaften oder Objekte ergeben nil statt Fehler.
-- Eigenschaftsnamen am 13.12.2026 per Get() in der laufenden Show 2.5.0.3 geprueft.

-- Get()-Wert lesbar machen: Handles -> Name, "" -> nil
local function val(h, prop)
	local v = hGet(h, prop)
	if v == nil then return nil end
	if type(v) == "userdata" then
		local n = hName(v)
		return n ~= nil and tostring(n) or tostring(v)
	end
	local s = tostring(v)
	if s == "" then return nil end
	return s
end

-- wie val(), aber Zahlen als Zahl (Zeiten wie "0.0"); Texte wie "CueTiming" bleiben Text
local function nval(h, prop)
	local s = val(h, prop)
	local n = s and tonumber(s)
	if n ~= nil then return n end
	return s
end

local function bval(h, prop)
	local s = val(h, prop)
	if s == nil then return nil end
	local l = s:lower()
	if l == "true" or l == "1" or l == "yes" or l == "on" then return true end
	if l == "false" or l == "0" or l == "no" or l == "off" then return false end
	return s
end

local function propsOf(h, list, conv)
	local p = obj()
	for _, k in ipairs(list) do
		if not isSecretProperty(k) then p[k] = (conv or val)(h, k) end
	end
	return p
end

local function childByName(h, name)
	if not h or name == nil then return nil end
	local want = tostring(name):lower()
	for i = 1, hCount(h) do
		local c = hPtr(h, i)
		local nm = c and hName(c)
		if nm and tostring(nm):lower() == want then return c end
	end
	return nil
end

-- Kind mit Eigenschaft No == no; Pools haben meist Slot == No, daher zuerst dort schauen
local function childByNo(h, no)
	if not h or no == nil then return nil end
	local c = hPtr(h, no)
	if c and tonumber(hGet(c, "No")) == no then return c end
	for i = 1, hCount(h) do
		c = hPtr(h, i)
		if c and tonumber(hGet(c, "No")) == no then return c end
	end
	return nil
end

local function childByPath(h, path)
	for seg in tostring(path):gmatch("[^/]+") do
		h = childByName(h, seg)
		if not h then return nil end
	end
	return h
end

-- Nummer oder Name
local function childByRef(h, ref)
	local n = tonumber(ref)
	if n then
		local c = childByNo(h, math.floor(n))
		if c then return c end
	end
	return childByName(h, ref)
end

local function hNo(h, fallback)
	return tonumber(hGet(h, "No")) or fallback
end

local function hActive(h)
	return try(function() return h:HasActivePlayback() end)   -- lua_object_hasactiveplayback
end

-- Liste belegter/leerer Slots kompakt als Bereiche, z. B. {"3-50","52-1000"}
local function addRange(ranges, a, b)
	ranges[#ranges + 1] = (a == b) and tostring(a) or (a .. "-" .. b)
end

-- ================================================================ ma3_list_pool
-- Handbuch: pools, cue_sequence (Sequenzen), group, macros, presets (Preset-Pools 1-9, 21-25),
-- worlds, filter, matricks, timecode, executor (Pages), view_pool, appear, user_management.
-- Ort im Objektbaum, Stand 2.5.0.3 (geprueft mit ma3_get_object):
--   DataPool()            Worlds, Filters, Shapes, PresetPools, Groups, Sequences, Plugins, Macros, Quickeys,
--                         MAtricks, Configurations, Pages, Layouts, Timecodes, Timers, GeneratorTypes
--   CurrentProfile()      Views, Cameras, ScreenConfigurations
--   ShowData()            Appearances, Tags, Meshes, Users, UserProfiles, LivePatch/FixtureTypes
local POOL_DEFS = {
	{ key = "Sequences",      base = "datapool", path = "Sequences" },
	{ key = "Groups",         base = "datapool", path = "Groups" },
	{ key = "Macros",         base = "datapool", path = "Macros" },
	{ key = "Plugins",        base = "datapool", path = "Plugins" },
	{ key = "Worlds",         base = "datapool", path = "Worlds" },
	{ key = "Filters",        base = "datapool", path = "Filters" },
	{ key = "MAtricks",       base = "datapool", path = "MAtricks" },
	{ key = "Configurations", base = "datapool", path = "Configurations" },
	{ key = "Pages",          base = "datapool", path = "Pages" },
	{ key = "Layouts",        base = "datapool", path = "Layouts" },
	{ key = "Timecodes",      base = "datapool", path = "Timecodes" },
	{ key = "Timers",         base = "datapool", path = "Timers" },
	{ key = "Quickeys",       base = "datapool", path = "Quickeys" },
	{ key = "Shapes",         base = "datapool", path = "Shapes" },
	{ key = "GeneratorTypes", base = "datapool", path = "GeneratorTypes" },
	{ key = "PresetPools",    base = "datapool", path = "PresetPools" },
	{ key = "Views",          base = "profile",  path = "Views" },
	{ key = "Cameras",        base = "profile",  path = "Cameras" },
	{ key = "ScreenConfigurations", base = "profile", path = "ScreenConfigurations" },
	{ key = "Appearances",    base = "showdata", path = "Appearances" },
	{ key = "Tags",           base = "showdata", path = "Tags" },
	{ key = "Meshes",         base = "showdata", path = "Meshes" },
	{ key = "Users",          base = "showdata", path = "Users",    extra = { "Rights", "Profile" } },
	{ key = "UserProfiles",   base = "showdata", path = "UserProfiles" },
	{ key = "FixtureTypes",   base = "showdata", path = "LivePatch/FixtureTypes" },
}
local POOL_BY_KEY = {}
for _, d in ipairs(POOL_DEFS) do POOL_BY_KEY[d.key:lower()] = d end

local function poolNames()
	local t = {}
	for _, d in ipairs(POOL_DEFS) do t[#t + 1] = d.key end
	t[#t + 1] = "Presets/<Nr. oder Name>"
	return table.concat(t, ", ")
end

-- gibt (handle, Bezeichnung, Zusatz-Eigenschaften) oder (nil, Fehlermeldung) zurueck
local function resolvePool(name)
	name = trim(name or "")
	local presetRef = name:match("^[Pp]resets?%s*[/.%s]%s*(.+)$")
	if presetRef then
		local pools = childByName(try(DataPool), "PresetPools")
		local p = pools and childByRef(pools, trim(presetRef))
		if not p then return nil, "Preset-Pool nicht gefunden: " .. presetRef .. " (siehe ma3_list_pool pool='PresetPools')" end
		return p, "Presets/" .. tostring(hNo(p, presetRef)) .. " (" .. tostring(hName(p)) .. ")", { "PresetMode" }
	end
	local d = POOL_BY_KEY[name:lower()]
	if not d then return nil, "Unbekannter Pool '" .. name .. "'. Moeglich: " .. poolNames() end
	local base
	if d.base == "datapool" then base = try(DataPool)
	elseif d.base == "profile" then base = try(CurrentProfile)
	else base = try(ShowData) end
	local h = base and childByPath(base, d.path)
	if not h then return nil, "Pool '" .. d.key .. "' ist in dieser Show/Version nicht vorhanden." end
	return h, d.key, d.extra
end

registerTool({
	name = "ma3_list_pool",
	title = "Pool auflisten",
	description = "Listet die belegten Eintraege eines Pools mit Nummer, Name, Notiz, Appearance, Lock und Anzahl "
		.. "Unterobjekte (nur lesend). Pools: " .. poolNames() .. ". Preset-Pools z. B. 'Presets/4' oder 'Presets/Color' "
		.. "(Liste mit pool='PresetPools'). Mit from/to wird nach Nummer gefiltert; bei mehr als 'limit' Treffern "
		.. "ist truncated=true und next_from die naechste Startnummer.",
	inputSchema = obj({
		type = "object",
		properties = obj({
			pool = obj({ type = "string", description = "Pool-Name, z. B. 'Sequences', 'Macros', 'Presets/4'" }),
			from = obj({ type = "integer", minimum = 0, description = "Kleinste Nummer (Standard: alle)" }),
			to = obj({ type = "integer", minimum = 0, description = "Groesste Nummer (Standard: alle)" }),
			limit = obj({ type = "integer", minimum = 1, maximum = 1000, default = 200, description = "Maximale Zahl Eintraege" }),
			include_empty = obj({ type = "boolean", default = false,
				description = "Zusaetzlich die leeren Slots im Bereich als kompakte Bereiche liefern (empty_ranges)" }),
		}),
		required = arr({ "pool" }),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = VIEW,
	covers = {
		{ "Sequence", "R" }, { "Preset", "R" }, { "Group", "R" }, { "Macro", "R" }, { "Plugin", "R" },
		{ "Executor", "R" }, { "World/Filter", "R" }, { "MAtricks", "R" }, { "Timecode", "R" }, { "Timer", "R" },
		{ "View/Layout", "R" }, { "Appearance", "R" }, { "User", "R" }, { "FixtureType", "R" },
	},
	handler = function(args)
		local pool, label, extra = resolvePool(args.pool)
		if not pool then return nil, label end
		local from, to = args.from, args.to
		local limit = args.limit or 200
		local count = hCount(pool)
		local entries, ranges = arr(), arr()
		local emptyStart, truncated, nextFrom = nil, false, nil
		for i = 1, count do
			local c = hPtr(pool, i)
			local no = c and hNo(c, i) or i
			local inRange = (from == nil or no >= from) and (to == nil or no <= to)
			if not c then
				if inRange and args.include_empty and not truncated then emptyStart = emptyStart or no end
			else
				if emptyStart then addRange(ranges, emptyStart, math.min(no - 1, to or (no - 1))); emptyStart = nil end
				if inRange then
					if #entries >= limit then
						truncated, nextFrom = true, no
						break
					end
					local e = obj({
						no = no,
						name = hName(c) and tostring(hName(c)) or nil,
						class = hClass(c),
						note = val(c, "Note"),
						appearance = val(c, "Appearance"),
						lock = val(c, "Lock"),
						children = hCount(c),
					})
					if extra then
						for _, k in ipairs(extra) do e[k:lower()] = val(c, k) end
					end
					entries[#entries + 1] = e
				end
			end
		end
		if emptyStart and not truncated then addRange(ranges, emptyStart, to and math.min(to, count) or count) end
		local result = obj({
			pool = label,
			addr = hAddr(pool),
			slots = count,
			returned = #entries,
			truncated = truncated,
			next_from = nextFrom,
			entries = entries,
		})
		if args.include_empty then result.empty_ranges = ranges end
		return result
	end,
})

-- ================================================================ ma3_get_sequence
-- Handbuch: cue_sequence, cue_sequence_settings (Sequenz-Eigenschaften), cue_timing (Cue-Zeiten),
-- cue_playback (Trigger), cue_mib, lua_object_hasactiveplayback.
-- Cue-Nummern stehen in "No" mal 1000 (Cue 1 = 1000, Cue 1.5 = 1500); OffCue hat keine No, CueZero No 0.
local SEQ_PROPS = { "Tracking", "WrapAround", "AutoStart", "AutoStop", "AutoFix", "SoftLTP", "Priority",
	"RestartMode", "XFadeMode", "SwapProtect", "KillProtect", "IncludeLinkLastGo", "UseExecutorTime",
	"OffwhenOverridden", "MasterGoMode", "SpeedMaster", "RateMaster", "PreferCueAppearance" }
local CUE_PROPS = { "TrigType", "TrigTime", "Release", "Assert" }
local PART_TIME_PROPS = { "CueInFade", "CueOutFade", "CueInDelay", "CueOutDelay", "SnapDelay", "Duration" }
local PART_OTHER_PROPS = { "Command", "Mode", "Sync", "Morph", "Trigger" }

local function cueNumber(c)
	local raw = tonumber(hGet(c, "No"))
	if raw == nil then return nil end
	return raw / 1000
end

local function cueRef(c)
	if type(c) ~= "userdata" then return nil end
	return obj({ number = cueNumber(c), name = hName(c) and tostring(hName(c)) or nil })
end

local function findSequence(ref)
	local pool = childByName(try(DataPool), "Sequences")
	if not pool then return nil, "Sequenz-Pool nicht gefunden." end
	local s = childByRef(pool, ref)
	if not s then return nil, "Sequenz nicht gefunden: " .. tostring(ref) end
	return s
end

registerTool({
	name = "ma3_get_sequence",
	title = "Sequenz lesen",
	description = "Liest eine Sequenz (nur lesend): Einstellungen (Tracking, WrapAround, Priority, RestartMode ...), "
		.. "ob sie gerade laeuft, die aktuelle Cue und alle Cues mit Nummer, Name, Trigger (TrigType/TrigTime), "
		.. "Zeiten (CueInFade, CueOutFade, CueInDelay, CueOutDelay, SnapDelay) und Cue-Command je Part. "
		.. "Zeiten sind Sekunden; 'CueTiming' heisst: wie die In-Zeit.",
	inputSchema = obj({
		type = "object",
		properties = obj({
			sequence = obj({ type = arr({ "integer", "string" }), description = "Sequenz-Nummer oder -Name" }),
			max_cues = obj({ type = "integer", minimum = 1, maximum = 2000, default = 300, description = "Maximale Zahl Cues" }),
			include_parts = obj({ type = "boolean", default = true, description = "Parts einzeln liefern (sonst nur Part 0 als Cue-Zeiten)" }),
			include_special = obj({ type = "boolean", default = false, description = "Auch OffCue und CueZero liefern" }),
		}),
		required = arr({ "sequence" }),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = VIEW,
	covers = { { "Sequence", "R" }, { "Cue", "R" }, { "Playback", "R" } },
	handler = function(args)
		local seq, err = findSequence(args.sequence)
		if not seq then return nil, err end
		local maxCues = args.max_cues or 300
		local withParts = args.include_parts ~= false
		local cues, truncated = arr(), false
		for i = 1, hCount(seq) do
			local c = hPtr(seq, i)
			if c and hClass(c) == "Cue" then
				local number = cueNumber(c)
				local nm = hName(c) and tostring(hName(c)) or nil
				local special = (number == nil and "OffCue") or (number == 0 and "CueZero") or nil
				if not special or args.include_special then
					if #cues >= maxCues then truncated = true break end
					local cue = obj({ number = number, name = nm, special = special })
					for _, k in ipairs(CUE_PROPS) do
						if k == "Release" then cue[k] = bval(c, k) else cue[k] = nval(c, k) end
					end
					local parts = arr()
					for j = 1, hCount(c) do
						local p = hPtr(c, j)
						if p and hClass(p) == "Part" then
							local part = obj({ part = tonumber(val(p, "Part")) or (j - 1), name = hName(p) and tostring(hName(p)) or nil })
							for _, k in ipairs(PART_TIME_PROPS) do part[k] = nval(p, k) end
							for _, k in ipairs(PART_OTHER_PROPS) do part[k] = nval(p, k) end
							parts[#parts + 1] = part
						end
					end
					-- Part 0 traegt die Cue-Zeiten; ohne include_parts nur diese Werte uebernehmen
					local p0 = parts[1]
					if p0 then
						for _, k in ipairs(PART_TIME_PROPS) do cue[k] = p0[k] end
						cue.Command = p0.Command
					end
					cue.part_count = #parts
					if withParts and #parts > 1 then cue.parts = parts end
					cues[#cues + 1] = cue
				end
			end
		end
		local current = hGet(seq, "CurrentCue")
		return obj({
			no = hNo(seq),
			name = hName(seq) and tostring(hName(seq)) or nil,
			addr = hAddr(seq),
			note = val(seq, "Note"),
			active = hActive(seq),
			current_cue = cueRef(current) or (current ~= nil and tostring(current) ~= "" and tostring(current)) or nil,
			settings = propsOf(seq, SEQ_PROPS, bval),
			cue_count = #cues,
			truncated = truncated,
			cues = cues,
		})
	end,
})

-- ================================================================ ma3_get_patch
-- Handbuch: patch, patch_add_fixtures, fixture_id_types (FID/CID), dmx_universes.
-- Fixtures liegen unter ShowData/LivePatch/Stages/<Stage>/Fixtures, verschachtelt: Gruppierungs-Fixtures
-- (z. B. "MA StartShow 1") enthalten die eigentlichen Fixtures, diese ggf. Sub-Fixtures (Zellen).
-- "Patch" ist "Universum.Adresse", z. B. "3.001".
local function idOrNil(s)
	if s == nil or s == "None" or s == "" then return nil end
	return tonumber(s) or s
end

registerTool({
	name = "ma3_get_patch",
	title = "Patch lesen",
	description = "Listet die gepatchten Fixtures (nur lesend) mit FID/CID, ID-Typ, Name, Fixture-Typ, Mode, "
		.. "DMX-Adresse (Universum.Adresse), Stage und uebergeordnetem Fixture. Sub-Fixtures (z. B. Zellen) ohne eigene "
		.. "ID werden nur gezaehlt, ausser include_subfixtures=true. Filter: from/to (FID), filter (Text in Name, Typ oder Mode).",
	inputSchema = obj({
		type = "object",
		properties = obj({
			from = obj({ type = "integer", minimum = 0, description = "Kleinste FID" }),
			to = obj({ type = "integer", minimum = 0, description = "Groesste FID" }),
			filter = obj({ type = "string", description = "Text, der in Name, Fixture-Typ oder Mode vorkommen muss (Gross/Klein egal)" }),
			include_subfixtures = obj({ type = "boolean", default = false, description = "Sub-Fixtures ohne eigene ID einzeln liefern" }),
			limit = obj({ type = "integer", minimum = 1, maximum = 5000, default = 500, description = "Maximale Zahl Fixtures" }),
		}),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = VIEW,
	covers = { { "Patch/Fixture", "R" } },
	handler = function(args)
		local stages = childByPath(try(ShowData), "LivePatch/Stages")
		if not stages then return nil, "ShowData/LivePatch/Stages nicht gefunden." end
		local limit = args.limit or 500
		local filter = args.filter and trim(args.filter):lower() or nil
		if filter == "" then filter = nil end
		local list, truncated, visited, total = arr(), false, 0, 0
		local function walk(h, stageName, parent, depth)
			for i = 1, hCount(h) do
				if truncated or visited > 50000 then truncated = true return end
				local f = hPtr(h, i)
				if f and hClass(f) == "Fixture" then
					visited = visited + 1
					local fid, cid = idOrNil(val(f, "FID")), idOrNil(val(f, "CID"))
					local name = hName(f) and tostring(hName(f)) or nil
					local isSub = (fid == nil and cid == nil)
					local patch = val(f, "Patch")
					local entry = nil
					if not isSub or args.include_subfixtures then
						total = total + 1
						local ftype, mode = val(f, "FixtureType"), val(f, "Mode")
						local ok = true
						if args.from and (type(fid) ~= "number" or fid < args.from) then ok = false end
						if args.to and (type(fid) ~= "number" or fid > args.to) then ok = false end
						if ok and filter then
							local hay = ((name or "") .. "\n" .. (ftype or "") .. "\n" .. (mode or "")):lower()
							ok = hay:find(filter, 1, true) ~= nil
						end
						if ok then
							if #list >= limit then truncated = true return end
							local uni, adr = nil, nil
							if patch then
								local u, a = patch:match("^(%d+)%.(%d+)$")
								uni, adr = tonumber(u), tonumber(a)
							end
							entry = obj({
								fid = fid, cid = cid, id_type = val(f, "IDType"), name = name,
								fixture_type = ftype, mode = mode, patch = patch, universe = uni, address = adr,
								stage = stageName, parent = parent, sub_fixture = isSub or nil,
								children = hCount(f),
							})
							list[#list + 1] = entry
						end
					end
					if hCount(f) > 0 and depth < 8 then
						local label = fid and ("FID " .. tostring(fid)) or (cid and ("CID " .. tostring(cid))) or name
						walk(f, stageName, label, depth + 1)
					end
				end
			end
		end
		for s = 1, hCount(stages) do
			local st = hPtr(stages, s)
			local fx = st and childByName(st, "Fixtures")
			if fx then walk(fx, hName(st) and tostring(hName(st)) or ("Stage " .. s), nil, 0) end
			if truncated then break end
		end
		return obj({ returned = #list, truncated = truncated, fixtures = list })
	end,
})

-- ================================================================ ma3_playback_state
-- Handbuch: executor, executor_assign, executor_running_playbacks, lua_objectfree_currentexecpage,
-- lua_object_getfadertext (Token FaderMaster ...), lua_object_hasactiveplayback, lua_objectfree_selectedsequence.
-- Executors liegen unter DataPool/Pages/<Page>; "No" ist die Executor-Nummer (z. B. 101, 201).
-- Executor-Eigenschaften: Object (zugewiesenes Objekt), Fader, Key, Width, Height.
registerTool({
	name = "ma3_playback_state",
	title = "Playback-Zustand",
	description = "Zeigt die Executors einer Page (Standard: aktuelle Page des Users) mit zugewiesenem Objekt, "
		.. "Fader-/Tasten-Funktion, ob das Objekt gerade laeuft, aktueller Cue und Master-Faderwert (nur lesend). "
		.. "Liefert ausserdem die selektierte Sequenz.",
	inputSchema = obj({
		type = "object",
		properties = obj({
			page = obj({ type = "integer", minimum = 1, description = "Page-Nummer (Standard: aktuelle Page)" }),
			only_assigned = obj({ type = "boolean", default = true, description = "Nur Executors mit zugewiesenem Objekt" }),
		}),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = VIEW,
	covers = { { "Executor", "R" }, { "Playback", "R" } },
	handler = function(args)
		local page
		if args.page then
			page = childByNo(childByName(try(DataPool), "Pages"), args.page)
			if not page then return nil, "Page " .. args.page .. " gibt es nicht." end
		else
			page = try(CurrentExecPage)
			if not page then return nil, "Aktuelle Page nicht ermittelbar (CurrentExecPage)." end
		end
		local onlyAssigned = args.only_assigned ~= false
		local execs = arr()
		for i = 1, hCount(page) do
			local e = hPtr(page, i)
			if e and hClass(e) == "Executor" then
				local o = hGet(e, "Object")
				local hasObj = type(o) == "userdata"
				if hasObj or not onlyAssigned then
					local entry = obj({
						no = hNo(e, i),
						name = hName(e) and tostring(hName(e)) or nil,
						fader = val(e, "Fader"),
						key = val(e, "Key"),
						width = tonumber(val(e, "Width")),
					})
					if hasObj then
						local cls = hClass(o)
						entry.object = obj({ class = cls, no = hNo(o), name = hName(o) and tostring(hName(o)) or nil, addr = hAddr(o) })
						entry.active = hActive(o)
						entry.fader_master = try(function() return o:GetFaderText({ token = "FaderMaster" }) end)
						if cls == "Sequence" then entry.current_cue = cueRef(hGet(o, "CurrentCue")) end
					elseif o ~= nil and tostring(o) ~= "" then
						entry.object = obj({ text = tostring(o) })
					end
					execs[#execs + 1] = entry
				end
			end
		end
		local sel = try(SelectedSequence)
		return obj({
			page = obj({ no = hNo(page), name = hName(page) and tostring(hName(page)) or nil, current = args.page == nil }),
			selected_sequence = sel and obj({ no = hNo(sel), name = hName(sel) and tostring(hName(sel)) or nil,
				active = hActive(sel), current_cue = cueRef(hGet(sel, "CurrentCue")) }) or nil,
			executors = execs,
		})
	end,
})

-- ================================================================ Weitere Lese-Tools (0.4.0)
-- Grundsatz: nur lesen. Kein Cmd(), keine Selection-/Programmer-Aenderung, keine Set()-Aufrufe.
-- Eigenschaftsnamen und Baumorte am 14.12.2026 per ma3_get_object (all_properties) in 2.5.0.3 geprueft.

-- Eigenschaften, die fuer Menschen/LLMs nichts aussagen (Speicher, Interna)
local NOISE_PROPS = { MEMORYFOOTPRINT = true, INDEX = true, STRUCTURELOCKED = true, IGNORENETWORK = true,
	COUNT = true, ACTION = true, GUID = true, DEPENDENCYEXPORT = true, PRIMARYASSIGNMENTCHANGED = true,
	TOTALPRIMARYASSIGNMENTCHANGED = true, OWNED = true, DEPENDENCIES = true, MEMORYTYPE = true,
	PREVIEWCOPY = true, DIVEINTO = true, REFERENCES = true }

-- Lua-Tabelle (z. B. von GetPresetData) begrenzt in JSON-faehige Form bringen
local function tableToJson(v, depth, budget)
	budget.n = budget.n + 1
	local t = type(v)
	if t == "nil" then return nil end
	if t == "boolean" or t == "number" then return v end
	if t == "string" then
		if #v > 2000 then return v:sub(1, 2000) .. "..." end
		return v
	end
	if t == "userdata" then
		local n = hName(v)
		local c = hClass(v)
		if n or c then return (c and (c .. " ") or "") .. tostring(n or "") end
		return tostring(v)
	end
	if t ~= "table" then return nil end
	if depth <= 0 or budget.n > budget.max then return "<gekuerzt>" end
	local n = #v
	local count = 0
	for _ in pairs(v) do count = count + 1 end
	if n > 0 and count == n then
		local a = arr()
		for i = 1, n do
			if budget.n > budget.max then a[#a + 1] = "<gekuerzt>" break end
			a[#a + 1] = tableToJson(v[i], depth - 1, budget)
		end
		return a
	end
	local o = obj()
	local keys = {}
	for k in pairs(v) do keys[#keys + 1] = k end
	table.sort(keys, function(a, b)
		if type(a) == type(b) and (type(a) == "number" or type(a) == "string") then return a < b end
		return tostring(a) < tostring(b)
	end)
	for _, k in ipairs(keys) do
		if budget.n > budget.max then o["..."] = "<gekuerzt>" break end
		local ks = tostring(k)
		if not isSecretProperty(ks) then o[ks] = tableToJson(v[k], depth - 1, budget) end
	end
	return o
end

-- alle Eigenschaften eines Objekts kompakt (ohne Interna, leere Werte, Funktionen)
-- opts.tables = true: Tabellen-Werte mit ausgeben (begrenzt)
local function allProps(h, opts)
	opts = opts or {}
	local out = obj()
	local pc = try(function() return h:PropertyCount() end)
	if not pc then return out end
	for i = 0, pc do
		local pn = try(function() return h:PropertyName(i) end)
		if pn and out[pn] == nil and not NOISE_PROPS[pn] then
			if isSecretProperty(pn) then
				out[pn] = "<verborgen>"
			else
				local v = hGet(h, pn)
				local tv = type(v)
				if tv == "table" then
					if opts.tables then out[pn] = tableToJson(v, 4, { n = 0, max = 300 }) end
				elseif tv == "userdata" then
					out[pn] = tostring(v)
				elseif v ~= nil and tv ~= "function" then
					local s = tostring(v)
					if s ~= "" and not s:find("^function:") and not s:find("^PropertyInvokeMeta")
						and not (opts.skipCueTiming and s == "CueTiming" and pn:find("^PRESET%d+")) then
						local v2 = s
						if not (pn:find("PATCH") or pn:find("ADDR")) then v2 = tonumber(s) or s end
						-- compact: Standardwerte weglassen (None, false, 0)
						if not (opts.compact and (v2 == "None" or v2 == "false" or v2 == 0)) then out[pn] = v2 end
					end
				end
			end
		end
	end
	return out
end

local function brief(h)
	if type(h) ~= "userdata" then return nil end
	return obj({ class = hClass(h), no = hNo(h), name = hName(h) and tostring(hName(h)) or nil, addr = hAddr(h) })
end

local function childList(h, max)
	local list = arr()
	local count = hCount(h)
	local truncated = false
	for i = 1, count do
		local c = hPtr(h, i)
		if c then
			if #list >= max then truncated = true break end
			list[#list + 1] = obj({ pos = i, class = hClass(c), no = hNo(c), name = hName(c) and tostring(hName(c)) or nil,
				children = hCount(c) > 0 and hCount(c) or nil })
		end
	end
	return list, truncated
end

-- Baum kompakt (Klasse, Name, No, Kinder) bis depth
local function compactTree(h, depth, budget)
	budget.n = budget.n + 1
	local node = obj({ class = hClass(h), no = hNo(h), name = hName(h) and tostring(hName(h)) or nil })
	if depth > 0 and hCount(h) > 0 then
		local kids = arr()
		for i = 1, hCount(h) do
			if budget.n >= budget.max then node.truncated = true break end
			local c = hPtr(h, i)
			if c then kids[#kids + 1] = compactTree(c, depth - 1, budget) end
		end
		node.children = kids
	elseif hCount(h) > 0 then
		node.child_count = hCount(h)
	end
	return node
end

-- alle Fixtures aller Stages durchgehen; cb(f, stageName, parentLabel) gibt true zurueck = abbrechen
local function forEachFixture(cb)
	local stages = childByPath(try(ShowData), "LivePatch/Stages")
	if not stages then return false end
	local stop, visited = false, 0
	local function walk(h, stageName, parent, depth)
		for i = 1, hCount(h) do
			if stop or visited > 50000 then return end
			local f = hPtr(h, i)
			if f and hClass(f) == "Fixture" then
				visited = visited + 1
				if cb(f, stageName, parent) then stop = true return end
				if hCount(f) > 0 and depth < 8 then
					local fid, cid = idOrNil(val(f, "FID")), idOrNil(val(f, "CID"))
					walk(f, stageName, fid and ("FID " .. tostring(fid)) or (cid and ("CID " .. tostring(cid))) or hName(f), depth + 1)
				end
			end
		end
	end
	for s = 1, hCount(stages) do
		local st = hPtr(stages, s)
		local fx = st and childByName(st, "Fixtures")
		if fx then walk(fx, hName(st) and tostring(hName(st)) or ("Stage " .. s), nil, 0) end
		if stop then break end
	end
	return true
end

local function findFixture(fid, cid, name)
	local found, stage, parent
	forEachFixture(function(f, st, par)
		local ok = false
		if fid ~= nil then ok = idOrNil(val(f, "FID")) == fid
		elseif cid ~= nil then ok = tostring(idOrNil(val(f, "CID"))) == tostring(cid)
		elseif name then ok = tostring(hName(f) or ""):lower() == tostring(name):lower() end
		if ok then found, stage, parent = f, st, par return true end
		return false
	end)
	return found, stage, parent
end

local function dmxValue(addr, uni, percent)
	return try(GetDMXValue, addr, uni, percent and true or false)   -- lua_objectfree_getdmxvalue
end

-- DMX-Kanaele eines Fixtures aus seinem DMX-Mode, mit aktuellem Ausgangswert
-- DMXChannel: COARSE/FINE/ULTRA = Offset (1-basiert) ab Startadresse, DMXBREAK, DEFAULTCHANNELFUNCTION
-- Mode-Objekt eines Fixtures: Get("Mode") liefert in 2.5 nur Text wie "5 Mode 3 - 16 Bit" (Nummer = Position in
-- DMXModes), FixtureType liefert "FixtureType 7" bzw. ueber val() den Namen
local function fixtureMode(f)
	local m = hGet(f, "Mode")
	if type(m) == "userdata" then return m end
	local ft = hGet(f, "FixtureType")
	if type(ft) ~= "userdata" then
		local types = childByPath(try(ShowData), "LivePatch/FixtureTypes")
		local no = tonumber(tostring(ft or ""):match("(%d+)%s*$"))
		ft = no and childByNo(types, no) or childByName(types, val(f, "FixtureType"))
	end
	local modes = ft and childByName(ft, "DMXModes")
	local idx = tonumber(tostring(m or ""):match("^(%d+)"))
	if modes and idx then
		local c = hPtr(modes, idx)
		if c then return c end
		return childByNo(modes, idx)
	end
	return nil
end

local function fixtureChannels(f, withValues)
	local mode = fixtureMode(f)
	if not mode then return nil, "Mode nicht lesbar" end
	local chans = childByName(mode, "DMXChannels")
	if not chans then return arr(), nil end
	local patch = val(f, "Patch")
	local uni, base = nil, nil
	if patch then
		local u, a = patch:match("^(%d+)%.(%d+)$")
		uni, base = tonumber(u), tonumber(a)
	end
	local list = arr()
	for i = 1, hCount(chans) do
		local c = hPtr(chans, i)
		if c then
			local coarse, fine = tonumber(val(c, "Coarse")), tonumber(val(c, "Fine"))
			local logical = {}
			for j = 1, hCount(c) do
				local l = hPtr(c, j)
				if l and hName(l) then logical[#logical + 1] = tostring(hName(l)) end
			end
			local e = obj({
				name = hName(c) and tostring(hName(c)) or nil,
				attribute = table.concat(logical, "/"),
				coarse = coarse, fine = fine,
				dmx_break = tonumber(val(c, "DMXBreak")),
				default_function = val(c, "DefaultChannelFunction"),
			})
			if uni and base and coarse and (tonumber(val(c, "DMXBreak")) or 1) == 1 then
				e.address = string.format("%d.%03d", uni, base + coarse - 1)
				if withValues then
					e.dmx = dmxValue(base + coarse - 1, uni, false)
					if fine then e.dmx_fine = dmxValue(base + fine - 1, uni, false) end
				end
			end
			list[#list + 1] = e
		end
	end
	return list, nil
end

-- ---------------------------------------------------------------- ma3_get_dmx
registerTool({
	name = "ma3_get_dmx",
	title = "DMX-Werte lesen",
	description = "Liest aktuelle DMX-Ausgangswerte (nur lesend): entweder ein Universum (universe, optional from/to, "
		.. "Standard nur Kanaele ungleich 0) oder die Kanaele eines Fixtures (fid) mit Kanalname, Attribut, Adresse "
		.. "und Wert. Werte 0-255, mit percent=true 0-100. Universen ohne Ausgabe-Freigabe (onPC ohne Hardware: "
		.. "Granted=No) liefern evtl. keine Werte.",
	inputSchema = obj({
		type = "object",
		properties = obj({
			universe = obj({ type = "integer", minimum = 1, maximum = 1024, description = "DMX-Universum 1-1024" }),
			fid = obj({ type = "integer", minimum = 0, description = "Alternativ: Fixture-ID; liefert dessen Kanaele" }),
			from = obj({ type = "integer", minimum = 1, maximum = 512, default = 1 }),
			to = obj({ type = "integer", minimum = 1, maximum = 512, default = 512 }),
			percent = obj({ type = "boolean", default = false, description = "Werte in Prozent statt 0-255" }),
			only_nonzero = obj({ type = "boolean", default = true, description = "Nur Kanaele mit Wert > 0 (Universum-Modus)" }),
		}),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = false, openWorldHint = false }),
	minLevel = VIEW,
	covers = { { "DMX", "R" } },
	handler = function(args)
		if args.fid then
			local f = findFixture(args.fid)
			if not f then return nil, "Fixture mit FID " .. args.fid .. " nicht gefunden." end
			local chans, err = fixtureChannels(f, true)
			if not chans then return nil, err end
			if args.percent then
				for _, c in ipairs(chans) do
					if c.dmx then c.percent = math.floor(c.dmx / 255 * 1000 + 0.5) / 10 end
				end
			end
			return obj({ fid = args.fid, name = hName(f) and tostring(hName(f)) or nil, patch = val(f, "Patch"), channels = chans })
		end
		if not args.universe then return nil, "universe oder fid angeben." end
		local u = args.universe
		local from, to = args.from or 1, args.to or 512
		if from > to then return nil, "from ist groesser als to." end
		local info = childByNo(childByPath(try(ShowData), "LivePatch/DmxUniverses"), u)
		local tbl = try(GetDMXUniverse, u, args.percent and true or false)   -- lua_objectfree_getdmxuniverse
		local onlyNz = args.only_nonzero ~= false
		local values = obj()
		local nonzero, source = 0, tbl and "GetDMXUniverse" or "GetDMXValue"
		for a = from, to do
			local v
			if type(tbl) == "table" then v = tbl[a] else v = dmxValue(a, u, args.percent) end
			if type(v) == "number" then
				if v ~= 0 then nonzero = nonzero + 1 end
				if v ~= 0 or not onlyNz then values[tostring(a)] = v end
			end
		end
		local hint = nil
		if tbl == nil and nonzero == 0 and next(values) == nil then
			hint = "Keine Werte lesbar: Das Universum ist nicht zur Ausgabe freigegeben (Granted=No, z. B. onPC ohne Ausgabe-Hardware/Node)."
		end
		return obj({
			hint = hint,
			universe = u, from = from, to = to, unit = args.percent and "percent" or "dmx",
			granted = info and val(info, "Granted") or nil, used_channels = info and tonumber(val(info, "Used")) or nil,
			source = source, nonzero = nonzero, values = values,
		})
	end,
})

-- ---------------------------------------------------------------- ma3_get_fixture
registerTool({
	name = "ma3_get_fixture",
	title = "Fixture lesen",
	description = "Details eines Fixtures (nur lesend), gesucht per fid, cid oder name: ID-Typ, Fixture-Typ, Mode, "
		.. "Patch, Stage, uebergeordnetes Fixture, alle Eigenschaften, Sub-Fixtures und die DMX-Kanaele des Modes mit "
		.. "Attribut, Adresse und aktuellem DMX-Wert.",
	inputSchema = obj({
		type = "object",
		properties = obj({
			fid = obj({ type = "integer", minimum = 0, description = "Fixture-ID" }),
			cid = obj({ type = "string", description = "Alternativ: Channel-ID, z. B. '1'" }),
			name = obj({ type = "string", description = "Alternativ: exakter Fixture-Name (erster Treffer)" }),
			include_channels = obj({ type = "boolean", default = true, description = "DMX-Kanaele mit Werten liefern" }),
		}),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = VIEW,
	covers = { { "Patch/Fixture", "R" }, { "DMX", "R" } },
	handler = function(args)
		if not (args.fid or args.cid or args.name) then return nil, "fid, cid oder name angeben." end
		local f, stage, parent = findFixture(args.fid, args.cid, args.name)
		if not f then return nil, "Fixture nicht gefunden." end
		local subs = arr()
		for i = 1, hCount(f) do
			local c = hPtr(f, i)
			if c and hClass(c) == "Fixture" then
				if #subs >= 100 then break end
				subs[#subs + 1] = obj({ fid = idOrNil(val(c, "FID")), cid = idOrNil(val(c, "CID")),
					name = hName(c) and tostring(hName(c)) or nil, patch = val(c, "Patch") })
			end
		end
		local result = obj({
			fid = idOrNil(val(f, "FID")), cid = idOrNil(val(f, "CID")), id_type = val(f, "IDType"),
			name = hName(f) and tostring(hName(f)) or nil, addr = hAddr(f),
			fixture_type = val(f, "FixtureType"), mode = val(f, "Mode"), patch = val(f, "Patch"),
			stage = stage, parent = parent, sub_fixtures = subs, properties = allProps(f),
		})
		if args.include_channels ~= false then
			local chans, err = fixtureChannels(f, true)
			result.channels = chans
			result.channels_error = err
		end
		return result
	end,
})

-- ---------------------------------------------------------------- ma3_get_fixture_type
-- Handbuch: fixture_types, gdtf (DMX-Modes, Kanaele), attribute_definitions
registerTool({
	name = "ma3_get_fixture_type",
	title = "Fixture-Typ lesen",
	description = "Fixture-Typen und Attribute (nur lesend). Ohne 'type': Liste aller Typen der Show. Mit 'type' "
		.. "(Nummer oder Name): DMX-Modes mit Footprint und Nutzung, fuer 'mode' (Nummer oder Name, Standard: erster) die "
		.. "DMX-Kanaele mit Offsets und Attributen. Mit attributes=true stattdessen die Attribut-Definitionen der Show "
		.. "(Name, Feature, Pretty-Name), begrenzt mit limit.",
	inputSchema = obj({
		type = "object",
		properties = obj({
			type = obj({ type = arr({ "integer", "string" }), description = "Fixture-Typ: Nummer oder Name" }),
			mode = obj({ type = arr({ "integer", "string" }), description = "DMX-Mode: Nummer oder Name" }),
			attributes = obj({ type = "boolean", default = false, description = "Attribut-Definitionen der Show liefern" }),
			limit = obj({ type = "integer", minimum = 1, maximum = 1000, default = 200 }),
		}),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = VIEW,
	covers = { { "FixtureType", "R" } },
	handler = function(args)
		local lp = childByPath(try(ShowData), "LivePatch")
		if not lp then return nil, "LivePatch nicht gefunden." end
		local limit = args.limit or 200
		if args.attributes then
			local attrs = childByPath(lp, "AttributeDefinitions/Attributes")
			if not attrs then return nil, "Attribut-Definitionen nicht gefunden." end
			local list, truncated = arr(), false
			for i = 1, hCount(attrs) do
				local a = hPtr(attrs, i)
				if a then
					if #list >= limit then truncated = true break end
					list[#list + 1] = obj({ no = i, name = hName(a) and tostring(hName(a)) or nil,
						pretty = val(a, "Pretty"), feature = val(a, "Feature"), main_attribute = val(a, "MainAttribute"),
						physical_unit = val(a, "PhysicalUnit") })
				end
			end
			local fgs = childByPath(lp, "AttributeDefinitions/FeatureGroups")
			local groups = arr()
			if fgs then
				for i = 1, hCount(fgs) do
					local g = hPtr(fgs, i)
					if g then
						local feats = {}
						for j = 1, hCount(g) do
							local ft = hPtr(g, j)
							if ft and hName(ft) then feats[#feats + 1] = tostring(hName(ft)) end
						end
						groups[#groups + 1] = obj({ name = hName(g) and tostring(hName(g)) or nil, features = arr(feats) })
					end
				end
			end
			return obj({ attribute_count = hCount(attrs), returned = #list, truncated = truncated, attributes = list,
				feature_groups = groups })
		end
		local types = childByName(lp, "FixtureTypes")
		if not types then return nil, "FixtureTypes nicht gefunden." end
		if args.type == nil then
			local list = arr()
			for i = 1, hCount(types) do
				local t = hPtr(types, i)
				if t then
					local modes = childByName(t, "DMXModes")
					list[#list + 1] = obj({ no = hNo(t, i), name = hName(t) and tostring(hName(t)) or nil,
						manufacturer = val(t, "Manufacturer"), modes = modes and hCount(modes) or 0 })
				end
			end
			return obj({ fixture_types = list })
		end
		local t = childByRef(types, args.type)
		if not t then return nil, "Fixture-Typ nicht gefunden: " .. tostring(args.type) end
		local modesH = childByName(t, "DMXModes")
		local modes = arr()
		if modesH then
			for i = 1, hCount(modesH) do
				local m = hPtr(modesH, i)
				if m then
					modes[#modes + 1] = obj({ no = hNo(m, i), name = hName(m) and tostring(hName(m)) or nil,
						footprint = tonumber(val(m, "TotalFootprint")), used = tonumber(val(m, "Used")),
						channels = childByName(m, "DMXChannels") and hCount(childByName(m, "DMXChannels")) or 0 })
				end
			end
		end
		local mode = modesH and (args.mode ~= nil and childByRef(modesH, args.mode) or hPtr(modesH, 1)) or nil
		local channels = arr()
		local chans = mode and childByName(mode, "DMXChannels")
		if chans then
			for i = 1, hCount(chans) do
				local c = hPtr(chans, i)
				if c then
					if #channels >= limit then break end
					local logical = {}
					for j = 1, hCount(c) do
						local l = hPtr(c, j)
						if l and hName(l) then logical[#logical + 1] = tostring(hName(l)) end
					end
					channels[#channels + 1] = obj({ name = hName(c) and tostring(hName(c)) or nil,
						attribute = table.concat(logical, "/"), coarse = tonumber(val(c, "Coarse")),
						fine = tonumber(val(c, "Fine")), ultra = idOrNil(val(c, "Ultra")),
						dmx_break = tonumber(val(c, "DMXBreak")), default = val(c, "Default"),
						default_function = val(c, "DefaultChannelFunction") })
				end
			end
		end
		return obj({
			no = hNo(t), name = hName(t) and tostring(hName(t)) or nil, properties = allProps(t),
			modes = modes, mode = mode and (hName(mode) and tostring(hName(mode))) or nil, channels = channels,
		})
	end,
})

-- ---------------------------------------------------------------- ma3_programmer
-- Handbuch: lua_objectfree_selection, selectioncount, selectionfirst, selectionnext, getsubfixture,
-- programmer, programmerpart. Programmer-WERTE je Attribut bietet die Lua-API 2.5 nicht direkt an
-- (kein dokumentiertes GetProgrammerValue); geliefert werden Selection, Programmer-Objekte und ihre Eigenschaften.
registerTool({
	name = "ma3_programmer",
	title = "Programmer & Selection",
	description = "Zeigt die aktuelle Fixture-Auswahl (Selection) mit FID/CID, Name und Grid-Position sowie die "
		.. "Eigenschaften von Selection (u. a. MAtricks-Einstellungen), Programmer und aktuellem Programmer-Part "
		.. "(nur lesend, aendert nichts). Einzelne Programmer-Werte je Attribut sind ueber die Lua-API nicht lesbar.",
	inputSchema = obj({
		type = "object",
		properties = obj({
			limit = obj({ type = "integer", minimum = 1, maximum = 2000, default = 200, description = "Maximale Zahl ausgewaehlter Fixtures" }),
			include_properties = obj({ type = "boolean", default = true, description = "Eigenschaften von Selection/Programmer liefern" }),
		}),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = false, openWorldHint = false }),
	minLevel = VIEW,
	covers = { { "Programmer", "R" }, { "MAtricks", "R" } },
	handler = function(args)
		local limit = args.limit or 200
		local count = try(SelectionCount) or 0
		local list, truncated = arr(), false
		local okFirst, idx, x, y, z = pcall(SelectionFirst)
		local seen = {}
		while okFirst and idx ~= nil and not seen[idx] do
			if #list >= limit then truncated = true break end
			seen[idx] = true
			local f = try(GetSubfixture, idx)
			list[#list + 1] = obj({ index = idx, x = x, y = y, z = z,
				fid = f and idOrNil(val(f, "FID")) or nil, cid = f and idOrNil(val(f, "CID")) or nil,
				name = f and hName(f) and tostring(hName(f)) or nil })
			okFirst, idx, x, y, z = pcall(SelectionNext, idx)
		end
		local result = obj({ selection_count = count, returned = #list, truncated = truncated, selection = list })
		local prog, part, sel = try(Programmer), try(ProgrammerPart), try(Selection)
		result.programmer = brief(prog)
		result.programmer_part = brief(part)
		if args.include_properties ~= false then
			if sel then result.selection_properties = allProps(sel) end
			if prog then result.programmer_properties = allProps(prog) end
			if part then result.programmer_part_properties = allProps(part) end
		end
		if prog then result.programmer_children = (childList(prog, 50)) end
		return result
	end,
})

-- ---------------------------------------------------------------- ma3_get_pool_item
-- Ein Tool fuer Details eines Pool-Eintrags; je nach Klasse mit Inhalt:
--   Preset    GetPresetData() (lua_objectfree_getpresetdata), begrenzt
--   Group     Eigenschaft SelectionData (Tabelle der enthaltenen Fixtures)
--   Macro     Zeilen mit Command, Wait, Enabled (macro_edit)
--   Plugin    Komponenten (Name, Datei), kein Code
--   sonst     kompakter Unterbaum (Timecode-Tracks, Layout-Elemente, View-Inhalte ...)
registerTool({
	name = "ma3_get_pool_item",
	title = "Pool-Eintrag lesen",
	description = "Details eines einzelnen Pool-Eintrags (nur lesend): alle Eigenschaften und, je nach Art, der Inhalt: "
		.. "Preset -> gespeicherte Werte (GetPresetData), Group -> enthaltene Fixtures (SelectionData), Macro -> Zeilen "
		.. "mit Command/Wait, Plugin -> Komponenten, sonst ein kompakter Unterbaum (z. B. Timecode-Tracks und -Events, "
		.. "Layout-Elemente, World/Filter/View-Inhalt). Pools wie bei ma3_list_pool, z. B. pool='Macros', item=5001 oder "
		.. "pool='Presets/4', item='Red'. Fuer Sequenzen besser ma3_get_sequence / ma3_get_cue.",
	inputSchema = obj({
		type = "object",
		properties = obj({
			pool = obj({ type = "string", description = "Pool, z. B. 'Groups', 'Macros', 'Presets/4', 'Timecodes', 'Layouts'" }),
			item = obj({ type = arr({ "integer", "string" }), description = "Nummer oder Name des Eintrags" }),
			depth = obj({ type = "integer", minimum = 0, maximum = 4, default = 2, description = "Tiefe des Unterbaums" }),
			max_nodes = obj({ type = "integer", minimum = 10, maximum = 2000, default = 300, description = "Obergrenze Knoten/Werte" }),
			raw = obj({ type = "boolean", default = false, description = "Preset/Group: zusaetzlich die Rohdaten von GetPresetData/SelectionData" }),
		}),
		required = arr({ "pool", "item" }),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = VIEW,
	covers = {
		{ "Preset", "R" }, { "Group", "R" }, { "Macro", "R" }, { "Plugin", "R" }, { "Timecode", "R" }, { "Timer", "R" },
		{ "World/Filter", "R" }, { "MAtricks", "R" }, { "View/Layout", "R" }, { "Appearance", "R" }, { "User", "R" },
	},
	handler = function(args)
		local pool, label = resolvePool(args.pool)
		if not pool then return nil, label end
		local h = childByRef(pool, args.item)
		if not h then return nil, "Eintrag nicht gefunden: " .. tostring(args.item) .. " in " .. tostring(label) end
		local maxNodes = args.max_nodes or 300
		local cls = hClass(h)
		local result = obj({ pool = label, no = hNo(h), name = hName(h) and tostring(hName(h)) or nil, class = cls,
			addr = hAddr(h), properties = allProps(h) })
		if cls == "Preset" then
			-- GetPresetData(h, nur_phaser, by_fixtures): Schluessel = UI-Channel-Index, [1].absolute = Wert (Step 1),
			-- weitere numerische Schluessel = Phaser-Steps; by_fixtures gruppiert nach Fixture-ID
			local data = try(GetPresetData, h, false, true)
			if data == nil then result.preset_data_error = "GetPresetData lieferte nichts" else
				local values, n = arr(), 0
				-- by_fixtures: Schluessel = Fixture-Name (z. B. "Fixture 101", "Generic 1") -> Eintraege mit ui_channel_index
				local fixtureOf = {}
				if type(data.by_fixtures) == "table" then
					for fx, tbl in pairs(data.by_fixtures) do
						if type(tbl) == "table" then
							for k, e in pairs(tbl) do
								if type(e) == "table" and e.ui_channel_index then fixtureOf[e.ui_channel_index] = tostring(fx)
								elseif type(k) == "number" then fixtureOf[k] = tostring(fx) end
							end
						end
					end
				end
				for idx, e in pairs(data) do
					if type(idx) == "number" and type(e) == "table" then
						n = n + 1
						if #values < maxNodes then
							local ui = e.ui_channel_index or idx
							local attr = try(GetAttributeByUIChannel, ui)
							local steps = 0
							for k in pairs(e) do if type(k) == "number" then steps = steps + 1 end end
							local first = type(e[1]) == "table" and e[1] or {}
							values[#values + 1] = obj({ fixture = fixtureOf[ui], ui_channel = ui,
								attribute = attr and hName(attr) and tostring(hName(attr)) or nil,
								value = first.absolute, relative = first.relative, steps = steps > 1 and steps or nil })
						end
					end
				end
				table.sort(values, function(a, b) return (a.ui_channel or 0) < (b.ui_channel or 0) end)
				result.values = values
				result.value_count = n
				result.truncated = n > #values or nil
				if args.raw then result.preset_data = tableToJson(data, 6, { n = 0, max = maxNodes }) end
			end
		elseif cls == "Group" then
			-- SelectionData: Liste { sf_index = Patch-Index, grid = {x,y,z} }; Patch-Index -> Fixture per GetSubfixture
			local sd = hGet(h, "SelectionData")
			if type(sd) == "table" then
				local fx = arr()
				for i, e in ipairs(sd) do
					if i > maxNodes then result.truncated = true break end
					if type(e) == "table" then
						local f = e.sf_index and try(GetSubfixture, e.sf_index)
						local g = type(e.grid) == "table" and e.grid or {}
						local entry = obj({ fid = f and idOrNil(val(f, "FID")) or nil, cid = f and idOrNil(val(f, "CID")) or nil,
							name = f and hName(f) and tostring(hName(f)) or nil, x = g.x, y = g.y, z = g.z })
						if f and entry.fid == nil and entry.cid == nil then
							-- Sub-Fixture (z. B. Pixel-Zelle): ID des uebergeordneten Fixtures angeben
							local par = try(function() return f:Parent() end)
							while par and hClass(par) == "Fixture" and idOrNil(val(par, "FID")) == nil and idOrNil(val(par, "CID")) == nil do
								par = try(function() return par:Parent() end)
							end
							if par and hClass(par) == "Fixture" then
								entry.parent_fid = idOrNil(val(par, "FID"))
								entry.parent_cid = idOrNil(val(par, "CID"))
							end
						end
						fx[#fx + 1] = entry
					end
				end
				result.fixture_count = #sd
				result.fixtures = fx
				if args.raw then result.selection_data = tableToJson(sd, 5, { n = 0, max = maxNodes }) end
			end
		elseif cls == "Macro" then
			local lines = arr()
			for i = 1, hCount(h) do
				local l = hPtr(h, i)
				if l then
					if #lines >= maxNodes then result.truncated = true break end
					lines[#lines + 1] = obj({ no = hNo(l, i), name = hName(l) and tostring(hName(l)) or nil,
						command = val(l, "Command"), wait = val(l, "Wait"), enabled = bval(l, "Enabled"), note = val(l, "Note") })
				end
			end
			result.lines = lines
		elseif cls == "Plugin" or cls == "UserPlugin" then
			local comps = arr()
			for i = 1, hCount(h) do
				local c = hPtr(h, i)
				if c then comps[#comps + 1] = obj({ name = hName(c) and tostring(hName(c)) or nil, class = hClass(c),
					file = val(c, "FileName"), installed = val(c, "Installed") }) end
			end
			result.components = comps
		elseif hCount(h) > 0 then
			result.tree = compactTree(h, args.depth or 2, { n = 0, max = maxNodes }).children
		end
		return result
	end,
})

-- ---------------------------------------------------------------- ma3_get_cue
-- Handbuch: cue_timing, cue_playback, cue_recipe. Cue-Inhalt steht in Recipes (Kinder der Parts),
-- z. B. "[1 'tubes'/11 'At Full']" = Gruppe 1 mit Preset/Wert.
registerTool({
	name = "ma3_get_cue",
	title = "Cue lesen",
	description = "Details einer Cue (nur lesend): alle Eigenschaften der Cue und jedes Parts (Zeiten, Trigger, MIB, "
		.. "Command ...) und der Inhalt als Recipe-Zeilen (Selection/Gruppe und Werte/Presets). sequence = Nummer oder Name, "
		.. "cue = Cue-Nummer (z. B. 1 oder 2.5).",
	inputSchema = obj({
		type = "object",
		properties = obj({
			sequence = obj({ type = arr({ "integer", "string" }), description = "Sequenz-Nummer oder -Name" }),
			cue = obj({ type = "number", description = "Cue-Nummer, z. B. 1 oder 2.5" }),
			full = obj({ type = "boolean", default = false, description = "Alle Eigenschaften, auch Standardwerte (None/false/0)" }),
		}),
		required = arr({ "sequence", "cue" }),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = VIEW,
	covers = { { "Cue", "R" } },
	handler = function(args)
		local seq, err = findSequence(args.sequence)
		if not seq then return nil, err end
		local want = math.floor(args.cue * 1000 + 0.5)
		local cue
		for i = 1, hCount(seq) do
			local c = hPtr(seq, i)
			if c and hClass(c) == "Cue" and tonumber(hGet(c, "No")) == want then cue = c break end
		end
		if not cue then return nil, "Cue " .. tostring(args.cue) .. " gibt es in Sequenz " .. tostring(hName(seq)) .. " nicht." end
		local parts = arr()
		for j = 1, hCount(cue) do
			local p = hPtr(cue, j)
			if p and hClass(p) == "Part" then
				local recipes = arr()
				for k = 1, hCount(p) do
					local r = hPtr(p, k)
					if r then
						if #recipes >= 100 then break end
						recipes[#recipes + 1] = obj({ class = hClass(r), name = hName(r) and tostring(hName(r)) or nil,
							properties = allProps(r, { compact = not args.full }) })
					end
				end
				parts[#parts + 1] = obj({ name = hName(p) and tostring(hName(p)) or nil,
					properties = allProps(p, { skipCueTiming = true, compact = not args.full }), recipes = recipes })
			end
		end
		return obj({ sequence = brief(seq), number = cueNumber(cue), name = hName(cue) and tostring(hName(cue)) or nil,
			addr = hAddr(cue), properties = allProps(cue, { compact = not args.full }), parts = parts })
	end,
})

-- ---------------------------------------------------------------- ma3_get_executor
-- Handbuch: executor, executor_assign, executor_configurations, lua_object_getfadertext
local FADER_TOKENS = { "FaderMaster", "FaderX", "FaderXA", "FaderXB", "FaderTemp", "FaderRate", "FaderSpeed", "FaderTime" }

registerTool({
	name = "ma3_get_executor",
	title = "Executor lesen",
	description = "Details eines Executors (nur lesend): alle Eigenschaften (Fader-/Tasten-/Encoder-Funktion, "
		.. "Konfiguration, Breite ...), zugewiesenes Objekt, ob es laeuft, aktuelle Cue und die Werte aller Fader "
		.. "(Master, X, Temp, Rate, Speed, Time). exec = Executor-Nummer wie 101 oder 201, page Standard = aktuelle Page. "
		.. "Ohne exec: Liste aller Pages mit Anzahl belegter Executors.",
	inputSchema = obj({
		type = "object",
		properties = obj({
			exec = obj({ type = "integer", minimum = 1, description = "Executor-Nummer, z. B. 201" }),
			page = obj({ type = "integer", minimum = 1, description = "Page-Nummer (Standard: aktuelle Page)" }),
		}),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = false, openWorldHint = false }),
	minLevel = VIEW,
	covers = { { "Executor", "R" }, { "Playback", "R" } },
	handler = function(args)
		local pages = childByName(try(DataPool), "Pages")
		if not args.exec then
			local list = arr()
			local cur = try(CurrentExecPage)
			for i = 1, hCount(pages) do
				local p = hPtr(pages, i)
				if p then
					local n = 0
					for j = 1, hCount(p) do
						local e = hPtr(p, j)
						if e and type(hGet(e, "Object")) == "userdata" then n = n + 1 end
					end
					list[#list + 1] = obj({ no = hNo(p, i), name = hName(p) and tostring(hName(p)) or nil,
						assigned = n, current = (cur ~= nil and hAddr(cur) == hAddr(p)) or nil })
				end
			end
			return obj({ pages = list })
		end
		local page = args.page and childByNo(pages, args.page) or try(CurrentExecPage)
		if not page then return nil, "Page nicht gefunden." end
		local e = childByNo(page, args.exec)
		if not e then return nil, "Executor " .. args.exec .. " ist auf Page " .. tostring(hNo(page)) .. " nicht belegt." end
		local o = hGet(e, "Object")
		local result = obj({ page = brief(page), no = hNo(e), name = hName(e) and tostring(hName(e)) or nil,
			properties = allProps(e, { compact = true }) })
		if type(o) == "userdata" then
			result.object = brief(o)
			result.active = hActive(o)
			if hClass(o) == "Sequence" then result.current_cue = cueRef(hGet(o, "CurrentCue")) end
			local faders = obj()
			for _, tk in ipairs(FADER_TOKENS) do
				faders[tk] = try(function() return o:GetFaderText({ token = tk }) end)
			end
			result.faders = faders
		end
		return result
	end,
})

-- ---------------------------------------------------------------- ma3_system_state
-- Handbuch: users_and_profiles_configuration, masters (Grand/Speed/Playback/Timing), dmx_universes,
-- network/session (MAnetSocket), timecode (TC-Slots), command_line.
local SYS_SECTIONS = { "overview", "users", "masters", "dmx_universes", "network", "timecode_slots", "cmdlines" }

registerTool({
	name = "ma3_system_state",
	title = "System- und Show-Zustand",
	description = "Zustand von System und Show (nur lesend), gewaehlt mit section: overview (Version, Show, User, "
		.. "aktuelle Page, selektierte Sequenz, Grand Master, Anzahl Fixtures/Attribute, Session-Status), users (User mit "
		.. "Rechten und Profilen, nie Passwoerter), masters (Grand-, Speed-, Playback-, Timing-Master mit Werten), "
		.. "dmx_universes (benutzte/freigegebene Universen), network (MAnet-Session, Host, IP, Sessions), "
		.. "timecode_slots, cmdlines (Befehlszeilen mit User/Profil).",
	inputSchema = obj({
		type = "object",
		properties = obj({
			section = obj({ type = "string", enum = arr(SYS_SECTIONS), default = "overview" }),
		}),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = false, openWorldHint = false }),
	minLevel = VIEW,
	covers = { { "System", "R" }, { "Showfile", "R" }, { "User", "R" }, { "Masters", "R" }, { "Network", "R" },
		{ "DMX", "R" }, { "Timecode", "R" } },
	handler = function(args)
		local section = args.section or "overview"
		local sd, root = try(ShowData), try(Root)
		if section == "overview" then
			local net = childByName(root, "MAnetSocket")
			local grand = childByPath(sd, "Masters/Grand/Master")
			local sel = try(SelectedSequence)
			local user, profile = try(CurrentUser), try(CurrentProfile)
			return obj({
				version = try(Version), host_type = try(HostType), host_os = try(HostOS),
				showfile = net and val(net, "ShowFile") or nil, showfile_status = try(GetShowFileStatus),
				unsaved_changes = try(NeedShowSave),
				user = user and hName(user) or nil, user_profile = profile and hName(profile) or nil,
				current_page = brief(try(CurrentExecPage)), selected_sequence = brief(sel),
				selected_sequence_cue = sel and cueRef(hGet(sel, "CurrentCue")) or nil,
				grand_master = grand and tonumber(val(grand, "NormedValue")) or nil,
				fixtures = try(GetSubfixtureCount), attributes = try(GetAttributeCount),
				selection_count = try(SelectionCount),
				session = net and obj({ status = val(net, "Status"), session = val(net, "Session"),
					hostname = val(net, "Hostname"), ip = val(net, "PrimaryIP") }) or nil,
			})
		elseif section == "users" then
			local users, profiles = arr(), arr()
			local uh = childByName(sd, "Users")
			for i = 1, hCount(uh) do
				local u = hPtr(uh, i)
				if u then users[#users + 1] = obj({ no = hNo(u, i), name = hName(u) and tostring(hName(u)) or nil,
					rights = val(u, "Rights"), profile = val(u, "Profile"), note = val(u, "Note") }) end
			end
			local ph = childByName(sd, "UserProfiles")
			for i = 1, hCount(ph) do
				local p = hPtr(ph, i)
				if p then profiles[#profiles + 1] = obj({ no = hNo(p, i), name = hName(p) and tostring(hName(p)) or nil }) end
			end
			local cu = try(CurrentUser)
			return obj({ current_user = cu and hName(cu) or nil, users = users, profiles = profiles })
		elseif section == "masters" then
			local masters = obj()
			local mh = childByName(sd, "Masters")
			for i = 1, hCount(mh) do
				local pool = hPtr(mh, i)
				if pool then
					local list = arr()
					for j = 1, hCount(pool) do
						local m = hPtr(pool, j)
						if m then list[#list + 1] = obj({ no = hNo(m, j), name = hName(m) and tostring(hName(m)) or nil,
							value = tonumber(val(m, "NormedValue")), fader_enabled = bval(m, "FaderEnabled") }) end
					end
					masters[tostring(hName(pool) or i)] = list
				end
			end
			return obj({ masters = masters })
		elseif section == "dmx_universes" then
			local uh = childByPath(sd, "LivePatch/DmxUniverses")
			local list = arr()
			for i = 1, hCount(uh) do
				local u = hPtr(uh, i)
				if u then
					local used = tonumber(val(u, "Used")) or 0
					local granted = val(u, "Granted")
					if used > 0 or (granted and granted ~= "No") then
						list[#list + 1] = obj({ no = hNo(u, i), name = hName(u) and tostring(hName(u)) or nil,
							used = used, granted = granted, port_out = bval(u, "PortOut"), request = val(u, "Request"),
							merge_mode = val(u, "MergeMode") })
					end
				end
			end
			return obj({ universes = list, note = "nur Universen mit gepatchten Kanaelen oder Ausgabe-Freigabe" })
		elseif section == "network" then
			local net = childByName(root, "MAnetSocket")
			if not net then return nil, "MAnetSocket nicht gefunden." end
			local sessions = childByName(net, "Sessions")
			return obj({ properties = allProps(net, { compact = true }),
				sessions = sessions and compactTree(sessions, 2, { n = 0, max = 200 }).children or nil })
		elseif section == "timecode_slots" then
			local th = childByName(root, "TimecodeSlots")
			local list = arr()
			for i = 1, hCount(th) do
				local t = hPtr(th, i)
				if t then
					local p = allProps(t, { compact = true })
					p.no = hNo(t, i)
					list[#list + 1] = p
				end
			end
			return obj({ slots = list })
		elseif section == "cmdlines" then
			local ch = childByPath(root, "Temp/Cmdlines")
			local list = arr()
			for i = 1, hCount(ch) do
				local c = hPtr(ch, i)
				if c then list[#list + 1] = obj({ no = hNo(c, i), name = hName(c) and tostring(hName(c)) or nil,
					user = val(c, "User"), profile = val(c, "Profile") }) end
			end
			return obj({ cmdlines = list })
		end
		return nil, "Unbekannte section."
	end,
})

-- ---------------------------------------------------------------- ma3_search
registerTool({
	name = "ma3_search",
	title = "Suchen",
	description = "Sucht Objekte nach Name (und Notiz) ueber alle Pools aus ma3_list_pool, alle Preset-Pools und "
		.. "optional den Patch (nur lesend). Gross/Klein egal, Teilstring. Liefert Pool, Nummer, Name, Klasse. "
		.. "Mit pools die Suche einschraenken, z. B. ['Sequences','Macros','Presets','Fixtures'].",
	inputSchema = obj({
		type = "object",
		properties = obj({
			query = obj({ type = "string", description = "Suchtext" }),
			pools = obj({ type = "array", items = obj({ type = "string" }),
				description = "Optional: nur diese Pools; 'Presets' = alle Preset-Pools, 'Fixtures' = Patch" }),
			limit = obj({ type = "integer", minimum = 1, maximum = 500, default = 50 }),
		}),
		required = arr({ "query" }),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = VIEW,
	covers = { { "Search", "R" } },
	handler = function(args)
		local q = trim(args.query or ""):lower()
		if q == "" then return nil, "Leerer Suchtext." end
		local limit = args.limit or 50
		local want = nil
		if type(args.pools) == "table" and #args.pools > 0 then
			want = {}
			for _, p in ipairs(args.pools) do want[tostring(p):lower()] = true end
		end
		local hits, truncated = arr(), false
		local function scan(h, label)
			for i = 1, hCount(h) do
				local c = hPtr(h, i)
				if c then
					local nm = tostring(hName(c) or "")
					local note = val(c, "Note") or ""
					if nm:lower():find(q, 1, true) or note:lower():find(q, 1, true) then
						if #hits >= limit then truncated = true return true end
						hits[#hits + 1] = obj({ pool = label, no = hNo(c, i), name = nm, class = hClass(c),
							note = note ~= "" and note or nil })
					end
				end
			end
			return false
		end
		for _, d in ipairs(POOL_DEFS) do
			if not want or want[d.key:lower()] then
				if d.key ~= "PresetPools" then
					local h = resolvePool(d.key)
					if h and scan(h, d.key) then break end
				end
			end
		end
		if not truncated and (not want or want["presets"]) then
			local pools = childByName(try(DataPool), "PresetPools")
			for i = 1, hCount(pools) do
				local p = hPtr(pools, i)
				if p and scan(p, "Presets/" .. tostring(hNo(p, i))) then break end
			end
		end
		if not truncated and (not want or want["fixtures"]) then
			forEachFixture(function(f)
				local nm = tostring(hName(f) or "")
				if nm:lower():find(q, 1, true) then
					if #hits >= limit then truncated = true return true end
					hits[#hits + 1] = obj({ pool = "Fixtures", fid = idOrNil(val(f, "FID")), cid = idOrNil(val(f, "CID")),
						name = nm, class = "Fixture", patch = val(f, "Patch") })
				end
				return false
			end)
		end
		return obj({ query = args.query, returned = #hits, truncated = truncated, hits = hits })
	end,
})

-- ================================================================ Schreib-Tools (0.5.0)
-- Grundsaetze:
--  * Jedes Tool baut den Befehl aus geprueften, typisierten Parametern (Zahlen, Auswahllisten, Namen in
--    Anfuehrungszeichen ohne verbotene Zeichen), nie aus freiem Text.
--  * Rechte: Stufe des Tools/der Aktion UND Einstufung des fertigen Befehls (classifyCommand) wie bei
--    ma3_command; es gilt die hoehere. Loeschen/Ueberschreiben nur mit confirm=true.
--  * Ergebnis: der gesendete Befehl, die Rueckmeldung von grandMA3 und eine Rueckmeldung des betroffenen
--    Objekts (vorher/nachher), damit die Wirkung sichtbar ist.
local WR = {}

-- Namen fuer Label/Store: laut Handbuch (keyword_label) verboten: \ " $ & * ? , . ; ^ { | } ~
function WR.name(s, what)
	if type(s) ~= "string" then return nil, (what or "Name") .. " fehlt" end
	s = trim(s)
	if s == "" then return nil, (what or "Name") .. " ist leer" end
	if #s > 64 then return nil, (what or "Name") .. " ist zu lang (max. 64 Zeichen)" end
	if s:find('[\\"%$&%*%?,%.;%^{|}~%c]') then
		return nil, (what or "Name") .. " enthaelt ein verbotenes Zeichen (nicht erlaubt: \\ \" $ & * ? , . ; ^ { | } ~)"
	end
	return '"' .. s .. '"'
end

-- Objekt-Referenz: ganze Zahl oder Name (in Anfuehrungszeichen)
function WR.ref(v, what)
	if type(v) == "number" then
		local n = math.tointeger(v)
		if not n or n < 1 then return nil, (what or "Nummer") .. " muss eine ganze Zahl >= 1 sein" end
		return tostring(n)
	end
	if type(v) == "string" and v:match("^%s*%d+%s*$") then return trim(v) end
	return WR.name(v, what)
end

-- Zahl fuer Befehle (Cue-Nummer, Zeit, Wert) ohne Exponent, max. 3 Nachkommastellen
function WR.num(n)
	local s = string.format("%.3f", n):gsub("0+$", ""):gsub("%.$", "")
	return s
end

-- fuehrt einen fertig gebauten Befehl aus. opt: minLevel (Stufe der Aktion), confirm, needConfirm (Grund)
function WR.exec(rights, command, opt)
	opt = opt or {}
	local cls = classifyCommand(command)
	local need, why = cls.level, cls.reason
	if opt.minLevel and opt.minLevel > need then need, why = opt.minLevel, "Aktion " .. (opt.action or "") end
	local info = obj({ command = command, required_level = levelName(need), mcp_rights = rights.name, reason = why })
	if rights.level < need then
		return nil, rightsDenied(need, rights, "Der Befehl '" .. command .. "' (" .. why .. ")"), info
	end
	local hits = dangerousHits(command)
	if (opt.needConfirm or #hits > 0) and opt.confirm ~= true then
		local what = opt.needConfirm or ("enthaelt " .. table.concat(hits, ", "))
		return nil, "Nicht ausgefuehrt: '" .. command .. "' " .. what .. ". Wenn das gewollt ist, erneut mit confirm=true aufrufen.", info
	end
	local ok, res = pcall(Cmd, command)
	if not ok then return nil, "Cmd() ist fehlgeschlagen: " .. tostring(res), info end
	info.result = tostring(res)
	info.ok = info.result == "OK"
	log("Schreib-Tool: %s -> %s", command, info.result)
	-- grandMA3 uebernimmt den Zustand erst nach Rueckgabe der Kontrolle; kurz warten, damit "after" stimmt
	if info.ok then pcall(coroutine.yield, opt.settle or 0.2) end
	if not info.ok then return nil, "grandMA3 meldet: " .. info.result .. " (Befehl: " .. command .. ")", info end
	return info
end

-- Executor-Adresse: "Page 2.201" bzw. "Executor 201" (aktuelle Page)
function WR.execAddr(exec, page)
	if page then return "Page " .. page .. "." .. exec end
	return "Executor " .. exec
end

function WR.execHandle(exec, page)
	local p = page and childByNo(childByName(try(DataPool), "Pages"), page) or try(CurrentExecPage)
	return p and childByNo(p, exec), p
end

-- Zustand eines Playback-Objekts (Sequenz) kurz
function WR.playState(o)
	if type(o) ~= "userdata" then return nil end
	local st = obj({ object = brief(o), active = hActive(o),
		fader_master = try(function() return o:GetFaderText({ token = "FaderMaster" }) end) })
	if hClass(o) == "Sequence" then st.current_cue = cueRef(hGet(o, "CurrentCue")) end
	return st
end

function WR.findCue(seq, cue)
	local want = math.floor(cue * 1000 + 0.5)
	for i = 1, hCount(seq) do
		local c = hPtr(seq, i)
		if c and hClass(c) == "Cue" and tonumber(hGet(c, "No")) == want then return c end
	end
	return nil
end

-- Pool-Typen fuer Objekt-Tools: Schluesselwort, Pool (resolvePool), Bereich fuer /coverage, Stufe
WR.TYPES = {
	Sequence    = { kw = "Sequence",    pool = "Sequences",   area = "Sequence",     level = PROGRAM },
	Group       = { kw = "Group",       pool = "Groups",      area = "Group",        level = PROGRAM },
	Macro       = { kw = "Macro",       pool = "Macros",      area = "Macro",        level = PROGRAM },
	Timecode    = { kw = "Timecode",    pool = "Timecodes",   area = "Timecode",     level = PROGRAM },
	Timer       = { kw = "Timer",       pool = "Timers",      area = "Timer",        level = PROGRAM },
	World       = { kw = "World",       pool = "Worlds",      area = "World/Filter", level = PROGRAM },
	Filter      = { kw = "Filter",      pool = "Filters",     area = "World/Filter", level = PROGRAM },
	MAtricks    = { kw = "MAtricks",    pool = "MAtricks",    area = "MAtricks",     level = PROGRAM },
	Layout      = { kw = "Layout",      pool = "Layouts",     area = "View/Layout",  level = PROGRAM },
	View        = { kw = "View",        pool = "Views",       area = "View/Layout",  level = PROGRAM, noStore = true },
	Appearance  = { kw = "Appearance",  pool = "Appearances", area = "Appearance",   level = PROGRAM },
	Page        = { kw = "Page",        pool = "Pages",       area = "Executor",     level = PROGRAM },
	Preset      = { kw = "Preset",      preset = true,        area = "Preset",       level = PRESETS },
}
WR.TYPE_NAMES = { "Sequence", "Group", "Macro", "Preset", "Timecode", "Timer", "World", "Filter", "MAtricks",
	"Layout", "View", "Appearance", "Page" }

-- Objekt-Adresse und Handle. Presets: preset_pool (z. B. 4) + id -> "Preset 4.12"
function WR.object(args)
	local t = WR.TYPES[args.type]
	if not t then return nil, "Unbekannter Typ: " .. tostring(args.type) end
	local id, err = WR.ref(args.id, "id")
	if not id then return nil, err end
	local pool, addr, perr
	if t.preset then
		if not args.preset_pool then return nil, "Bei type='Preset' fehlt preset_pool (z. B. 4 = Color)" end
		pool, perr = resolvePool("Presets/" .. args.preset_pool)
		addr = "Preset " .. args.preset_pool .. "." .. id
	else
		pool, perr = resolvePool(t.pool)
		addr = t.kw .. " " .. id
	end
	if not pool then return nil, perr end
	local h = childByRef(pool, type(args.id) == "string" and trim(args.id) or args.id)
	return { t = t, addr = addr, pool = pool, h = h, id = id }
end

function WR.readBack(h)
	if type(h) ~= "userdata" then return nil end
	local r = brief(h)
	r.properties = allProps(h, { compact = true })
	r.children = hCount(h)
	return r
end

local function writeSchema(props, required)
	props.confirm = obj({ type = "boolean", default = false,
		description = "Muss true sein fuer Loeschen, Ueberschreiben (/Overwrite) und andere gefaehrliche Aktionen" })
	return obj({ type = "object", properties = obj(props), required = required and arr(required) or nil,
		additionalProperties = false })
end

-- ---------------------------------------------------------------- ma3_playback
-- Handbuch: keyword_goplus, keyword_gominus, keyword_goto, keyword_top, keyword_pause, keyword_off, keyword_on,
-- keyword_flash, keyword_temp, keyword_kill
local PLAY_ACTIONS = { go = "Go+", go_back = "Go-", ["goto"] = "Goto", top = "Top", pause = "Pause", off = "Off",
	on = "On", kill = "Kill" }

registerTool({
	name = "ma3_playback",
	title = "Playback steuern",
	description = "Steuert eine Sequenz oder einen Executor: go (naechste Cue, Go+), go_back (Go-), goto (Cue anspringen, "
		.. "braucht cue), top (zur ersten Cue), pause, off (beenden), on (starten ohne Cue-Wechsel), kill. "
		.. "target='sequence' mit id = Nummer/Name, oder target='executor' mit id = Executor-Nummer (z. B. 201) und "
		.. "optional page. fade = Zeit in Sekunden fuer goto/top. Liefert den Zustand vorher und nachher "
		.. "(laeuft, aktuelle Cue, Master).",
	inputSchema = writeSchema({
		action = obj({ type = "string", enum = arr({ "go", "go_back", "goto", "top", "pause", "off", "on", "kill" }),
			description = "Aktion" }),
		target = obj({ type = "string", enum = arr({ "sequence", "executor" }), default = "sequence", description = "Ziel-Art" }),
		id = obj({ type = arr({ "integer", "string" }), description = "Sequenz-Nummer/-Name bzw. Executor-Nummer" }),
		page = obj({ type = "integer", minimum = 1, description = "Nur bei target='executor': Page (Standard: aktuelle)" }),
		cue = obj({ type = "number", minimum = 0, description = "Cue-Nummer fuer goto, z. B. 3 oder 2.5" }),
		fade = obj({ type = "number", minimum = 0, maximum = 3600, description = "Fade-Zeit in Sekunden (goto/top)" }),
	}, { "action", "id" }),
	annotations = obj({ readOnlyHint = false, destructiveHint = false, idempotentHint = false, openWorldHint = false }),
	minLevel = PLAYBACK,
	covers = { { "Playback", "U" } },
	handler = function(args, rights)
		local kw = PLAY_ACTIONS[args.action]
		local target = args.target or "sequence"
		local addr, obj0
		if target == "executor" then
			local n = math.tointeger(tonumber(args.id))
			if not n or n < 1 then return nil, "Bei target='executor' muss id eine Executor-Nummer sein" end
			addr = WR.execAddr(n, args.page)
			local e = WR.execHandle(n, args.page)
			obj0 = e and hGet(e, "Object")
			if type(obj0) ~= "userdata" then return nil, "Executor " .. n .. " hat kein zugewiesenes Objekt." end
		else
			local s, err = findSequence(type(args.id) == "string" and trim(args.id) or args.id)
			if not s then return nil, err end
			obj0 = s
			addr = "Sequence " .. hNo(s)
		end
		if args.page and target ~= "executor" then return nil, "page gibt es nur bei target='executor'" end
		local cmd
		if args.action == "goto" then
			if not args.cue then return nil, "goto braucht cue" end
			cmd = "Goto Cue " .. WR.num(args.cue) .. " " .. addr
		else
			if args.cue then return nil, "cue gibt es nur bei action='goto'" end
			cmd = kw .. " " .. addr
		end
		if args.fade then
			if args.action ~= "goto" and args.action ~= "top" then return nil, "fade gibt es nur bei goto und top" end
			cmd = cmd .. " Fade " .. WR.num(args.fade)
		end
		local before = WR.playState(obj0)
		local info, err, data = WR.exec(rights, cmd, { minLevel = PLAYBACK, action = args.action, confirm = args.confirm })
		if not info then return nil, err, data end
		info.before = before
		info.after = WR.playState(obj0)
		return info
	end,
})

-- ---------------------------------------------------------------- ma3_fader
-- Handbuch: keyword_fadermaster ("FaderMaster 205 At 50 Fade 5"), keyword_fadertemp, keyword_faderrate ...
local FADER_KW = { Master = "FaderMaster", X = "FaderX", Temp = "FaderTemp", Rate = "FaderRate", Speed = "FaderSpeed",
	Time = "FaderTime" }

registerTool({
	name = "ma3_fader",
	title = "Fader setzen",
	description = "Setzt einen Fader eines Executors auf einen Wert in Prozent (0-100): fader = Master (Standard), X, "
		.. "Temp, Rate, Speed oder Time. exec = Executor-Nummer, page Standard = aktuelle Page, fade = Zeit in Sekunden "
		.. "(nur Master; laut Handbuch nur bei Sequenzen und Presets, andere springen). Liefert den Faderwert vorher und nachher.",
	inputSchema = writeSchema({
		exec = obj({ type = "integer", minimum = 1, description = "Executor-Nummer, z. B. 201" }),
		page = obj({ type = "integer", minimum = 1, description = "Page (Standard: aktuelle)" }),
		value = obj({ type = "number", minimum = 0, maximum = 100, description = "Wert in Prozent" }),
		fader = obj({ type = "string", enum = arr({ "Master", "X", "Temp", "Rate", "Speed", "Time" }), default = "Master",
			description = "Welcher Fader" }),
		fade = obj({ type = "number", minimum = 0, maximum = 3600, description = "Fade-Zeit in Sekunden" }),
	}, { "exec", "value" }),
	annotations = obj({ readOnlyHint = false, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = PLAYBACK,
	covers = { { "Executor", "U" }, { "Playback", "U" } },
	handler = function(args, rights)
		local fk = FADER_KW[args.fader or "Master"]
		local e, page = WR.execHandle(args.exec, args.page)
		if not page then return nil, "Page nicht gefunden." end
		local o = e and hGet(e, "Object")
		if type(o) ~= "userdata" then return nil, "Executor " .. args.exec .. " hat kein zugewiesenes Objekt." end
		local function cur() return try(function() return o:GetFaderText({ token = fk }) end) end
		local before = cur()
		local info
		if fk == "FaderMaster" then
			local cmd = fk .. " Page " .. hNo(page) .. "." .. args.exec .. " At " .. WR.num(args.value)
			if args.fade then cmd = cmd .. " Fade " .. WR.num(args.fade) end
			local err, data
			info, err, data = WR.exec(rights, cmd, { minLevel = PLAYBACK, action = "fader", confirm = args.confirm })
			if not info then return nil, err, data end
		else
			-- Test 2.5.0.3: "FaderTemp Page 1.201 At 20" usw. bewegt den Master statt des genannten Faders ->
			-- andere Fader ueber die Objekt-API (lua_object_setfader)
			if args.fade then return nil, "fade gibt es nur fuer den Master-Fader" end
			local ok, e = pcall(function() o:SetFader({ value = args.value, token = fk }) end)
			if not ok then return nil, "SetFader fehlgeschlagen: " .. tostring(e) end
			pcall(coroutine.yield, 0.2)
			info = obj({ method = "SetFader", token = fk, value = args.value, mcp_rights = rights.name, required_level = "Playback" })
		end
		info.object = brief(o)
		info.fader = fk
		info.before = before
		info.after = cur()
		return info
	end,
})

-- ---------------------------------------------------------------- ma3_select / Programmer
-- Handbuch: keyword_fixture, keyword_group, keyword_at, keyword_attribute, keyword_clear*
registerTool({
	name = "ma3_programmer_set",
	title = "Auswaehlen und Werte setzen",
	description = "Waehlt Fixtures aus und setzt Werte im Programmer: fixtures = {from, to} (FIDs) oder group = Nummer/Name; "
		.. "dann entweder value (Prozent, mit optionalem attribute wie 'Dimmer' oder 'Pan') oder preset = {pool, id} "
		.. "(z. B. pool 4, id 1 -> 'At Preset 4.1'). clear_first leert vorher den Programmer. Ohne value/preset wird nur "
		.. "ausgewaehlt. Ergebnis: die gesendeten Befehle und die Selection danach.",
	inputSchema = writeSchema({
		fixtures = obj({ type = "object", description = "FID-Bereich {from, to}; to optional",
			properties = obj({ from = obj({ type = "integer", minimum = 1 }), to = obj({ type = "integer", minimum = 1 }) }) }),
		group = obj({ type = arr({ "integer", "string" }), description = "Gruppe (Nummer oder Name) statt fixtures" }),
		attribute = obj({ type = "string", description = "Attribut fuer value, z. B. 'Dimmer', 'Pan', 'ColorRGB_R' (Standard: Dimmer)" }),
		value = obj({ type = "number", minimum = -100000, maximum = 100000, description = "Wert (bei Dimmer Prozent)" }),
		preset = obj({ type = "object", description = "Preset {pool, id}, z. B. {pool: 4, id: 1}",
			properties = obj({ pool = obj({ type = "integer", minimum = 1 }), id = obj({ type = arr({ "integer", "string" }) }) }) }),
		clear_first = obj({ type = "boolean", default = false, description = "Vorher 'ClearAll' (Programmer leeren)" }),
	}),
	annotations = obj({ readOnlyHint = false, destructiveHint = false, idempotentHint = false, openWorldHint = false }),
	minLevel = PROGRAM,
	covers = { { "Programmer", "U" } },
	handler = function(args, rights)
		local cmds = {}
		if args.clear_first then cmds[#cmds + 1] = "ClearAll" end
		local sel
		if args.fixtures then
			local a, b = math.tointeger(args.fixtures.from), math.tointeger(args.fixtures.to)
			if not a or a < 1 then return nil, "fixtures.from muss eine FID >= 1 sein" end
			if b and b < a then return nil, "fixtures.to muss >= from sein" end
			sel = "Fixture " .. a .. ((b and b ~= a) and (" Thru " .. b) or "")
			if args.group ~= nil then return nil, "Entweder fixtures oder group, nicht beides" end
		elseif args.group ~= nil then
			local g, err = WR.ref(args.group, "group")
			if not g then return nil, err end
			sel = "Group " .. g
		end
		if args.value ~= nil and args.preset then return nil, "Entweder value oder preset, nicht beides" end
		local setPart
		if args.value ~= nil then
			if args.attribute then
				local an = trim(args.attribute)
				if not an:match("^[%w_]+$") then return nil, "attribute darf nur Buchstaben, Ziffern und _ enthalten" end
				setPart = 'Attribute "' .. an .. '" At ' .. WR.num(args.value)
			else
				setPart = "At " .. WR.num(args.value)
			end
		elseif args.preset then
			local pp = math.tointeger(args.preset.pool)
			local pid, err = WR.ref(args.preset.id, "preset.id")
			if not pp or not pid then return nil, err or "preset.pool fehlt" end
			setPart = "At Preset " .. pp .. "." .. pid
		elseif args.attribute then
			return nil, "attribute nur zusammen mit value"
		end
		if not sel and not setPart then return nil, "Nichts zu tun: fixtures/group und/oder value/preset angeben" end
		if sel and setPart and not args.attribute then cmds[#cmds + 1] = sel .. " " .. setPart
		else
			if sel then cmds[#cmds + 1] = sel end
			if setPart then cmds[#cmds + 1] = setPart end
		end
		local done = arr()
		for _, c in ipairs(cmds) do
			local info, err, data = WR.exec(rights, c, { minLevel = PROGRAM, action = "programmer", confirm = args.confirm })
			if not info then return nil, err, obj({ done = done, failed = data }) end
			done[#done + 1] = info
		end
		return obj({ commands = done, selection_count = try(SelectionCount) })
	end,
})

registerTool({
	name = "ma3_clear",
	title = "Programmer leeren",
	description = "Leert Selection und/oder Programmer: mode = clear (wie die Clear-Taste: erst Selection, dann aktive Werte, "
		.. "dann alles), selection (ClearSelection), active (ClearActive) oder all (ClearAll).",
	inputSchema = writeSchema({
		mode = obj({ type = "string", enum = arr({ "clear", "selection", "active", "all" }), default = "all", description = "Art" }),
	}),
	annotations = obj({ readOnlyHint = false, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = PROGRAM,
	covers = { { "Programmer", "D" } },
	handler = function(args, rights)
		local cmd = ({ clear = "Clear", selection = "ClearSelection", active = "ClearActive", all = "ClearAll" })[args.mode or "all"]
		local info, err, data = WR.exec(rights, cmd, { minLevel = PROGRAM, action = "clear", confirm = args.confirm })
		if not info then return nil, err, data end
		info.selection_count = try(SelectionCount)
		return info
	end,
})

-- ---------------------------------------------------------------- ma3_object (Pool-Objekte)
-- Handbuch: keyword_store (Optionen /Merge /Overwrite /Remove), keyword_label, keyword_delete, keyword_copy,
-- keyword_move. Store auf ein bestehendes Objekt oeffnet sonst ein Popup -> dann ist option Pflicht.
local OBJ_COVERS = {}
do
	local seen = {}
	for _, tn in ipairs(WR.TYPE_NAMES) do
		local a = WR.TYPES[tn].area
		if not seen[a] then seen[a] = true; OBJ_COVERS[#OBJ_COVERS + 1] = { a, "CUD" } end
	end
end

registerTool({
	name = "ma3_object",
	title = "Pool-Objekt anlegen/aendern/loeschen",
	description = "Legt Pool-Objekte an oder aendert/loescht sie: action = store (speichert den Programmer bzw. legt ein "
		.. "leeres Objekt an; bei bestehendem Objekt option merge/overwrite/remove noetig, overwrite/remove nur mit "
		.. "confirm=true), label (umbenennen, name), delete (confirm=true), copy / move (nach to_id; Ziel muss frei sein, "
		.. "sonst confirm=true und option). type = Sequence, Group, Macro, Preset (dann preset_pool), Timecode, Timer, "
		.. "World, Filter, MAtricks, Layout, View, Appearance, Page. Liefert das Objekt vorher und nachher.",
	inputSchema = writeSchema({
		action = obj({ type = "string", enum = arr({ "store", "label", "delete", "copy", "move" }), description = "Aktion" }),
		type = obj({ type = "string", enum = arr(WR.TYPE_NAMES), description = "Objekt-Typ" }),
		id = obj({ type = arr({ "integer", "string" }), description = "Nummer (oder Name bei label/delete/copy/move)" }),
		preset_pool = obj({ type = "integer", minimum = 1, maximum = 99, description = "Nur bei Preset: Preset-Pool, z. B. 4 = Color" }),
		name = obj({ type = "string", description = "Name fuer store/label" }),
		to_id = obj({ type = "integer", minimum = 1, description = "Ziel-Nummer fuer copy/move" }),
		option = obj({ type = "string", enum = arr({ "merge", "overwrite", "remove" }),
			description = "Store/Copy auf bestehendes Objekt: merge, overwrite oder remove" }),
	}, { "action", "type", "id" }),
	annotations = obj({ readOnlyHint = false, destructiveHint = true, idempotentHint = false, openWorldHint = false }),
	minLevel = PRESETS,
	levelText = "Presets fuer Presets, sonst Program",
	covers = OBJ_COVERS,
	handler = function(args, rights)
		local o, err = WR.object(args)
		if not o then return nil, err end
		local before = WR.readBack(o.h)
		local cmd, needConfirm
		local act = args.action
		local opt = args.option and ({ merge = " /Merge", overwrite = " /Overwrite", remove = " /Remove" })[args.option] or ""
		if act == "store" then
			-- "Store View n" oeffnet in grandMA3 einen Dialog (Bildschirm waehlen) und blockiert Cmd() bis zur
			-- Bedienung am Pult (Test 2.5.0.3) -> Views nur ueber die Oberflaeche speichern
			if o.t.noStore then return nil, "store ist fuer " .. args.type .. " nicht moeglich (grandMA3 fragt per Dialog nach dem Bildschirm). Views in der Oberflaeche speichern; label/delete/copy/move gehen." end
			if type(args.id) ~= "number" and not tostring(args.id):match("^%s*%d+%s*$") then return nil, "store braucht eine Nummer als id" end
			if o.h and opt == "" then
				return nil, o.addr .. " gibt es schon (" .. tostring(hName(o.h)) .. "). option merge, overwrite oder remove angeben."
			end
			cmd = "Store " .. o.addr
			if args.name then
				local n, nerr = WR.name(args.name)
				if not n then return nil, nerr end
				cmd = cmd .. " " .. n
			end
			cmd = cmd .. opt
			if args.option == "overwrite" or args.option == "remove" then needConfirm = "ueberschreibt/entfernt Inhalt" end
		else
			if not o.h then return nil, o.addr .. " gibt es nicht." end
			if act == "label" then
				local n, nerr = WR.name(args.name)
				if not n then return nil, nerr end
				cmd = "Label " .. o.addr .. " " .. n
			elseif act == "delete" then
				cmd = "Delete " .. o.addr .. " /NoConfirmation"
				needConfirm = "loescht das Objekt"
			else
				if not args.to_id then return nil, act .. " braucht to_id" end
				local dest = WR.object({ type = args.type, id = args.to_id, preset_pool = args.preset_pool })
				local verb = act == "copy" and "Copy " or "Move "
				local to = o.t.preset and (args.preset_pool .. "." .. args.to_id) or tostring(args.to_id)
				cmd = verb .. o.addr .. " At " .. (o.t.preset and ("Preset " .. to) or to)
				if dest and dest.h then
					if opt == "" then return nil, "Ziel " .. dest.addr .. " ist belegt (" .. tostring(hName(dest.h)) .. "). option angeben." end
					cmd = cmd .. opt
					needConfirm = "ueberschreibt das Ziel " .. dest.addr
				end
				if act == "copy" then cmd = cmd .. (opt == "" and " /NoConfirmation" or "") end
			end
		end
		local info, xerr, data = WR.exec(rights, cmd, { minLevel = o.t.level, action = act, confirm = args.confirm,
			needConfirm = needConfirm })
		if not info then return nil, xerr, data end
		info.before = before
		local after = WR.object({ type = args.type, id = (act == "copy" or act == "move") and args.to_id or args.id,
			preset_pool = args.preset_pool })
		if act == "label" and after and not after.h then after = WR.object({ type = args.type, id = trim(args.name), preset_pool = args.preset_pool }) end
		info.after = after and WR.readBack(after.h) or nil
		if act == "delete" then info.deleted = (after == nil or after.h == nil) end
		if act == "move" then local src = WR.object(args); info.source_empty = (src and src.h == nil) end
		return info
	end,
})

-- ---------------------------------------------------------------- ma3_cue
-- Handbuch: store_cues, keyword_store, keyword_update, keyword_label, keyword_delete, keyword_set
-- (Set Cue 1 Property "CueFade" 3)
local CUE_TIMING = { fade = "CueInFade", out_fade = "CueOutFade", delay = "CueInDelay", out_delay = "CueOutDelay" }
local TRIG_TYPES = { "Go", "Time", "Follow", "Sound", "BPM", "Timecode" }

registerTool({
	name = "ma3_cue",
	title = "Cue anlegen/aendern/loeschen",
	description = "Cues einer Sequenz: action = store (Programmer als neue Cue speichern; bestehende Cue nur mit option "
		.. "merge/overwrite/remove), update (aktive Werte in die Cue uebernehmen, Update /Merge), label (name), delete "
		.. "(confirm=true), timing (fade/out_fade/delay/out_delay in Sekunden), trigger (trig_type Go/Time/Follow/... und "
		.. "trig_time). sequence = Nummer/Name, cue = Cue-Nummer. Liefert die Cue vorher und nachher.",
	inputSchema = writeSchema({
		action = obj({ type = "string", enum = arr({ "store", "update", "label", "delete", "timing", "trigger" }), description = "Aktion" }),
		sequence = obj({ type = arr({ "integer", "string" }), description = "Sequenz-Nummer oder -Name" }),
		cue = obj({ type = "number", minimum = 0, description = "Cue-Nummer, z. B. 1 oder 2.5" }),
		name = obj({ type = "string", description = "Name fuer store/label" }),
		option = obj({ type = "string", enum = arr({ "merge", "overwrite", "remove" }), description = "Store auf bestehende Cue" }),
		fade = obj({ type = "number", minimum = 0, maximum = 3600, description = "In-Fade (CueInFade) in s" }),
		out_fade = obj({ type = "number", minimum = 0, maximum = 3600, description = "Out-Fade (CueOutFade) in s" }),
		delay = obj({ type = "number", minimum = 0, maximum = 3600, description = "In-Delay (CueInDelay) in s" }),
		out_delay = obj({ type = "number", minimum = 0, maximum = 3600, description = "Out-Delay (CueOutDelay) in s" }),
		trig_type = obj({ type = "string", enum = arr(TRIG_TYPES), description = "Trigger-Art" }),
		trig_time = obj({ type = "number", minimum = 0, maximum = 3600, description = "Trigger-Zeit in s (bei Time/Follow)" }),
	}, { "action", "sequence", "cue" }),
	annotations = obj({ readOnlyHint = false, destructiveHint = true, idempotentHint = false, openWorldHint = false }),
	minLevel = PROGRAM,
	covers = { { "Cue", "CUD" } },
	handler = function(args, rights)
		local seq, err = findSequence(type(args.sequence) == "string" and trim(args.sequence) or args.sequence)
		if not seq then return nil, err end
		local sAddr = "Sequence " .. hNo(seq)
		-- Reihenfolge Sequenz -> Cue: "Label Cue 1 Sequence 990" wirkt laut Test auf die Sequenz
		local cAddr = sAddr .. " Cue " .. WR.num(args.cue)
		local cue = WR.findCue(seq, args.cue)
		local function rb(c)
			if not c then return nil end
			local r = obj({ number = cueNumber(c), name = hName(c) and tostring(hName(c)) or nil, properties = allProps(c, { compact = true }) })
			local p = hPtr(c, 1)
			if p and hClass(p) == "Part" then r.part0 = allProps(p, { compact = true, skipCueTiming = true }) end
			return r
		end
		local before = rb(cue)
		local act = args.action
		local cmds, needConfirm = {}, nil
		if act == "store" then
			local opt = args.option and ({ merge = " /Merge", overwrite = " /Overwrite", remove = " /Remove" })[args.option] or ""
			if cue and opt == "" then return nil, "Cue " .. WR.num(args.cue) .. " gibt es schon. option merge, overwrite oder remove angeben." end
			local c = "Store " .. cAddr
			if args.name then local n, e = WR.name(args.name); if not n then return nil, e end; c = c .. " " .. n end
			cmds[1] = c .. opt
			if args.option == "overwrite" or args.option == "remove" then needConfirm = "ueberschreibt/entfernt Cue-Inhalt" end
		else
			if not cue then return nil, "Cue " .. WR.num(args.cue) .. " gibt es in " .. sAddr .. " nicht." end
			if act == "update" then
				cmds[1] = "Update " .. cAddr .. " /Merge"
			elseif act == "label" then
				local n, e = WR.name(args.name); if not n then return nil, e end
				cmds[1] = "Label " .. cAddr .. " " .. n
			elseif act == "delete" then
				cmds[1] = "Delete " .. cAddr .. " /NoConfirmation"
				needConfirm = "loescht die Cue"
			elseif act == "timing" then
				for k, prop in pairs(CUE_TIMING) do
					if args[k] ~= nil then cmds[#cmds + 1] = "Set " .. cAddr .. ' Property "' .. prop .. '" ' .. WR.num(args[k]) end
				end
				table.sort(cmds)
				if #cmds == 0 then return nil, "timing braucht fade, out_fade, delay und/oder out_delay" end
			elseif act == "trigger" then
				if args.trig_type then cmds[#cmds + 1] = "Set " .. cAddr .. ' Property "TrigType" "' .. args.trig_type .. '"' end
				if args.trig_time ~= nil then cmds[#cmds + 1] = "Set " .. cAddr .. ' Property "TrigTime" ' .. WR.num(args.trig_time) end
				if #cmds == 0 then return nil, "trigger braucht trig_type und/oder trig_time" end
			end
		end
		local done = arr()
		for _, c in ipairs(cmds) do
			local info, xerr, data = WR.exec(rights, c, { minLevel = PROGRAM, action = act, confirm = args.confirm, needConfirm = needConfirm })
			if not info then return nil, xerr, obj({ done = done, failed = data }) end
			done[#done + 1] = info
		end
		local after = WR.findCue(seq, args.cue)
		local res = obj({ sequence = brief(seq), commands = done, before = before, after = rb(after) })
		if act == "delete" then res.deleted = after == nil end
		return res
	end,
})

-- ---------------------------------------------------------------- ma3_set_property
-- Handbuch: keyword_set (Set Sequence 8 Property "Priority" "HTP")
registerTool({
	name = "ma3_set_property",
	title = "Eigenschaft setzen",
	description = "Setzt eine Eigenschaft eines Pool-Objekts per 'Set <Objekt> Property \"<Name>\" <Wert>', z. B. Sequenz "
		.. "'Priority' = 'HTP', 'Tracking' = 'No', Appearance 'Color'. type/id/preset_pool wie bei ma3_object; property "
		.. "= Eigenschaftsname (siehe ma3_get_pool_item / ma3_get_object all_properties), value = Text oder Zahl. "
		.. "Liefert den Wert vorher und nachher.",
	inputSchema = writeSchema({
		type = obj({ type = "string", enum = arr(WR.TYPE_NAMES), description = "Objekt-Typ" }),
		id = obj({ type = arr({ "integer", "string" }), description = "Nummer oder Name" }),
		preset_pool = obj({ type = "integer", minimum = 1, maximum = 99, description = "Nur bei Preset" }),
		property = obj({ type = "string", description = "Eigenschaft, z. B. 'Priority'" }),
		value = obj({ type = arr({ "string", "number", "boolean" }), description = "Neuer Wert" }),
	}, { "type", "id", "property", "value" }),
	annotations = obj({ readOnlyHint = false, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = PRESETS,
	levelText = "Presets fuer Presets, sonst Program",
	covers = { { "Sequence", "U" }, { "Appearance", "U" }, { "Timer", "U" }, { "Timecode", "U" } },
	handler = function(args, rights)
		local o, err = WR.object(args)
		if not o then return nil, err end
		if not o.h then return nil, o.addr .. " gibt es nicht." end
		local p = trim(args.property)
		if not p:match("^[%a][%w_]*$") then return nil, "property darf nur Buchstaben, Ziffern und _ enthalten" end
		if isSecretProperty(p) then return nil, "Diese Eigenschaft ist gesperrt (Passwort/Geheimnis)." end
		local v = args.value
		local vs
		if type(v) == "boolean" then vs = v and '"Yes"' or '"No"'
		elseif type(v) == "number" then vs = WR.num(v)
		else
			v = tostring(v)
			if v:find('["%c]') or #v > 128 then return nil, "value darf keine Anfuehrungszeichen/Steuerzeichen enthalten (max. 128 Zeichen)" end
			vs = '"' .. v .. '"'
		end
		local before = val(o.h, p)
		local cmd = "Set " .. o.addr .. ' Property "' .. p .. '" ' .. vs
		local info, xerr, data = WR.exec(rights, cmd, { minLevel = o.t.level, action = "set", confirm = args.confirm })
		if not info then return nil, xerr, data end
		info.property = p
		info.before = before
		info.after = val(o.h, p)
		return info
	end,
})

-- ---------------------------------------------------------------- ma3_macro (Zeilen schreiben)
-- Makrozeilen werden erst beim Ausfuehren des Makros aktiv (Ausfuehren = Admin). Anlegen/Bearbeiten = Program.
registerTool({
	name = "ma3_macro",
	title = "Makro anlegen",
	description = "Legt ein Makro mit Befehlszeilen an (oder ersetzt dessen Zeilen mit replace=true und confirm=true): "
		.. "id = Makro-Nummer, name optional, lines = Liste von Befehlen (je max. 255 Zeichen, ohne doppelte "
		.. "Anfuehrungszeichen). Das Makro wird NICHT ausgefuehrt; Ausfuehren braucht Admin (ma3_command 'Go+ Macro n'). "
		.. "Liefert die gespeicherten Zeilen.",
	inputSchema = writeSchema({
		id = obj({ type = "integer", minimum = 1, description = "Makro-Nummer" }),
		name = obj({ type = "string", description = "Name" }),
		lines = obj({ type = "array", items = obj({ type = "string" }), description = "Befehlszeilen" }),
		replace = obj({ type = "boolean", default = false, description = "Bestehendes Makro ersetzen (braucht confirm=true)" }),
	}, { "id", "lines" }),
	annotations = obj({ readOnlyHint = false, destructiveHint = true, idempotentHint = false, openWorldHint = false }),
	minLevel = PROGRAM,
	covers = { { "Macro", "CU" } },
	handler = function(args, rights)
		if #args.lines == 0 or #args.lines > 100 then return nil, "lines braucht 1 bis 100 Zeilen" end
		for i, l in ipairs(args.lines) do
			if l:find('["%c]') or #l > 255 or trim(l) == "" then
				return nil, "Zeile " .. i .. " ist leer, zu lang oder enthaelt Anfuehrungszeichen/Steuerzeichen"
			end
		end
		local pool = childByName(try(DataPool), "Macros")
		local m = childByNo(pool, args.id)
		local done = arr()
		local function run(c, extra)
			local info, xerr, data = WR.exec(rights, c, { minLevel = PROGRAM, action = "macro", confirm = args.confirm, needConfirm = extra })
			if not info then return nil, xerr, data end
			done[#done + 1] = info
			return info
		end
		if m then
			if not args.replace then return nil, "Makro " .. args.id .. " gibt es schon (" .. tostring(hName(m)) .. "). replace=true und confirm=true zum Ersetzen." end
			local ok, e, d = run("Delete Macro " .. args.id .. " /NoConfirmation", "ersetzt Makro " .. args.id)
			if not ok then return nil, e, d end
		end
		local c = "Store Macro " .. args.id
		if args.name then local n, e = WR.name(args.name); if not n then return nil, e end; c = c .. " " .. n end
		local ok, e, d = run(c)
		if not ok then return nil, e, d end
		m = childByNo(pool, args.id)
		if not m then return nil, "Makro wurde nicht angelegt.", obj({ commands = done }) end
		-- Zeilen per Objekt-API anlegen: Append() erzeugt eine MacroLine, Set("Command") setzt den Befehl
		local okL, lerr = pcall(function()
			while hCount(m) > 0 do m:Delete(1) end
			for _, l in ipairs(args.lines) do
				local line = m:Append()
				line:Set("Command", l)
			end
		end)
		local lines = arr()
		for i = 1, hCount(m) do local l = hPtr(m, i); if l then lines[#lines + 1] = val(l, "Command") or "" end end
		if not okL then return nil, "Makro angelegt, Zeilen fehlgeschlagen: " .. tostring(lerr), obj({ commands = done, lines = lines }) end
		return obj({ macro = brief(m), commands = done, lines = lines })
	end,
})

-- ---------------------------------------------------------------- ma3_assign
-- Handbuch: keyword_assign ("Assign Macro 2 At Page 1.402", "Assign Appearance 3 At Group 5")
registerTool({
	name = "ma3_assign",
	title = "Zuweisen",
	description = "Weist ein Objekt einem Executor zu (Assign <Objekt> At Page p.e) oder eine Appearance einem Pool-Objekt. "
		.. "type/id = Quelle (Sequence, Group, Macro, Preset mit preset_pool, Timecode, Timer, World, Filter, MAtricks, "
		.. "View, Appearance ...). Ziel: exec (+ page, Standard aktuelle) oder target_type/target_id. Ein belegter "
		.. "Executor wird nur mit confirm=true neu belegt. unassign=true entfernt die Zuweisung (Assign Off ... , confirm=true).",
	inputSchema = writeSchema({
		type = obj({ type = "string", enum = arr(WR.TYPE_NAMES), description = "Quell-Typ" }),
		id = obj({ type = arr({ "integer", "string" }), description = "Quell-Nummer oder -Name" }),
		preset_pool = obj({ type = "integer", minimum = 1, maximum = 99, description = "Nur bei Preset" }),
		exec = obj({ type = "integer", minimum = 1, description = "Ziel-Executor, z. B. 201" }),
		page = obj({ type = "integer", minimum = 1, description = "Ziel-Page (Standard: aktuelle)" }),
		target_type = obj({ type = "string", enum = arr(WR.TYPE_NAMES), description = "Ziel-Typ (statt exec), z. B. Group" }),
		target_id = obj({ type = arr({ "integer", "string" }), description = "Ziel-Nummer/-Name" }),
		unassign = obj({ type = "boolean", default = false, description = "Zuweisung entfernen (Assign Off)" }),
	}, { "type", "id" }),
	annotations = obj({ readOnlyHint = false, destructiveHint = true, idempotentHint = true, openWorldHint = false }),
	minLevel = PROGRAM,
	covers = { { "Executor", "U" } },
	handler = function(args, rights)
		local o, err = WR.object(args)
		if not o then return nil, err end
		if not o.h then return nil, o.addr .. " gibt es nicht." end
		local dest, destH, needConfirm, before
		if args.exec then
			if args.target_type then return nil, "Entweder exec oder target_type" end
			local e, page = WR.execHandle(args.exec, args.page)
			if not page then return nil, "Page nicht gefunden." end
			dest = "Page " .. hNo(page) .. "." .. args.exec
			local cur = e and hGet(e, "Object")
			before = type(cur) == "userdata" and brief(cur) or nil
			if before and not args.unassign then needConfirm = "belegt " .. dest .. " neu (bisher " .. tostring(before.name) .. ")" end
			destH = function() local e2 = WR.execHandle(args.exec, hNo(page)); local x = e2 and hGet(e2, "Object"); return type(x) == "userdata" and brief(x) or nil end
		elseif args.target_type then
			local t, terr = WR.object({ type = args.target_type, id = args.target_id, preset_pool = args.preset_pool })
			if not t then return nil, terr end
			if not t.h then return nil, t.addr .. " gibt es nicht." end
			dest = t.addr
			destH = function() return WR.readBack(t.h) end
			before = destH()
		else
			return nil, "Ziel fehlt: exec oder target_type/target_id"
		end
		if args.unassign then needConfirm = "entfernt die Zuweisung" end
		local cmd = "Assign " .. (args.unassign and "Off " or "") .. o.addr .. " At " .. dest
		-- Executor leeren: "Assign Off <Objekt> At Page p.e" meldet OK, wirkt aber nicht (Test 2.5.0.3);
		-- "Delete Page p.e" entfernt nur die Zuweisung, das Objekt bleibt
		if args.unassign and args.exec then cmd = "Delete " .. dest .. " /NoConfirmation" end
		local info, xerr, data = WR.exec(rights, cmd, { minLevel = PROGRAM, action = "assign", confirm = args.confirm, needConfirm = needConfirm })
		if not info then return nil, xerr, data end
		info.before = before
		info.after = destH()
		return info
	end,
})

-- ---------------------------------------------------------------- ma3_patch (Fixtures)
-- Adresse aendern ueber die Fixture-Eigenschaft "Patch" (Set Fixture 101 Property "Patch" "2.001"), Name per Label.
-- Neue Fixtures anlegen (Fixture-Typ, Mode) bleibt dem Patch-Menue bzw. ma3_command vorbehalten.
registerTool({
	name = "ma3_patch",
	title = "Patch aendern",
	description = "Patch bestehender Fixtures: action = address (DMX-Adresse setzen, address = 'Universum.Adresse' wie "
		.. "'2.001'; Verschieben braucht confirm=true), unpatch (Adresse entfernen, confirm=true), label (name). "
		.. "Fixtures anlegen/loeschen geht nur im Patch-Menue (ueber die Lua-API in 2.5 nicht zuverlaessig). "
		.. "Liefert die Fixture vorher und nachher.",
	inputSchema = writeSchema({
		action = obj({ type = "string", enum = arr({ "address", "unpatch", "label" }), description = "Aktion" }),
		fid = obj({ type = "integer", minimum = 1, description = "Fixture-ID" }),
		address = obj({ type = "string", description = "DMX-Adresse 'Universum.Adresse', z. B. '2.001'" }),
		name = obj({ type = "string", description = "Name fuer label" }),
	}, { "action", "fid" }),
	annotations = obj({ readOnlyHint = false, destructiveHint = true, idempotentHint = false, openWorldHint = false }),
	minLevel = SETUP,
	covers = { { "Patch/Fixture", "U" } },
	handler = function(args, rights)
		local f = findFixture(args.fid)
		if not f then return nil, "Fixture " .. args.fid .. " nicht gefunden." end
		local function rb(h) if not h then return nil end
			return obj({ fid = args.fid, name = hName(h) and tostring(hName(h)) or nil, patch = val(h, "Patch") }) end
		local before = rb(f)
		local addr = "Fixture " .. args.fid
		local cmd, needConfirm
		if args.action == "address" then
			local u, a = tostring(args.address or ""):match("^%s*(%d+)%.(%d+)%s*$")
			u, a = tonumber(u), tonumber(a)
			if not u or u < 1 or u > 1024 or a < 1 or a > 512 then return nil, "address muss 'Universum.Adresse' sein, z. B. '2.001' (1-1024 . 1-512)" end
			cmd = "Set " .. addr .. ' Property "Patch" "' .. u .. "." .. string.format("%03d", a) .. '"'
			if before.patch and before.patch ~= "" then needConfirm = "verschiebt die Fixture von " .. before.patch end
		elseif args.action == "unpatch" then
			cmd = "Set " .. addr .. ' Property "Patch" ""'
			needConfirm = "entfernt die DMX-Adresse"
		elseif args.action == "label" then
			local n, e = WR.name(args.name); if not n then return nil, e end
			cmd = "Label " .. addr .. " " .. n
		end
		local info, xerr, data = WR.exec(rights, cmd, { minLevel = SETUP, action = args.action, confirm = args.confirm, needConfirm = needConfirm })
		if not info then return nil, xerr, data end
		info.before = before
		local after = findFixture(args.fid)
		info.after = rb(after)
		return info
	end,
})

-- ma3_oops bewusst entfernt: "Oops" per Cmd() hatte im Test (2.5.0.3) keine sichtbare Wirkung, und welche
-- Aktion rueckgaengig gemacht wird, laesst sich ueber die Lua-API nicht lesen -> unvorhersehbar.

-- ---------------------------------------------------------------- ma3_save_show
-- Handbuch: keyword_saveshow (SaveShow ["Name"]). Mit name wird unter neuem Namen gespeichert; die geladene Show
-- heisst danach so. Einen bestehenden Showfile-Namen zu ueberschreiben lehnt das Tool ab.
local function showFileExists(name)
	local p = try(function() return GetPath(Enums.PathType.Shows) end) or try(GetPath, "shows")
	if not p or not io or not io.open then return nil, nil end
	local path = tostring(p):gsub("[/\\]+$", "") .. "/" .. name .. ".show"
	local f = io.open(path, "rb")
	if f then f:close() return true, path end
	return false, path
end

registerTool({
	name = "ma3_save_show",
	title = "Show speichern",
	description = "Speichert die geladene Show (SaveShow). Ohne name unter dem aktuellen Namen, mit name unter einem NEUEN "
		.. "Namen (die geladene Show heisst danach so; bestehende Showdateien werden nicht ueberschrieben). Immer nur mit "
		.. "confirm=true. Neue Show und Show laden bleiben bewusst ma3_command vorbehalten.",
	inputSchema = writeSchema({
		name = obj({ type = "string", description = "Optional: neuer Showname (Buchstaben, Ziffern, Leerzeichen, - und _)" }),
	}),
	annotations = obj({ readOnlyHint = false, destructiveHint = true, idempotentHint = true, openWorldHint = false }),
	minLevel = ADMIN,
	covers = { { "Showfile", "CU" } },
	handler = function(args, rights)
		local cmd, why = "SaveShow", "speichert die Show und ueberschreibt die Datei"
		local target
		if args.name ~= nil then
			local n = trim(args.name)
			if n == "" or #n > 64 or not n:match("^[%w][%w _%-]*$") then
				return nil, "name darf nur Buchstaben, Ziffern, Leerzeichen, - und _ enthalten (max. 64 Zeichen)"
			end
			local exists, path = showFileExists(n)
			if exists == nil then return nil, "Showordner nicht lesbar - Speichern unter neuem Namen abgelehnt (keine Pruefung moeglich)." end
			if exists then return nil, "Eine Show '" .. n .. "' gibt es schon (" .. tostring(path) .. "). Anderen Namen waehlen." end
			cmd = 'SaveShow "' .. n .. '"'
			why = "speichert die Show als neue Datei '" .. n .. "'"
			target = path
		end
		local info, err, data = WR.exec(rights, cmd, { minLevel = ADMIN, action = "save", confirm = args.confirm, needConfirm = why })
		if not info then return nil, err, data end
		info.file = target
		if target then info.file_exists = (showFileExists(trim(args.name))) end
		info.showfile_status = try(GetShowFileStatus)
		info.unsaved_changes = try(NeedShowSave)
		return info
	end,
})

local function toolDescription(t)
	return t.description .. " Mindest-Rechtestufe: " .. (t.levelText or levelName(t.minLevel or ADMIN)) .. "."
end

local function toolsListResult()
	local list = arr()
	for _, t in ipairs(TOOLS) do
		list[#list + 1] = obj({
			name = t.name, title = t.title, description = toolDescription(t),
			inputSchema = t.inputSchema, annotations = t.annotations,
		})
	end
	return obj({ tools = list })
end

-- ================================================================ CRUD-Abdeckung (GET /coverage, /coverage.json)
-- Wird aus der Tool-Tabelle erzeugt: jedes Tool traegt in "covers" die Bereiche und Operationen (C/R/U/D),
-- die es mit strukturiertem Ergebnis abdeckt. AREAS ist die Gesamtliste aller Bereiche, auch der noch nicht
-- abgedeckten, damit Luecken sichtbar sind. GENERIC zeigt, was nur ueber die generischen Tools geht:
-- ma3_command (Befehlszeile, Rueckmeldung nur OK/Fehler) bzw. ma3_get_object (roher Objektbaum).
-- Mindeststufen fuer ma3_command aus der Tabelle KW (oben).
local AREAS = {
	{ id = "Sequence",      label = "Sequenzen",                    cmd = "CUD", tree = true, lvl = "Program" },
	{ id = "Cue",           label = "Cues",                         cmd = "CUD", tree = true, lvl = "Program" },
	{ id = "Playback",      label = "Playback (Go, Off, laufend?)", cmd = "U",   tree = true, lvl = "Playback" },
	{ id = "Executor",      label = "Executors & Pages",            cmd = "CUD", tree = true, lvl = "Program" },
	{ id = "Preset",        label = "Presets",                      cmd = "CUD", tree = true, lvl = "Presets/Program" },
	{ id = "Group",         label = "Gruppen",                      cmd = "CUD", tree = true, lvl = "Program" },
	{ id = "Macro",         label = "Makros",                       cmd = "CUD", tree = true, lvl = "Program (Ausfuehren: Admin)" },
	{ id = "Programmer",    label = "Programmer & Selection",       cmd = "UD",  tree = false, lvl = "Program" },
	{ id = "Patch/Fixture", label = "Patch & Fixtures",             cmd = "CUD", tree = true, lvl = "Setup" },
	{ id = "FixtureType",   label = "Fixture-Typen",                cmd = "CUD", tree = true, lvl = "Setup" },
	{ id = "DMX",           label = "DMX-Ausgang",                  cmd = "",    tree = false },
	{ id = "Timecode",      label = "Timecode",                     cmd = "CUD", tree = true, lvl = "Program" },
	{ id = "Timer",         label = "Timer",                        cmd = "CUD", tree = true, lvl = "Program" },
	{ id = "World/Filter",  label = "Worlds & Filter",              cmd = "CUD", tree = true, lvl = "Program" },
	{ id = "MAtricks",      label = "MAtricks",                     cmd = "CUD", tree = true, lvl = "Program" },
	{ id = "View/Layout",   label = "Views & Layouts",              cmd = "CUD", tree = true, lvl = "Program" },
	{ id = "Appearance",    label = "Appearances",                  cmd = "CUD", tree = true, lvl = "Program" },
	{ id = "Plugin",        label = "Plugins",                      cmd = "CUD", tree = true, lvl = "Admin" },
	{ id = "User",          label = "User & Profile",               cmd = "CUD", tree = true, lvl = "Admin" },
	{ id = "Showfile",      label = "Showfile",                     cmd = "CU",  tree = false, lvl = "Admin" },
	{ id = "Masters",       label = "Master (Grand, Speed, Rate)",  cmd = "U",   tree = true, lvl = "Playback" },
	{ id = "Network",       label = "Netzwerk & Session",           cmd = "U",   tree = true, lvl = "Admin" },
	{ id = "System",        label = "System (Version, Host)",       cmd = "",    tree = true },
	{ id = "Search",        label = "Suche ueber Pools & Patch",    cmd = "",    tree = false },
	{ id = "Rights",        label = "MCP-Rechte & Befehlspruefung", cmd = "",    tree = false },
}
local OPS = { "C", "R", "U", "D" }
local OP_TEXT = { C = "Create", R = "Read", U = "Update", D = "Delete" }

-- Hinweise zur Abdeckung (Quelle: docs/analysis/read-inventory.md). Als Daten neben AREAS, damit Tabelle und
-- Begruendungen zusammen gepflegt werden. AREA_NOTES: Grenzen eines Bereichs; CELL_NOTES: Grund fuer graue/gelbe Zellen.
local NOTES = {
	{ id = "generic", title = "Nur generisch ueber ma3_command",
		text = "Die Operation geht ueber die Befehlszeile (ma3_command), mit Rechtepruefung und confirm-Schutz. grandMA3 meldet dabei nur OK oder einen Fehler zurueck; ein eigenes Tool mit strukturiertem Ergebnis gibt es dafuer noch nicht." },
	{ id = "untested_write", title = "Teststand der Schreib-Tools",
		text = "Alle Aktionen in einer Show-Kopie getestet (siehe docs/test-report.md). ma3_save_show: Ablehnung ohne Rechte/confirm getestet; Speichern unter aktuellem Namen vom Nutzer ueber die Uebersichtsseite ausgeloest (Datei aktualisiert). Speichern unter neuem Namen noch ungeprueft. Store View ist gesperrt, weil grandMA3 dabei einen Dialog oeffnet." },
	{ id = "patch_add_delete", title = "Fixtures anlegen/loeschen nur im Patch-Menue",
		text = "Test 2.5.0.3: AddFixtures ausserhalb des Patch-Menues legt Fixtures ohne Typ/Mode an; 'Delete Fixture n' und Object:Delete entfernen sie nicht. Anlegen und Loeschen deshalb im Patch-Menue; ma3_patch aendert Adresse, Unpatch und Namen." },
	{ id = "oops", title = "Oops nicht als Tool",
		text = "Oops/Undo per Lua-Cmd() hatte im Test keine sichtbare Wirkung, und welche Aktion rueckgaengig gemacht wuerde, ist nicht lesbar. Deshalb kein eigenes Tool; ma3_command 'Oops' bleibt moeglich." },
	{ id = "na", title = "Fachlich nicht vorgesehen",
		text = "Fuer diesen Bereich gibt es die Operation nicht, z. B. Playback-Zustand anlegen/loeschen, System-Info aendern oder eine Suche loeschen." },
	{ id = "programmer_values", title = "Programmer-Werte nicht lesbar",
		text = "Die Lua-API 2.5 hat keine dokumentierte Funktion, die Programmer-Werte je Fixture und Attribut liefert. Lesbar sind Selection, Programmer-Objekte und ihre Eigenschaften; Ausgangswerte ersatzweise ueber ma3_get_dmx / ma3_get_fixture." },
	{ id = "dmx_granted", title = "DMX nur bei freigegebenen Universen",
		text = "GetDMXUniverse/GetDMXValue liefern nur fuer Universen mit Ausgabe-Freigabe (Granted=Yes) Werte. Auf dem onPC ohne Node sind gepatchte Universen oft nicht freigegeben; das Tool meldet das." },
	{ id = "dmx_break", title = "DMX-Breaks > 1",
		text = "Die Adresse weiterer DMX-Breaks steht nicht in der Patch-Eigenschaft; solche Kanaele kommen ohne Adresse und Wert." },
	{ id = "dmx_write", title = "DMX direkt schreiben",
		text = "Der DMX-Ausgang ergibt sich aus Playbacks und Programmer. Direktes Setzen von DMX-Werten ist nicht vorgesehen." },
	{ id = "list_output", title = "Textausgaben von Befehlen",
		text = "Cmd() liefert nur OK/Fehler. Ausgaben von List, Info usw. landen in der Command Line History und sind nicht lesbar; Daten kommen deshalb ueber die Lese-Tools." },
	{ id = "undo", title = "Undo-/Oops-Liste",
		text = "Fuer die Undo-Liste gibt es in der Lua-API 2.5 keine Lese-Funktion." },
	{ id = "secrets", title = "Bewusst verborgen",
		text = "Passwoerter, PINs und Tokens werden nie ausgegeben (<verborgen>), Plugin-Code ebenfalls nicht (nur Komponenten und Dateinamen)." },
	{ id = "showfile_delete", title = "Showdatei loeschen",
		text = "Das Loeschen von Showdateien ist ueber den MCP-Server nicht vorgesehen." },
}
local NOTE_BY_ID = {}
for _, n in ipairs(NOTES) do NOTE_BY_ID[n.id] = n end
local AREA_NOTES = {
	Programmer = { "programmer_values" }, DMX = { "dmx_granted", "dmx_break" }, User = { "secrets" },
	["Patch/Fixture"] = { "patch_add_delete" },
	Plugin = { "secrets" }, System = { "list_output", "undo" },
}
local CELL_NOTES = {
	DMX = { C = "dmx_write", U = "dmx_write", D = "dmx_write" },
	Showfile = { D = "showfile_delete" },
}

local function cellNote(areaId, op, status)
	local n = CELL_NOTES[areaId] and CELL_NOTES[areaId][op]
	if n then return NOTE_BY_ID[n] end
	if status == "generic" then return NOTE_BY_ID.generic end
	if status == "none" then return NOTE_BY_ID.na end
	return nil
end

local function coverageData()
	local areas = {}
	local byId = {}
	for _, a in ipairs(AREAS) do
		local row = { area = a, cells = {} }
		for _, op in ipairs(OPS) do
			local g = {}
			if a.cmd:find(op, 1, true) then g[#g + 1] = "ma3_command" end
			if op == "R" and a.tree then g[#g + 1] = "ma3_get_object" end
			row.cells[op] = { tools = {}, generic = g }
		end
		areas[#areas + 1] = row
		byId[a.id] = row
	end
	local tools = {}
	for _, t in ipairs(TOOLS) do
		local opsSet, list = {}, {}
		for _, c in ipairs(t.covers or {}) do
			local row = byId[c[1]]
			if row then
				for op in tostring(c[2]):gmatch("[CRUD]") do
					local cell = row.cells[op]
					cell.tools[#cell.tools + 1] = t.name
					opsSet[op] = true
				end
			else
				log("covers von %s nennt unbekannten Bereich %s", t.name, tostring(c[1]))
			end
			list[#list + 1] = { area = c[1], ops = c[2] }
		end
		local ops = ""
		for _, op in ipairs(OPS) do if opsSet[op] then ops = ops .. op end end
		tools[#tools + 1] = { tool = t, ops = ops, covers = list }
	end
	return areas, tools
end

local function coverageJson()
	local areas, tools = coverageData()
	local outAreas, outTools = arr(), arr()
	for _, row in ipairs(areas) do
		local ops = obj()
		for _, op in ipairs(OPS) do
			local c = row.cells[op]
			ops[op] = obj({ tools = arr(c.tools), generic = arr(c.generic),
				status = (#c.tools > 0 and "tool") or (#c.generic > 0 and "generic") or "none" })
		end
		local notes = arr()
		for _, nid in ipairs(AREA_NOTES[row.area.id] or {}) do notes[#notes + 1] = nid end
		for _, op in ipairs(OPS) do
			local st = ops[op].status
			local n = cellNote(row.area.id, op, st)
			if n and st ~= "tool" then ops[op].note = n.id end
		end
		outAreas[#outAreas + 1] = obj({ id = row.area.id, label = row.area.label, command_level = row.area.lvl, ops = ops,
			notes = #notes > 0 and notes or nil })
	end
	for _, t in ipairs(tools) do
		local cv = arr()
		for _, c in ipairs(t.covers) do cv[#cv + 1] = obj({ area = c.area, ops = c.ops }) end
		outTools[#outTools + 1] = obj({ name = t.tool.name, title = t.tool.title,
			min_level = t.tool.levelText or levelName(t.tool.minLevel or ADMIN), ops = t.ops, covers = cv,
			generic = t.tool.generic or nil })
	end
	local notes = arr()
	for _, n in ipairs(NOTES) do notes[#notes + 1] = obj({ id = n.id, title = n.title, text = n.text }) end
	return obj({ server = SERVER_NAME, version = SERVER_VERSION, ma3 = try(Version),
		generated = os.date("%Y-%m-%d %H:%M:%S"), areas = outAreas, tools = outTools, notes = notes })
end

local function esc(s)
	return (tostring(s or ""):gsub("[&<>\"]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;" }))
end

local COVERAGE_CSS = [==[
:root{--bg:#f6f7f9;--card:#fff;--fg:#1d2330;--muted:#5b6475;--line:#dde1e8;--accent:#2557d6;
--ok:#1f7a4d;--okbg:#e3f4ea;--gen:#7a5600;--genbg:#fbf0d9;--none:#8a93a3;--nonebg:#f1f2f5}
@media (prefers-color-scheme:dark){:root{--bg:#14171c;--card:#1d2128;--fg:#e6e8ec;--muted:#9aa3b2;--line:#2e343e;--accent:#7aa2ff;
--ok:#5cc38f;--okbg:#1c3327;--gen:#e5b04f;--genbg:#3a2f18;--none:#6b7383;--nonebg:#20242b}}
*{box-sizing:border-box}body{margin:0;font:14px/1.5 system-ui,"Segoe UI",sans-serif;background:var(--bg);color:var(--fg)}
main{max-width:1150px;margin:0 auto;padding:28px 20px 60px}h1{font-size:24px;margin:0 0 4px}h2{font-size:18px;margin:30px 0 8px}
a{color:var(--accent)}.muted{color:var(--muted)}code{font-family:ui-monospace,Consolas,monospace;font-size:12.5px}
.wrap{overflow-x:auto}table{width:100%;border-collapse:collapse;background:var(--card);border:1px solid var(--line)}
th,td{padding:7px 9px;border:1px solid var(--line);text-align:left;vertical-align:top}th{background:var(--bg);color:var(--muted);font-size:12.5px}
td.op{width:17%}.ok{background:var(--okbg);color:var(--ok)}.ok code{color:var(--ok);font-weight:600}
.gen{color:var(--gen);background:repeating-linear-gradient(135deg,var(--genbg) 0 8px,transparent 8px 14px)}
.none{background:var(--nonebg);color:var(--none);text-align:center}
.legend{display:flex;flex-wrap:wrap;gap:8px 16px;margin:12px 0}.legend span.sw{display:inline-block;width:28px;height:14px;border:1px solid var(--line);vertical-align:-2px;margin-right:6px}
.stat{display:flex;gap:12px;flex-wrap:wrap;margin:10px 0}.stat div{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:8px 14px}
.stat b{font-size:20px;display:block}
]==]

local function slug(s) return (tostring(s):gsub("[^%w_]+", "-")) end

-- snapshot = true: Links fuer die gespeicherte Kopie im Repo (docs/mcp-tools.html, analysis/read-inventory.md)
local function coverageHtml(snapshot)
	local areas, tools = coverageData()
	local toolsPage = snapshot and "mcp-tools.html" or "/"
	local out = {}
	local function w(s) out[#out + 1] = s end
	local function toolLink(n) return '<a href="' .. toolsPage .. '#tool-' .. esc(n) .. '"><code>' .. esc(n) .. '</code></a>' end
	local function noteLink(n, label)
		return '<a href="#note-' .. n.id .. '" title="' .. esc(n.title .. ': ' .. n.text) .. '">' .. (label or esc(n.title)) .. '</a>'
	end
	local cnt = { tool = 0, generic = 0, none = 0 }
	for _, row in ipairs(areas) do
		for _, op in ipairs(OPS) do
			local c = row.cells[op]
			if #c.tools > 0 then cnt.tool = cnt.tool + 1 elseif #c.generic > 0 then cnt.generic = cnt.generic + 1 else cnt.none = cnt.none + 1 end
		end
	end
	w('<!DOCTYPE html>\n<html lang="de"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">')
	w('<title>grandMA3 MCP &ndash; CRUD-Abdeckung</title><style>' .. COVERAGE_CSS
		.. '.note{font-size:12px;margin-top:3px}.note a{color:inherit}section.n{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:8px 14px;margin:0 0 8px}section.n h3{margin:0 0 4px;font-size:14px}:target{outline:2px solid var(--accent)}'
		.. '</style></head><body><main>')
	w('<h1>grandMA3 MCP &ndash; CRUD-Abdeckung</h1>')
	w('<div class="muted">' .. esc(SERVER_NAME) .. ' ' .. esc(SERVER_VERSION) .. ' &middot; grandMA3 ' .. esc(try(Version) or "?")
		.. ' &middot; erzeugt ' .. esc(os.date("%Y-%m-%d %H:%M:%S")) .. ' &middot; ' .. #TOOLS .. ' Tools &middot; '
		.. '<a href="' .. toolsPage .. '">Tool-&Uuml;bersicht</a> &middot; <a href="#hinweise">Hinweise</a> &middot; '
		.. '<a href="' .. (snapshot and "mcp-coverage.json" or "/coverage.json") .. '">coverage.json</a>'
		.. (snapshot and ' &middot; <a href="analysis/read-inventory.md">Lese-Inventar</a>' or '') .. '</div>')
	w('<div class="stat"><div><b>' .. cnt.tool .. '</b>Zellen mit eigenem Tool</div><div><b>' .. cnt.generic
		.. '</b>nur generisch&nbsp;&sup1;</div><div><b>' .. cnt.none .. '</b>nicht abgedeckt</div></div>')
	w('<div class="legend"><span><span class="sw ok"></span>eigenes Tool (Name f&uuml;hrt zur Beschreibung)</span>'
		.. '<span><span class="sw gen"></span>nur &uuml;ber generische Tools&nbsp;&sup1;</span>'
		.. '<span><span class="sw none"></span>nicht m&ouml;glich / nicht vorgesehen</span>'
		.. '<span class="muted">Grund: Maus &uuml;ber die Zelle oder Link anklicken</span></div>')
	w('<h2>Bereiche</h2><div class="wrap"><table><thead><tr><th>Bereich</th>')
	for _, op in ipairs(OPS) do w('<th>' .. op .. ' &ndash; ' .. OP_TEXT[op] .. '</th>') end
	w('<th>Stufe f&uuml;r &Auml;nderungen per Befehl</th></tr></thead><tbody>')
	for _, row in ipairs(areas) do
		local id = row.area.id
		local lim = {}
		for _, nid in ipairs(AREA_NOTES[id] or {}) do lim[#lim + 1] = noteLink(NOTE_BY_ID[nid]) end
		w('<tr id="area-' .. slug(id) .. '"><td><b>' .. esc(row.area.label) .. '</b><br><span class="muted"><code>' .. esc(id) .. '</code></span>'
			.. (#lim > 0 and ('<div class="note">&#9888; ' .. table.concat(lim, ', ') .. '</div>') or '') .. '</td>')
		for _, op in ipairs(OPS) do
			local c = row.cells[op]
			local status = (#c.tools > 0 and "tool") or (#c.generic > 0 and "generic") or "none"
			local n = cellNote(id, op, status)
			if status == "tool" then
				local names = {}
				for _, nm in ipairs(c.tools) do names[#names + 1] = toolLink(nm) end
				w('<td class="op ok">' .. table.concat(names, '<br>') .. '</td>')
			elseif status == "generic" then
				local names = {}
				for _, nm in ipairs(c.generic) do names[#names + 1] = toolLink(nm) .. '&nbsp;&sup1;' end
				w('<td class="op gen" title="' .. esc(n.text) .. '">' .. table.concat(names, '<br>')
					.. '<div class="note">' .. noteLink(n, 'Warum?') .. '</div></td>')
			else
				w('<td class="op none" title="' .. esc(n.text) .. '">' .. noteLink(n, '&ndash;') .. '</td>')
			end
		end
		w('<td class="muted">' .. esc(row.area.lvl or "&ndash;"):gsub("&amp;ndash;", "&ndash;") .. '</td></tr>')
	end
	w('</tbody></table></div>')
	w('<p class="muted">&sup1; <code>ma3_command</code> f&uuml;hrt beliebige Befehle der Befehlszeile aus und deckt damit technisch fast alles ab, '
		.. 'liefert aber nur OK/Fehler zur&uuml;ck (Textausgaben wie <code>List</code> nicht). <code>ma3_get_object</code> liest den rohen '
		.. 'Objektbaum ohne Aufbereitung. Beide pr&uuml;fen die Rechtestufe des Users &bdquo;MCP&ldquo;; l&ouml;schende Befehle brauchen confirm=true.</p>')
	w('<h2>Tools</h2><div class="wrap"><table><thead><tr><th>Tool</th><th>Titel</th><th>Mindeststufe</th><th>CRUD</th><th>Bereiche</th></tr></thead><tbody>')
	for _, t in ipairs(tools) do
		local cv = {}
		for _, c in ipairs(t.covers) do cv[#cv + 1] = '<a href="#area-' .. slug(c.area) .. '">' .. esc(c.area) .. '</a>&nbsp;(' .. esc(c.ops) .. ')' end
		local ops = t.ops ~= "" and t.ops or (t.tool.generic and ('generisch: ' .. esc(t.tool.generic)) or "&ndash;")
		w('<tr><td>' .. toolLink(t.tool.name) .. '</td><td>' .. esc(t.tool.title) .. '</td><td>'
			.. esc(t.tool.levelText or levelName(t.tool.minLevel or ADMIN)) .. '</td><td>' .. ops .. '</td><td>'
			.. (#cv > 0 and table.concat(cv, ', ') or '&ndash;') .. '</td></tr>')
	end
	w('</tbody></table></div>')
	w('<h2 id="hinweise">Hinweise und Grenzen</h2>')
	for _, n in ipairs(NOTES) do
		w('<section class="n" id="note-' .. n.id .. '"><h3>' .. esc(n.title) .. '</h3><div>' .. esc(n.text) .. '</div></section>')
	end
	w('<p class="muted">Ausf&uuml;hrlich: ' .. (snapshot and '<a href="analysis/read-inventory.md">docs/analysis/read-inventory.md</a>'
		or '<code>docs/analysis/read-inventory.md</code> im Repo') .. '.</p>')
	w('<p class="muted">Diese Seite erzeugt das Plugin aus dem Feld <code>covers</code> jedes Tools und den Listen <code>AREAS</code>/<code>NOTES</code> '
		.. 'in <code>ma3_mcp.lua</code>. Schnappschuss im Repo: <code>docs/mcp-coverage.html</code> (aktualisieren mit '
		.. '<code>tools/update-coverage.ps1</code>).</p></main></body></html>')
	return table.concat(out)
end

-- ================================================================ Argument-Pruefung (Teilmenge von JSON Schema)

local function typeOk(expected, v)
	if expected == "string" then return type(v) == "string"
	elseif expected == "boolean" then return type(v) == "boolean"
	elseif expected == "number" then return type(v) == "number"
	elseif expected == "integer" then return type(v) == "number" and math.tointeger(v) ~= nil
	elseif expected == "array" then return type(v) == "table"
	elseif expected == "object" then return type(v) == "table"
	end
	return true
end

local function validateArgs(schema, args)
	local props = schema.properties or {}
	if schema.required then
		for _, r in ipairs(schema.required) do
			if args[r] == nil then return false, "Pflichtparameter fehlt: " .. r end
		end
	end
	for k, v in pairs(args) do
		local p = props[k]
		if not p then
			if schema.additionalProperties == false then return false, "Unbekannter Parameter: " .. tostring(k) end
		else
			if p.type and not typeOk(p.type, v) then
				return false, "Parameter '" .. k .. "' muss vom Typ " .. p.type .. " sein"
			end
			if p.enum then
				local found = false
				for _, e in ipairs(p.enum) do if e == v then found = true end end
				if not found then return false, "Parameter '" .. k .. "' hat einen ungueltigen Wert" end
			end
			if type(v) == "number" then
				if p.minimum and v < p.minimum then return false, "Parameter '" .. k .. "' ist zu klein (min " .. p.minimum .. ")" end
				if p.maximum and v > p.maximum then return false, "Parameter '" .. k .. "' ist zu gross (max " .. p.maximum .. ")" end
				if p.type == "integer" then args[k] = math.tointeger(v) end
			end
			if p.type == "array" and p.items and p.items.type then
				for _, item in ipairs(v) do
					if not typeOk(p.items.type, item) then
						return false, "Elemente von '" .. k .. "' muessen vom Typ " .. p.items.type .. " sein"
					end
				end
			end
		end
	end
	return true
end

-- ================================================================ JSON-RPC / MCP

local sessions = {}
local function newSessionId()
	local t = {}
	for i = 1, 32 do t[i] = string.format("%x", math.random(0, 15)) end
	return table.concat(t)
end

local function rpcError(id, code, message, data)
	local e = obj({ code = code, message = message })
	if data ~= nil then e.data = data end
	-- JSON-RPC 2.0: ist die id unbekannt (z. B. Parse error), muss "id": null gesendet werden
	if id == nil then id = JSON_NULL end
	return obj({ jsonrpc = "2.0", id = id, error = e })
end

local function rpcResult(id, result)
	return obj({ jsonrpc = "2.0", id = id, result = result })
end

local function callTool(params)
	if type(params) ~= "table" or type(params.name) ~= "string" then
		return nil, -32602, "params.name fehlt"
	end
	local tool = TOOLS_BY_NAME[params.name]
	if not tool then return nil, -32602, "Unbekanntes Tool: " .. params.name end
	local args = params.arguments
	if args == nil then args = {} end
	if type(args) ~= "table" then return nil, -32602, "params.arguments muss ein Objekt sein" end
	local valid, why = validateArgs(tool.inputSchema, args)
	if not valid then return nil, -32602, why end

	-- Rechtestufe des Users "MCP" bei jedem Aufruf frisch lesen
	local okR, rights = pcall(mcpRights)
	if not okR or type(rights) ~= "table" then rights = { present = false, level = VIEW, name = "View" } end
	local need = tool.minLevel or ADMIN
	local ok, data, errMsg, errData
	if rights.level < need then
		ok, data, errMsg = true, nil, rightsDenied(need, rights, "Das Tool " .. tool.name)
	else
		ok, data, errMsg, errData = pcall(tool.handler, args, rights)
	end
	local isError, payload, text = false, nil, nil
	if not ok then
		isError, text = true, "Fehler im Tool: " .. tostring(data)
	elseif data == nil then
		isError, text, payload = true, tostring(errMsg or "Unbekannter Fehler"), errData
	elseif type(data) == "table" then
		payload = data
	else
		text = tostring(data)
	end
	if payload ~= nil and text == nil then text = encode(payload) end
	local result = obj({ content = arr({ obj({ type = "text", text = text or "" }) }), isError = isError })
	if type(payload) == "table" and not isArray(payload) then result.structuredContent = payload end
	return result
end

-- verarbeitet eine JSON-RPC-Nachricht; gibt (Antworttabelle oder nil, zusaetzliche Header) zurueck
local function handleMessage(msg)
	local headers = {}
	if type(msg) ~= "table" or isArray(msg) then
		return rpcError(nil, -32600, "Invalid Request"), headers
	end
	if msg.jsonrpc ~= "2.0" then return rpcError(msg.id, -32600, "Invalid Request: jsonrpc muss '2.0' sein"), headers end
	-- Antworten des Clients (auf Server-Requests) und Notifications: nur annehmen
	if msg.method == nil then return nil, headers end
	if type(msg.method) ~= "string" then return rpcError(msg.id, -32600, "Invalid Request: method fehlt"), headers end
	local id = msg.id
	local params = msg.params

	if id == nil then
		if msg.method == "notifications/initialized" then log("Client initialisiert")
		elseif msg.method == "notifications/cancelled" then log("Client hat Anfrage abgebrochen") end
		return nil, headers
	end

	if msg.method == "initialize" then
		local requested = type(params) == "table" and params.protocolVersion or nil
		local version = (requested and SUPPORTED_PROTOCOLS[requested]) and requested or LATEST_PROTOCOL
		local sid = newSessionId()
		sessions[sid] = { created = os.time(), protocol = version }
		headers["Mcp-Session-Id"] = sid
		local client = type(params) == "table" and type(params.clientInfo) == "table" and params.clientInfo.name or "?"
		log("initialize von %s (Protokoll %s, Session %s)", tostring(client), version, sid)
		return rpcResult(id, obj({
			protocolVersion = version,
			capabilities = obj({ tools = obj({ listChanged = false }) }),
			serverInfo = obj({ name = SERVER_NAME, title = SERVER_TITLE, version = SERVER_VERSION }),
			instructions = "Steuert eine laufende grandMA3-Installation. Mit ma3_info den Zustand pruefen, "
				.. "mit ma3_list_pool, ma3_get_sequence, ma3_get_patch und ma3_playback_state Showdaten strukturiert lesen, "
				.. "mit ma3_get_object den rohen Objektbaum, mit ma3_command Befehle ausfuehren. "
				.. "Gefaehrliche Befehle brauchen confirm=true; frage vorher den Benutzer.",
		})), headers
	elseif msg.method == "ping" then
		return rpcResult(id, obj()), headers
	elseif msg.method == "tools/list" then
		return rpcResult(id, toolsListResult()), headers
	elseif msg.method == "tools/call" then
		local result, code, message = callTool(params)
		if not result then return rpcError(id, code, message), headers end
		log("tools/call %s -> %s", tostring(params.name), result.isError and "Fehler" or "ok")
		return rpcResult(id, result), headers
	end
	return rpcError(id, -32601, "Method not found: " .. msg.method), headers
end

-- ================================================================ HTTP

local STATUS_TEXT = { [200] = "OK", [202] = "Accepted", [204] = "No Content", [400] = "Bad Request",
	[401] = "Unauthorized", [403] = "Forbidden", [404] = "Not Found", [405] = "Method Not Allowed", [413] = "Payload Too Large",
	[500] = "Internal Server Error" }

local function readRequest(client)
	client:settimeout(CLIENT_TIMEOUT)
	local line, err = client:receive("*l")
	if not line then return nil, "keine Request-Zeile (" .. tostring(err) .. ")" end
	local method, target = line:match("^(%u+)%s+(%S+)")
	if not method then return nil, "ungueltige Request-Zeile" end
	local headers = {}
	while true do
		local h, herr = client:receive("*l")
		if not h then return nil, "Header abgebrochen (" .. tostring(herr) .. ")" end
		if h == "" then break end
		local k, v = h:match("^([^:]+):%s*(.-)%s*$")
		if k then headers[k:lower()] = v end
	end
	local body
	local len = tonumber(headers["content-length"] or "")
	if len and len > 0 then
		if len > MAX_BODY then return nil, "Body zu gross", 413 end
		local data, berr, partial = client:receive(len)
		body = data or partial
		if not data then return nil, "Body unvollstaendig (" .. tostring(berr) .. ")" end
	end
	local path = target:match("^[^?#]*")
	local peer = try(function() return (client:getpeername()) end)
	return { method = method, path = path, target = target, headers = headers, body = body, peer = peer }
end

-- ================================================================ Netzwerk-Modus / Authentifizierung
-- Konfiguration ohne Dateien (Konsole): Plugin-Argument oder globale Variablen der Show
--   Plugin "MA3 MCP" "net"            alle Schnittstellen (0.0.0.0), merkt sich das in MA3MCP_BIND
--   Plugin "MA3 MCP" "net=192.168.1.5" nur diese Adresse
--   Plugin "MA3 MCP" "local"          zurueck auf 127.0.0.1
--   Plugin "MA3 MCP" "newtoken"       neues Token erzeugen (alte Clients sind dann ausgesperrt)
--   Plugin "MA3 MCP" "token"          Adresse, Token und Claude-Code-Befehl als Meldung anzeigen (Server laeuft weiter)
--   SetGlobalVariable "MA3MCP_BIND" "0.0.0.0" / "MA3MCP_PORT" "8765" / "MA3MCP_ALLOW" "192.168.1.,10.0.0.7"
-- Token: Datei network.token im Plugin-Ordner (Fallback: globale Variable MA3MCP_TOKEN), wird beim Start im
-- Netzwerk-Modus in die Command Line History geschrieben. Clients senden "Authorization: Bearer <Token>".
local NET = { mode = false, token = nil, allow = nil, bind = "127.0.0.1" }
local NET_TOKEN_FILE = "network.token"

local function isLoopback(ip)
	ip = tostring(ip or "")
	return ip == "127.0.0.1" or ip:find("^127%.") ~= nil or ip == "::1" or ip == "localhost"
end

local function gvar(name)
	local v = try(function() return GetVar(GlobalVars(), name) end)
	if v == nil or tostring(v) == "" then return nil end
	return tostring(v)
end
local function setGvar(name, value)
	return try(function() return SetVar(GlobalVars(), name, value) end)
end

-- Vergleich mit konstanter Laufzeit (kein frueher Abbruch beim ersten Unterschied)
local function sameSecret(a, b)
	if type(a) ~= "string" or type(b) ~= "string" then return false end
	local diff = (#a == #b) and 0 or 1
	for i = 1, #b do
		local x = a:byte(((i - 1) % math.max(#a, 1)) + 1) or 0
		diff = diff | (x ~ b:byte(i))
	end
	return diff == 0
end

local function randomHex(n)
	local f = io and io.open and io.open("/dev/urandom", "rb")   -- Konsole (Linux)
	if f then
		local bytes = f:read(n // 2)
		f:close()
		if bytes and #bytes == n // 2 then
			return (bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end))
		end
	end
	math.randomseed()   -- Lua 5.4+: Seed aus Zeit und Adressen
	local t = {}
	for i = 1, n do t[i] = string.format("%x", math.random(0, 15)) end
	return table.concat(t)
end

local function netClientAllowed(ip)
	if not NET.allow or isLoopback(ip) then return true end
	for prefix in NET.allow:gmatch("[^,%s]+") do
		if tostring(ip):sub(1, #prefix) == prefix then return true end
	end
	return false
end

-- Token pruefen; im lokalen Modus immer erlaubt
local function netAuthorized(req)
	if not NET.mode then return true end
	-- Anfragen von diesem Rechner (Loopback) brauchen kein Token: lokal laeuft der Server auch ohne Token
	if req.peer and isLoopback(req.peer) then return true end
	local h = req.headers["authorization"] or ""
	local tok = h:match("^[Bb]earer%s+(%S+)%s*$")
	return tok ~= nil and sameSecret(tok, NET.token or "")
end

-- Anmeldeseite fuer Browser (Token wird in sessionStorage gehalten und per Header gesendet, nie in der URL)
local NET_LOGIN_HTML = [==[<!DOCTYPE html><html lang="de"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>grandMA3 MCP – Anmeldung</title><style>body{font:15px system-ui,sans-serif;max-width:520px;margin:60px auto;padding:0 16px}
input{width:100%;padding:8px;font:inherit;margin:8px 0}button{padding:8px 14px;font:inherit}.e{color:#b3261e}</style></head><body>
<h1>grandMA3 MCP</h1><p>Der Server l&auml;uft im Netzwerk-Modus. Token eingeben (steht in der Command Line History der Konsole bzw. in network.token):</p>
<form id="f"><input id="t" type="password" autocomplete="off" placeholder="Token"><button>Anmelden</button></form><p id="m" class="e"></p>
<script>
async function load(tok){
  const r = await fetch(location.pathname + location.search, { headers: { Authorization: 'Bearer ' + tok } });
  if (r.status !== 200) { document.getElementById('m').textContent = 'Token falsch (' + r.status + ')'; sessionStorage.removeItem('ma3mcp_token'); return; }
  sessionStorage.setItem('ma3mcp_token', tok);
  const html = await r.text(); document.open(); document.write(html); document.close();
}
document.getElementById('f').onsubmit = e => { e.preventDefault(); load(document.getElementById('t').value.trim()); };
const saved = sessionStorage.getItem('ma3mcp_token'); if (saved) load(saved);
</script></body></html>]==]

local function send(client, status, contentType, body, extraHeaders)
	body = body or ""
	local lines = { "HTTP/1.1 " .. status .. " " .. (STATUS_TEXT[status] or "Status") }
	if contentType then lines[#lines + 1] = "Content-Type: " .. contentType end
	lines[#lines + 1] = "Content-Length: " .. #body
	lines[#lines + 1] = "Cache-Control: no-store"
	lines[#lines + 1] = "Connection: close"
	for k, v in pairs(extraHeaders or {}) do lines[#lines + 1] = k .. ": " .. v end
	lines[#lines + 1] = ""
	lines[#lines + 1] = ""
	client:settimeout(CLIENT_TIMEOUT)
	local ok, err = client:send(table.concat(lines, "\r\n") .. body)
	if not ok then log("Senden fehlgeschlagen: %s", tostring(err)) end
end

local function sendJson(client, status, value, extraHeaders)
	send(client, status, "application/json", encode(value), extraHeaders)
end

-- Schutz gegen DNS-Rebinding: Origin (falls vorhanden) muss lokal sein
local function originAllowed(origin, hostHeader)
	if origin == nil or origin == "" then return true end
	local host = origin:match("^https?://(%[[^%]]+%])") or origin:match("^https?://([^/:]+)")
	if host == "localhost" or host == "127.0.0.1" or host == "[::1]" then return true end
	-- Netzwerk-Modus: eigene Seite (Origin-Host = Host-Header), z. B. Uebersicht ueber http://<Konsole>:8765/
	if NET.mode and hostHeader then
		local hh = hostHeader:match("^(%[[^%]]+%])") or hostHeader:match("^([^:]+)")
		return hh ~= nil and hh == host
	end
	return false
end

-- ================================================================ Uebersichtsseite (GET /)

-- Netzwerk-Anzeige (Token fuer den Nutzer sichtbar machen): nur MessageBox in grandMA3 und Uebersichtsseite, wenn
-- sie von diesem Rechner (Loopback) aufgerufen wird. Nie ueber ein MCP-Tool, /tools.json oder /coverage.
local function netAddresses(bind)
	if bind ~= "0.0.0.0" then return { bind } end
	local list = {}
	local okS, socket = pcall(require, "socket")
	if okS and socket and socket.dns then
		local okN, name = pcall(socket.dns.gethostname)
		if okN and name then
			local okR, _, res = pcall(socket.dns.toip, name)
			if okR and type(res) == "table" and type(res.ip) == "table" then
				for _, ip in ipairs(res.ip) do
					if tostring(ip):match("^%d+%.%d+%.%d+%.%d+$") and not isLoopback(ip) then list[#list + 1] = ip end
				end
			end
		end
	end
	if #list == 0 then list[1] = "<IP dieses Rechners>" end
	return list
end

local function tokenGrouped(tok)
	return (tostring(tok or ""):gsub("(%x%x%x%x%x%x%x%x)", "%1-"):gsub("%-$", ""))
end

local function netClaudeCmd(ip, port, tok)
	return 'claude mcp add --transport http grandma3 http://' .. ip .. ':' .. port .. '/mcp --header "Authorization: Bearer ' .. tok .. '"'
end

local function showNetBox(bind, port, tok)
	local msg
	if not tok then
		msg = "Netzwerk-Modus ist aus (Server nur lokal auf 127.0.0.1).\n\nEinschalten: Plugin \"MA3 MCP\" \"net\""
	else
		local addrs = netAddresses(bind)
		local lines = { "Erreichbar unter:" }
		for _, ip in ipairs(addrs) do lines[#lines + 1] = "  http://" .. ip .. ":" .. port .. "/mcp" end
		lines[#lines + 1] = ""
		lines[#lines + 1] = "Token (Header Authorization: Bearer ...):"
		lines[#lines + 1] = "  " .. tokenGrouped(tok)
		lines[#lines + 1] = "  (ohne Bindestriche eingeben)"
		lines[#lines + 1] = ""
		lines[#lines + 1] = "Claude Code:"
		lines[#lines + 1] = "  " .. netClaudeCmd(addrs[1], port, tok)
		lines[#lines + 1] = ""
		lines[#lines + 1] = "Zum Kopieren: Uebersichtsseite http://127.0.0.1:" .. port .. "/ auf diesem Rechner oder Command Line History."
		lines[#lines + 1] = "Erneut anzeigen: Plugin \"MA3 MCP\" \"token\""
		msg = table.concat(lines, "\n")
	end
	local ok, err = pcall(MessageBox, { title = "MA3 MCP - Netzwerk-Modus", message = msg,
		commands = { { value = 1, name = "OK" } } })
	if not ok then log("MessageBox nicht verfuegbar: %s", tostring(err)) end
end

local OVERVIEW_HTML = [==[<!DOCTYPE html>
<html lang="de"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>grandMA3 MCP Server</title>
<style>
:root{--bg:#f6f7f9;--card:#fff;--fg:#1d2330;--muted:#5b6475;--line:#dde1e8;--accent:#2557d6;--ro:#1f7a4d;--danger:#b3261e}
@media (prefers-color-scheme:dark){:root{--bg:#14171c;--card:#1d2128;--fg:#e6e8ec;--muted:#9aa3b2;--line:#2e343e;--accent:#7aa2ff;--ro:#5cc38f;--danger:#ff8a80}}
*{box-sizing:border-box}body{margin:0;font:15px/1.5 system-ui,Segoe UI,sans-serif;background:var(--bg);color:var(--fg)}
main{max-width:980px;margin:0 auto;padding:28px 20px 60px}h1{font-size:24px;margin:0 0 4px}
.muted{color:var(--muted)}code,pre,textarea,input,select{font-family:ui-monospace,Consolas,monospace;font-size:13px}
.meta{display:flex;flex-wrap:wrap;gap:8px 18px;margin:12px 0 24px;color:var(--muted)}
.tool{background:var(--card);border:1px solid var(--line);border-radius:10px;margin:0 0 14px}
.tool>summary{cursor:pointer;padding:14px 16px;display:flex;gap:10px;align-items:baseline;flex-wrap:wrap;list-style:none}
.tool>summary::-webkit-details-marker{display:none}.name{font-weight:600;font-family:ui-monospace,Consolas,monospace}
.badge{font-size:12px;padding:1px 8px;border-radius:99px;border:1px solid currentColor}.ro{color:var(--ro)}.danger{color:var(--danger)}
.body{padding:0 16px 16px;border-top:1px solid var(--line)}.grid{display:grid;grid-template-columns:1fr 1fr;gap:16px}
@media (max-width:760px){.grid{grid-template-columns:1fr}}
pre{background:var(--bg);border:1px solid var(--line);border-radius:8px;padding:10px;overflow:auto;max-height:420px;margin:6px 0 0}
label{display:block;margin:10px 0 2px;font-weight:600}label small{font-weight:400;color:var(--muted)}
input[type=text],input[type=number],select,textarea{width:100%;padding:7px 8px;border:1px solid var(--line);border-radius:6px;background:var(--bg);color:var(--fg)}
button{margin-top:12px;padding:8px 16px;border:0;border-radius:6px;background:var(--accent);color:#fff;font-weight:600;cursor:pointer}
.rights{background:var(--card);border:1px solid var(--line);border-left:4px solid var(--accent);border-radius:8px;padding:12px 16px;margin:0 0 20px}
.rights b{font-size:18px}
.qrs{display:flex;gap:24px;flex-wrap:wrap;margin:12px 0}.qrs figure{margin:0;text-align:center}.qrs figcaption{font-size:12px;color:var(--muted)}
h3{font-size:13px;text-transform:uppercase;letter-spacing:.04em;color:var(--muted);margin:16px 0 4px}
</style></head><body><main>
<h1 id="title"></h1><div class="muted" id="sub"></div><div class="meta" id="meta"></div>
<div class="rights" id="rights"></div>
<div class="rights" id="net" hidden></div>
<div id="tools"></div>
<p class="muted">Diese Seite wird live aus der Tool-Tabelle des Plugins erzeugt. CRUD-Abdeckung: <a id="covlink" href="/coverage">/coverage</a>. Maschinenlesbar: <a href="/tools.json">/tools.json</a>, <a href="/coverage.json">/coverage.json</a>. Fuer Entwicklung: <code>npx @modelcontextprotocol/inspector</code>.</p>
</main>
<script id="data" type="application/json">__DATA__</script>
<script>
const D = JSON.parse(document.getElementById('data').textContent);
const $ = (t, a = {}, ...c) => { const e = document.createElement(t); for (const [k, v] of Object.entries(a)) k === 'class' ? e.className = v : e.setAttribute(k, v); for (const x of c) e.append(x); return e; };
document.title = D.server.title;
document.getElementById('title').textContent = D.server.title;
document.getElementById('sub').textContent = D.server.name + ' ' + D.server.version + ' · ' + D.tools.length + ' Tools';
const meta = document.getElementById('meta');
[['Endpoint', D.endpoint], ['Transport', 'Streamable HTTP (JSON)'], ['Protokoll', D.protocolVersion], ['grandMA3', D.ma3 || '?']]
  .forEach(([k, v]) => meta.append($('span', {}, k + ': ', $('code', {}, v))));
{
  const r = document.getElementById('rights'), m = D.mcp || {};
  r.append($('div', {}, 'Rechtestufe des MCP-Servers: ', $('b', {}, m.rights || '?'),
    $('span', { class: 'muted' }, m.present ? '  (User "' + m.user + '" in der Show)' : '  (kein User "' + m.user + '" in der Show, daher nur lesen)')));
  if (m.hint) r.append($('div', { class: 'muted' }, m.hint));
  r.append($('div', { class: 'muted' }, 'Stufen: View < Playback < Presets < Program < Setup < Admin. Die Stufe wird bei jedem Aufruf neu gelesen.'));
}
// Kleiner QR-Encoder (Byte-Modus, Fehlerkorrektur M, Version 1-10), eigene Umsetzung nach ISO/IEC 18004.
function qrMatrix(text) {
  const data = Array.from(new TextEncoder().encode(text));
  const ECC = [0, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26], BLK = [0, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5];
  const rawMods = v => { let r = (16 * v + 128) * v + 64; if (v >= 2) { const n = Math.floor(v / 7) + 2; r -= (25 * n - 10) * n - 55; if (v >= 7) r -= 36; } return r; };
  let ver = 1;
  for (; ver <= 10; ver++) { const cap = Math.floor(rawMods(ver) / 8) - ECC[ver] * BLK[ver]; if (4 + (ver < 10 ? 8 : 16) + data.length * 8 <= cap * 8) break; }
  if (ver > 10) throw new Error('Text zu lang fuer QR');
  const size = ver * 4 + 17, raw = Math.floor(rawMods(ver) / 8), eccLen = ECC[ver], nb = BLK[ver], dataCap = raw - eccLen * nb;
  // Bitstrom
  const bits = []; const put = (v, n) => { for (let i = n - 1; i >= 0; i--) bits.push((v >>> i) & 1); };
  put(4, 4); put(data.length, ver < 10 ? 8 : 16); data.forEach(b => put(b, 8));
  put(0, Math.min(4, dataCap * 8 - bits.length)); while (bits.length % 8) bits.push(0);
  const cw = []; for (let i = 0; i < bits.length; i += 8) cw.push(parseInt(bits.slice(i, i + 8).join(''), 2));
  for (let p = 0xEC; cw.length < dataCap; p ^= 0xEC ^ 0x11) cw.push(p);
  // Reed-Solomon GF(256), Polynom 0x11D
  const mul = (x, y) => { let z = 0; for (let i = 7; i >= 0; i--) { z = (z << 1) ^ ((z >>> 7) * 0x11D); z ^= ((y >>> i) & 1) * x; } return z; };
  const div = []; for (let i = 0; i < eccLen - 1; i++) div.push(0); div.push(1);
  let root = 1; for (let i = 0; i < eccLen; i++) { for (let j = 0; j < div.length; j++) { div[j] = mul(div[j], root); if (j + 1 < div.length) div[j] ^= div[j + 1]; } root = mul(root, 2); }
  const rem = d => { const r = div.map(() => 0); for (const b of d) { const f = b ^ r.shift(); r.push(0); div.forEach((c, i) => r[i] ^= mul(c, f)); } return r; };
  const nShort = nb - raw % nb, shortLen = Math.floor(raw / nb), blocks = [];
  for (let i = 0, k = 0; i < nb; i++) { const d = cw.slice(k, k + shortLen - eccLen + (i < nShort ? 0 : 1)); k += d.length; const e = rem(d); if (i < nShort) d.push(0); blocks.push(d.concat(e)); }
  const all = []; for (let i = 0; i < blocks[0].length; i++) blocks.forEach((b, j) => { if (i !== shortLen - eccLen || j >= nShort) all.push(b[i]); });
  // Matrix
  const M = [], F = []; for (let y = 0; y < size; y++) { M.push(new Array(size).fill(false)); F.push(new Array(size).fill(false)); }
  const set = (x, y, d) => { M[y][x] = d; F[y][x] = true; };
  for (let i = 0; i < size; i++) { set(6, i, i % 2 === 0); set(i, 6, i % 2 === 0); }
  for (const [cx, cy] of [[3, 3], [size - 4, 3], [3, size - 4]])
    for (let dy = -4; dy <= 4; dy++) for (let dx = -4; dx <= 4; dx++) { const x = cx + dx, y = cy + dy, dd = Math.max(Math.abs(dx), Math.abs(dy)); if (x >= 0 && x < size && y >= 0 && y < size) set(x, y, dd !== 2 && dd !== 4); }
  if (ver > 1) {
    const n = Math.floor(ver / 7) + 2, step = Math.ceil((ver * 4 + 4) / (n * 2 - 2)) * 2, pos = [6];
    for (let p = size - 7; pos.length < n; p -= step) pos.splice(1, 0, p);
    pos.forEach((a, i) => pos.forEach((b, j) => { if ((i === 0 && j === 0) || (i === 0 && j === n - 1) || (i === n - 1 && j === 0)) return;
      for (let dy = -2; dy <= 2; dy++) for (let dx = -2; dx <= 2; dx++) set(a + dx, b + dy, Math.max(Math.abs(dx), Math.abs(dy)) !== 1); }));
  }
  const format = mask => { const d = (0 << 3) | mask; let r = d; for (let i = 0; i < 10; i++) r = (r << 1) ^ ((r >>> 9) * 0x537); const b = ((d << 10) | r) ^ 0x5412, g = i => ((b >>> i) & 1) === 1;
    for (let i = 0; i <= 5; i++) set(8, i, g(i)); set(8, 7, g(6)); set(8, 8, g(7)); set(7, 8, g(8)); for (let i = 9; i < 15; i++) set(14 - i, 8, g(i));
    for (let i = 0; i < 8; i++) set(size - 1 - i, 8, g(i)); for (let i = 8; i < 15; i++) set(8, size - 15 + i, g(i)); set(8, size - 8, true); };
  format(0);
  if (ver >= 7) { let r = ver; for (let i = 0; i < 12; i++) r = (r << 1) ^ ((r >>> 11) * 0x1F25); const b = (ver << 12) | r;
    for (let i = 0; i < 18; i++) { const d = ((b >>> i) & 1) === 1, a = size - 11 + i % 3, c = Math.floor(i / 3); set(a, c, d); set(c, a, d); } }
  for (let right = size - 1, i = 0; right >= 1; right -= 2) { if (right === 6) right = 5;
    for (let v = 0; v < size; v++) for (let j = 0; j < 2; j++) { const x = right - j, up = ((right + 1) & 2) === 0, y = up ? size - 1 - v : v;
      if (!F[y][x] && i < all.length * 8) { M[y][x] = ((all[i >>> 3] >>> (7 - (i & 7))) & 1) === 1; i++; } } }
  const MASKS = [(x, y) => (x + y) % 2 === 0, (x, y) => y % 2 === 0, (x) => x % 3 === 0, (x, y) => (x + y) % 3 === 0,
    (x, y) => (Math.floor(x / 3) + Math.floor(y / 2)) % 2 === 0, (x, y) => x * y % 2 + x * y % 3 === 0,
    (x, y) => (x * y % 2 + x * y % 3) % 2 === 0, (x, y) => ((x + y) % 2 + x * y % 3) % 2 === 0];
  const applyMask = m => { for (let y = 0; y < size; y++) for (let x = 0; x < size; x++) if (!F[y][x] && MASKS[m](x, y)) M[y][x] = !M[y][x]; };
  const penalty = () => { let p = 0;
    for (let y = 0; y < size; y++) for (const line of [M[y], M.map(r => r[y])]) { let run = 1; for (let x = 1; x <= size; x++) { if (x < size && line[x] === line[x - 1]) run++; else { if (run >= 5) p += run - 2; run = 1; } } }
    for (let y = 0; y < size - 1; y++) for (let x = 0; x < size - 1; x++) { const c = M[y][x]; if (c === M[y][x + 1] && c === M[y + 1][x] && c === M[y + 1][x + 1]) p += 3; }
    let dark = 0; M.forEach(r => r.forEach(c => dark += c)); p += Math.floor(Math.abs(dark * 20 - size * size * 10) / (size * size)) * 10; return p; };
  let best = 0, bestP = Infinity;
  for (let m = 0; m < 8; m++) { applyMask(m); format(m); const p = penalty(); if (p < bestP) { bestP = p; best = m; } applyMask(m); }
  applyMask(best); format(best);
  return M;
}
function qrSvg(text, px) {
  const M = qrMatrix(text), n = M.length, q = 4, s = n + 2 * q; let d = '';
  M.forEach((r, y) => r.forEach((c, x) => { if (c) d += 'M' + (x + q) + ' ' + (y + q) + 'h1v1h-1z'; }));
  return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ' + s + ' ' + s + '" width="' + (px || 200) + '" height="' + (px || 200) + '" shape-rendering="crispEdges"><rect width="' + s + '" height="' + s + '" fill="#fff"/><path d="' + d + '" fill="#000"/></svg>';
}
if (D.net) {
  const n = document.getElementById('net'), N = D.net; n.hidden = false;
  const copyBtn = (txt) => { const b = $('button', { type: 'button' }, 'Kopieren'); b.style.margin = '0 0 0 8px'; b.style.padding = '2px 10px';
    b.onclick = () => navigator.clipboard.writeText(txt).then(() => { b.textContent = 'Kopiert'; setTimeout(() => b.textContent = 'Kopieren', 1500); }); return b; };
  n.append($('div', {}, 'Netzwerk-Modus: ', $('b', {}, N.mode ? 'an' : 'aus'), $('span', { class: 'muted' }, '  (nur auf diesem Rechner sichtbar)')));
  if (!N.mode) {
    n.append($('div', { class: 'muted' }, 'Server lauscht nur auf ' + N.bind + ':' + N.port + '. Einschalten: Plugin "MA3 MCP" "net" (Token wird erzeugt und angezeigt).'));
  } else {
    n.append($('div', {}, 'Bind: ', $('code', {}, N.bind + ':' + N.port), N.allow ? $('span', { class: 'muted' }, '  erlaubt: ' + N.allow) : ''));
    N.urls.forEach(u => n.append($('div', {}, 'URL: ', $('code', {}, u), copyBtn(u))));
    const tk = $('code', {}, '••••••••••••'); let shown = false;
    const sb = $('button', { type: 'button' }, 'Anzeigen'); sb.style.margin = '0 0 0 8px'; sb.style.padding = '2px 10px';
    sb.onclick = () => { shown = !shown; tk.textContent = shown ? N.token : '••••••••••••'; sb.textContent = shown ? 'Verbergen' : 'Anzeigen'; };
    n.append($('div', {}, 'Token: ', tk, sb, copyBtn(N.token)));
    { const qr = $('div', { class: 'qrs' });
      const add = (label, txt) => { const f = $('figure'); f.innerHTML = qrSvg(txt, 220); f.append($('figcaption', {}, label)); qr.append(f); };
      try { add('Token (zum Scannen und Kopieren)', N.token); if (N.claude) add('Claude-Code-Befehl', N.claude); }
      catch (e) { qr.append($('div', { class: 'muted' }, 'QR nicht erzeugbar: ' + e.message)); }
      n.append(qr); }
    if (N.claude) n.append($('label', {}, 'Claude Code'), $('pre', {}, N.claude), copyBtn(N.claude));
    if (N.bridge) n.append($('label', {}, 'Bridge (stdio)'), $('pre', {}, N.bridge), copyBtn(N.bridge));
    n.append($('div', { class: 'muted' }, 'Von diesem Rechner (127.0.0.1) braucht es kein Token, von anderen Geraeten schon. Neues Token: Plugin "MA3 MCP" "newtoken". In grandMA3 anzeigen: Plugin "MA3 MCP" "token".'));
  }
}
let rid = 1;
for (const t of D.tools) {
  const a = t.annotations || {};
  const sum = $('summary', {}, $('span', { class: 'name' }, t.name), $('span', { class: 'muted' }, t.title || ''));
  if (a.readOnlyHint) sum.append($('span', { class: 'badge ro' }, 'nur lesend'));
  if (a.destructiveHint) sum.append($('span', { class: 'badge danger' }, 'kann Daten aendern'));
  const form = $('form');
  const props = (t.inputSchema && t.inputSchema.properties) || {};
  const req = (t.inputSchema && t.inputSchema.required) || [];
  const fields = {};
  for (const [k, p] of Object.entries(props)) {
    const lab = $('label', {}, k + (req.includes(k) ? ' *' : ''), ' ', $('small', {}, p.description || ''));
    let inp;
    if (p.enum) { inp = $('select'); inp.append($('option', { value: '' }, '(Standard)')); p.enum.forEach(v => inp.append($('option', { value: v }, v))); }
    else if (p.type === 'boolean') { inp = $('input', { type: 'checkbox' }); }
    else if (p.type === 'integer' || p.type === 'number') { inp = $('input', { type: 'number' }); if (p.minimum !== undefined) inp.min = p.minimum; if (p.maximum !== undefined) inp.max = p.maximum; }
    else { inp = $('input', { type: 'text', placeholder: p.type === 'array' ? 'kommagetrennt' : (p.default ?? '') }); }
    fields[k] = [inp, p]; form.append(lab, inp);
  }
  if (!Object.keys(props).length) form.append($('p', { class: 'muted' }, 'Keine Parameter.'));
  const out = $('pre', {}, '—');
  form.append($('button', { type: 'submit' }, 'Aufrufen (tools/call)'));
  form.onsubmit = async ev => {
    ev.preventDefault();
    const args = {};
    for (const [k, [inp, p]] of Object.entries(fields)) {
      if (p.type === 'boolean') { if (inp.checked) args[k] = true; continue; }
      const v = inp.value.trim(); if (v === '') continue;
      args[k] = p.type === 'integer' ? parseInt(v, 10) : p.type === 'number' ? parseFloat(v) : p.type === 'array' ? v.split(',').map(s => s.trim()).filter(Boolean) : v;
    }
    const body = { jsonrpc: '2.0', id: rid++, method: 'tools/call', params: { name: t.name, arguments: args } };
    out.textContent = '→ ' + JSON.stringify(body, null, 2) + '\n\n…';
    try {
      const hdr = { 'Content-Type': 'application/json', 'Accept': 'application/json, text/event-stream' };
      const tok = sessionStorage.getItem('ma3mcp_token'); if (tok) hdr.Authorization = 'Bearer ' + tok;
      const r = await fetch('/mcp', { method: 'POST', headers: hdr, body: JSON.stringify(body) });
      const j = await r.json();
      out.textContent = '→ ' + JSON.stringify(body, null, 2) + '\n\n← HTTP ' + r.status + '\n' + JSON.stringify(j, null, 2);
    } catch (e) { out.textContent = 'Fehler: ' + e; }
  };
  const left = $('div', {}, $('h3', {}, 'Beschreibung'), $('div', {}, t.description || ''), $('h3', {}, 'Ausprobieren'), form);
  const right = $('div', {}, $('h3', {}, 'inputSchema'), $('pre', {}, JSON.stringify(t.inputSchema, null, 2)),
    $('h3', {}, 'annotations'), $('pre', {}, JSON.stringify(a, null, 2)), $('h3', {}, 'Ergebnis'), out);
  left.append($('p', {}, $('a', { href: D.coverageUrl + '#tools' }, '\u2190 zur CRUD-Abdeckung')));
  document.getElementById('tools').append($('details', { class: 'tool', id: 'tool-' + t.name }, sum, $('div', { class: 'body' }, $('div', { class: 'grid' }, left, right))));
}
function openHash() { const el = location.hash && document.getElementById(decodeURIComponent(location.hash.slice(1))); if (el && el.tagName === 'DETAILS') { el.open = true; el.scrollIntoView(); } }
window.addEventListener('hashchange', openHash); openHash();
</script></body></html>]==]

local function overviewHtml(snapshot, peer)
	local net
	-- nur fuer Loopback (bei Bind auf eine LAN-Adresse lauscht zusaetzlich 127.0.0.1, siehe Main)
	if not snapshot and peer and isLoopback(peer) then
		local port = NET.port or PORT
		local addrs = NET.mode and netAddresses(NET.bind) or {}
		net = obj({ mode = NET.mode and true or false, bind = NET.bind or HOST, port = port, allow = NET.allow,
			urls = (function() local u = arr(); for _, ip in ipairs(addrs) do u[#u + 1] = "http://" .. ip .. ":" .. port .. "/mcp" end return u end)(),
			token = NET.mode and NET.token or nil,
			claude = NET.mode and NET.token and netClaudeCmd(addrs[1], port, NET.token) or nil,
			bridge = NET.mode and NET.token and ("ma3-mcp-bridge -url http://" .. addrs[1] .. ":" .. port .. "/mcp -token " .. NET.token) or nil })
	end
	local data = encode(obj({
		net = net,
		coverageUrl = snapshot and "mcp-coverage.html" or "/coverage",
		server = obj({ name = SERVER_NAME, title = SERVER_TITLE, version = SERVER_VERSION }),
		endpoint = "http://" .. HOST .. ":" .. PORT .. "/mcp",
		protocolVersion = LATEST_PROTOCOL,
		ma3 = try(Version),
		mcp = (function()
			local okR, r = pcall(mcpRights)
			if not okR then r = { present = false, name = "View" } end
			return obj({ user = MCP_USER_NAME, present = r.present, rights = r.name,
				hint = (not r.present) and MCP_USER_HINT or nil })
		end)(),
		tools = toolsListResult().tools,
	}))
	data = data:gsub("</", "<\\/")
	local html = OVERVIEW_HTML:gsub("__DATA__", function() return data end)
	return html
end

-- ================================================================ Hot-Reload
-- Damit Updates keinen erneuten Import in grandMA3 brauchen, laedt das Plugin seinen Code aus der Datei
-- im Plugin-Ordner nach:
--   * beim Start: Der importierte Code (in der Show gespeichert) laedt zuerst ma3_mcp.lua aus dem
--     Plugin-Ordner und startet diese Version; klappt das nicht, laeuft der importierte Code selbst.
--   * im Betrieb: POST /reload laedt die Datei neu und startet den Server mit dem neuen Code.
--     Nur mit Header X-MA3-MCP-Admin = Token aus der Datei reload.token neben dem Plugin, die bei jedem Start
--     neu geschrieben wird (nur fuer Programme auf diesem PC lesbar). Kein MCP-Tool: die KI kann das nicht ausloesen.
--     Laesst sich der neue Code nicht laden, laeuft der alte weiter und /reload meldet den Fehler.
-- Pfad: GetPath(Enums.PathType.UserPlugins) bzw. GetPath("plugins") (lua_objectfree_getpath), sonst
-- %ProgramData%/MALightingTechnology/gma3_library/datapools/plugins.
local PLUGIN_SUBDIR, PLUGIN_FILE, TOKEN_FILE = "ma3_mcp", "ma3_mcp.lua", "reload.token"

local function fileExists(path)
	local f = io and io.open and io.open(path, "rb")
	if f then f:close() return true end
	return false
end

local function pluginDir()
	local cands = {}
	local p1 = try(function() return GetPath(Enums.PathType.UserPlugins) end)
	if p1 then cands[#cands + 1] = p1 end
	local p2 = try(GetPath, "plugins")
	if p2 then cands[#cands + 1] = p2 end
	local pd = os.getenv and os.getenv("ProgramData")
	if pd then cands[#cands + 1] = pd .. "/MALightingTechnology/gma3_library/datapools/plugins" end
	for _, base in ipairs(cands) do
		local dir = tostring(base):gsub("[/\\]+$", "") .. "/" .. PLUGIN_SUBDIR
		if fileExists(dir .. "/" .. PLUGIN_FILE) then return dir end
	end
	return nil
end

-- laedt ma3_mcp.lua aus dem Plugin-Ordner; gibt (Main, Pfad) oder (nil, Fehler) zurueck
local function loadPluginFile()
	local dir = pluginDir()
	if not dir then return nil, "Plugin-Datei nicht gefunden" end
	local path = dir .. "/" .. PLUGIN_FILE
	local f, ferr = io.open(path, "rb")
	if not f then return nil, "Datei nicht lesbar: " .. tostring(ferr) end
	local code = f:read("a")
	f:close()
	local chunk, lerr = load(code, "@" .. path, "t")
	if not chunk then return nil, "Syntaxfehler: " .. tostring(lerr) end
	local ok, newMain = pcall(chunk, pluginName, componentName, signalTable, myHandle, "ma3_mcp_reload")
	if not ok then return nil, "Fehler beim Laden: " .. tostring(newMain) end
	if type(newMain) ~= "function" then return nil, "Datei liefert keine Main-Funktion" end
	return newMain, path
end

local reloadToken = nil
local function writeToken()
	local dir = pluginDir()
	if not dir then return end
	local t = {}
	for i = 1, 40 do t[i] = string.format("%x", math.random(0, 15)) end
	local tok = table.concat(t)
	local f = io.open(dir .. "/" .. TOKEN_FILE, "wb")
	if f then
		f:write(tok)
		f:close()
		reloadToken = tok
	end
end

-- ================================================================ Request-Routing

local stopRequested = false
local pendingMain = nil

local function handleHttp(client, req)
	if NET.mode and not netClientAllowed(req.peer) then
		log("Abgelehnt: Client %s nicht in MA3MCP_ALLOW", tostring(req.peer))
		return send(client, 403, "text/plain", "Client nicht erlaubt")
	end
	-- /reload bleibt immer nur lokal (eigener Admin-Token)
	-- (eigene Adresse zaehlt als lokal: TCP-Absender lassen sich nicht faelschen)
	if req.path == "/reload" and NET.mode and not (isLoopback(req.peer) or req.peer == NET.bind) then
		return send(client, 403, "text/plain", "/reload nur von diesem Rechner")
	end
	if req.path ~= "/reload" and not netAuthorized(req) then
		if req.method == "GET" and (req.path == "/" or req.path == "/coverage") then
			return send(client, 200, "text/html; charset=utf-8", NET_LOGIN_HTML)
		end
		return sendJson(client, 401, rpcError(nil, -32001, "Token fehlt oder falsch (Header Authorization: Bearer <Token>)"),
			{ ["WWW-Authenticate"] = 'Bearer realm="grandma3-mcp"' })
	end
	if not originAllowed(req.headers["origin"], req.headers["host"]) then
		log("Abgelehnt: fremder Origin %s", tostring(req.headers["origin"]))
		return sendJson(client, 403, rpcError(nil, -32600, "Origin nicht erlaubt"))
	end

	if req.path == "/mcp" then
		if req.method == "POST" then
			if not json then
				return sendJson(client, 500, rpcError(nil, -32603, "json.lua von MA nicht ladbar"))
			end
			local ok, msg = pcall(json.decode, req.body or "")
			if not ok then
				return sendJson(client, 400, rpcError(nil, -32700, "Parse error", tostring(msg)))
			end
			if type(msg) == "table" and isArray(msg) then
				return sendJson(client, 400, rpcError(nil, -32600, "Batch-Anfragen werden nicht unterstuetzt"))
			end
			local response, headers = handleMessage(msg)
			if response == nil then return send(client, 202, nil, "", headers) end
			local status = 200
			if response.error and (response.error.code == -32700 or response.error.code == -32600) then status = 400 end
			return sendJson(client, status, response, headers)
		elseif req.method == "DELETE" then
			local sid = req.headers["mcp-session-id"]
			if sid then sessions[sid] = nil end
			return send(client, 200, nil, "")
		else
			return send(client, 405, "text/plain", "Nur POST", { Allow = "POST, DELETE" })
		end
	elseif req.path == "/" and req.method == "GET" then
		return send(client, 200, "text/html; charset=utf-8", overviewHtml(req.target:find("snapshot=1", 1, true) ~= nil, req.peer))
	elseif req.path == "/tools.json" and req.method == "GET" then
		return sendJson(client, 200, toolsListResult())
	elseif req.path == "/coverage" and req.method == "GET" then
		return send(client, 200, "text/html; charset=utf-8", coverageHtml(req.target:find("snapshot=1", 1, true) ~= nil))
	elseif req.path == "/coverage.json" and req.method == "GET" then
		return sendJson(client, 200, coverageJson())
	elseif req.path == "/reload" and req.method == "POST" then
		if not reloadToken or req.headers["x-ma3-mcp-admin"] ~= reloadToken then
			return sendJson(client, 403, obj({ ok = false, error = "Token fehlt oder falsch (Header X-MA3-MCP-Admin, Datei reload.token)" }))
		end
		local newMain, info = loadPluginFile()
		if not newMain then
			log("Reload fehlgeschlagen: %s", tostring(info))
			return sendJson(client, 500, obj({ ok = false, error = info, running_version = SERVER_VERSION }))
		end
		pendingMain = newMain
		stopRequested = true
		log("Reload: neuer Code aus %s", tostring(info))
		return sendJson(client, 200, obj({ ok = true, reloading = true, old_version = SERVER_VERSION, file = info }))
	elseif req.path == "/stop" and req.method == "POST" then
		stopRequested = true
		return sendJson(client, 200, obj({ ok = true, stopping = true }))
	end
	return send(client, 404, "text/plain", "Not Found")
end

-- ================================================================ Server-Schleife

local server = nil
local server2 = nil   -- zusaetzlicher Loopback-Socket, wenn auf eine einzelne LAN-Adresse gebunden

local function closeServer()
	if server2 then
		pcall(function() server2:close() end)
		if MA3_MCP_SOCKET2 == server2 then MA3_MCP_SOCKET2 = nil end
		server2 = nil
	end
	if server then
		pcall(function() server:close() end)
		if MA3_MCP_SOCKET == server then MA3_MCP_SOCKET = nil end
		server = nil
		log("Server-Socket geschlossen")
	end
end

local function Main(displayHandle, argument)
	-- importierter Code: zuerst die aktuelle Datei aus dem Plugin-Ordner starten (siehe Hot-Reload)
	if not loadedFromFile then
		local fileMain, info = loadPluginFile()
		if fileMain then
			log("Starte Code aus %s", tostring(info))
			return fileMain(displayHandle, argument)
		end
		log("Datei nicht geladen (%s), starte importierten Code %s", tostring(info), SERVER_VERSION)
	end
	-- "token": Verbindungsdaten anzeigen, laufenden Server nicht anfassen
	if trim(tostring(argument or "")):lower() == "token" then
		local bind = gvar("MA3MCP_BIND") or "127.0.0.1"
		local port = tonumber(gvar("MA3MCP_PORT") or "") or PORT
		local tok
		if not isLoopback(bind) then
			local dir = pluginDir and pluginDir()
			local f = dir and io.open(dir .. "/" .. NET_TOKEN_FILE, "rb")
			if f then tok = trim(f:read("a") or ""); f:close() end
			if not tok or #tok < 32 then tok = gvar("MA3MCP_TOKEN") end
			if tok and #tok < 32 then tok = nil end
		end
		showNetBox(bind, port, tok)
		return
	end
	-- laeuft schon? Nur stoppen, wenn die Schleife wirklich lebt (Herzschlag < 3 s). Nach einem Show-Wechsel kann
	-- die alte Schleife tot sein, waehrend MA3_MCP_RUNNING noch true ist und der alte Socket den Port haelt.
	if MA3_MCP_RUNNING and MA3_MCP_HEARTBEAT and (os.time() - MA3_MCP_HEARTBEAT) <= 3 then
		MA3_MCP_RUNNING = false
		log("Stopp angefordert")
		return
	end
	if MA3_MCP_SOCKET2 then pcall(function() MA3_MCP_SOCKET2:close() end); MA3_MCP_SOCKET2 = nil end
	if MA3_MCP_SOCKET then
		pcall(function() MA3_MCP_SOCKET:close() end)
		MA3_MCP_SOCKET = nil
		log("Alten Server-Socket geschlossen (vorheriger Lauf wurde nicht sauber beendet)")
	end
	MA3_MCP_RUNNING = false


	local okSock, socket = pcall(require, "socket")
	if not okSock or type(socket) ~= "table" then
		log("LuaSocket nicht ladbar: %s", tostring(socket))
		return
	end
	if not json then log("Warnung: json.lua nicht ladbar, /mcp antwortet mit Fehler") end

	math.randomseed(math.floor(socket.gettime() * 1000) % 2147483647)

	-- Netzwerk-Konfiguration: Argument > globale Variable > Standard 127.0.0.1
	local arg = trim(tostring(argument or "")):lower()
	if arg == "net" then setGvar("MA3MCP_BIND", "0.0.0.0")
	elseif arg:match("^net=") then
		local ip = arg:match("^net=([%d%.]+)$")
		if ip then setGvar("MA3MCP_BIND", ip) else log("Ungueltiges Argument %s (erwartet net=<IPv4>)", arg) end
	elseif arg == "local" then setGvar("MA3MCP_BIND", "127.0.0.1") end
	local bind = gvar("MA3MCP_BIND") or "127.0.0.1"
	if not (bind == "0.0.0.0" or bind:match("^%d+%.%d+%.%d+%.%d+$")) then
		log("MA3MCP_BIND '%s' ungueltig, nutze 127.0.0.1", bind)
		bind = "127.0.0.1"
	end
	local port = tonumber(gvar("MA3MCP_PORT") or "") or PORT
	NET.mode = not isLoopback(bind)
	NET.bind = bind
	NET.port = port
	NET.allow = gvar("MA3MCP_ALLOW")
	NET.token = nil
	if NET.mode then
		local dir = pluginDir and pluginDir()
		local path = dir and (dir .. "/" .. NET_TOKEN_FILE)
		local tok
		if arg ~= "newtoken" then
			if path then
				local f = io.open(path, "rb")
				if f then tok = trim(f:read("a") or ""); f:close() end
			end
			if not tok or #tok < 32 then tok = gvar("MA3MCP_TOKEN") end
		end
		if not tok or #tok < 32 then
			tok = randomHex(48)
			local saved = false
			if path then
				local f = io.open(path, "wb")
				if f then f:write(tok); f:close(); saved = true end
			end
			if not saved then setGvar("MA3MCP_TOKEN", tok) end
			log("Neues Netzwerk-Token erzeugt (%s)", saved and path or "globale Variable MA3MCP_TOKEN")
		end
		NET.token = tok
	end

	local okBind, srv, bindErr = pcall(socket.bind, bind, port)
	if not okBind or not srv then
		log("Port %s:%d nicht verfuegbar: %s (laeuft der Server schon?)", bind, port, tostring(bindErr or srv))
		return
	end
	server = srv
	MA3_MCP_SOCKET = srv
	server:settimeout(0)
	if NET.mode and bind ~= "0.0.0.0" then
		local okB2, srv2 = pcall(socket.bind, "127.0.0.1", port)
		if okB2 and srv2 then
			server2 = srv2
			MA3_MCP_SOCKET2 = srv2
			server2:settimeout(0)
			log("Zusaetzlich lokal erreichbar: http://127.0.0.1:%d/ (ohne Token)", port)
		else
			log("Loopback 127.0.0.1:%d nicht verfuegbar: %s", port, tostring(srv2))
		end
	end
	MA3_MCP_RUNNING = true
	stopRequested = false
	pendingMain = nil
	pcall(writeToken)
	local served = 0
	log("MCP-Server %s laeuft: http://%s:%d/mcp  (Uebersicht: http://%s:%d/)", SERVER_VERSION, bind, port, bind, port)
	if NET.mode then
		log("NETZWERK-MODUS: erreichbar ueber alle/angegebene Schnittstelle(n) %s:%d. Clients brauchen den Header", bind, port)
		log("  Authorization: Bearer %s", NET.token)
		log("  Zugriff einschraenken: SetGlobalVariable \"MA3MCP_ALLOW\" \"192.168.1.\" ; zurueck auf lokal: Plugin-Argument 'local'")
		log("  Token erneut anzeigen: Plugin \"MA3 MCP\" \"token\"")
		-- MessageBox ist modal; der Socket ist schon gebunden, Anfragen warten bis OK gedrueckt ist
		if arg == "net" or arg:match("^net=") or arg == "newtoken" then showNetBox(bind, port, NET.token) end
	end

	local okLoop, loopErr = pcall(function()
		while MA3_MCP_RUNNING and not stopRequested do
			local client = server:accept()
			if not client and server2 then client = server2:accept() end
			if client then
				served = served + 1
				local okReq, req, rerr, rstatus = pcall(readRequest, client)
				if okReq and req then
					local okH, herr = xpcall(handleHttp, debug.traceback, client, req)
					if not okH then
						log("Fehler bei %s %s: %s", req.method, req.path, tostring(herr))
						pcall(sendJson, client, 500, rpcError(nil, -32603, "Internal error"))
					end
				else
					local m = okReq and rerr or req
					log("Fehlerhafte Anfrage: %s", tostring(m))
					pcall(send, client, (okReq and rstatus) or 400, "text/plain", tostring(m))
				end
				pcall(function() client:close() end)
			end
			MA3_MCP_HEARTBEAT = os.time()
			coroutine.yield(0.01)   -- Zeit an MA3 zurueckgeben (siehe Kopfkommentar)
		end
	end)

	if not okLoop then log("Server-Schleife abgebrochen: %s", tostring(loopErr)) end
	MA3_MCP_RUNNING = false
	closeServer()
	if pendingMain then
		local nextMain = pendingMain
		pendingMain = nil
		log("MCP-Server %s beendet, starte neu geladenen Code", SERVER_VERSION)
		return nextMain(displayHandle, argument)   -- Tail-Call: kein Wachsen des Stacks bei vielen Reloads
	end
	log("MCP-Server gestoppt (%d HTTP-Anfragen)", served)
end

local function Cleanup()
	MA3_MCP_RUNNING = false
	closeServer()
end

return Main, Cleanup
