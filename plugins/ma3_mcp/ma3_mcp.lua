-- ma3_mcp.lua
-- grandMA3 MCP-Server als Lua-Plugin (Streamable HTTP, JSON-RPC 2.0).
-- Zielversion: grandMA3 onPC 2.5.0.3 (Lua 5.5, LuaSocket 3.0-rc1).
--
--   Start:   Plugin "MA3 MCP"     (erneuter Aufruf = Stopp)
--   MCP:     POST http://127.0.0.1:8765/mcp
--   Info:    GET  http://127.0.0.1:8765/            (Uebersichtsseite mit allen Tools)
--            GET  http://127.0.0.1:8765/tools.json  (tools/list-Ergebnis)
--   Stopp:   POST http://127.0.0.1:8765/stop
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

-- ================================================================ Konfiguration

local HOST            = "127.0.0.1"   -- nur lokal erreichbar; nicht aendern ohne Authentifizierung
local PORT            = 8765
local CLIENT_TIMEOUT  = 1.0           -- Sekunden je Lesevorgang eines Clients
local MAX_BODY        = 1024 * 1024
local SERVER_NAME     = "grandma3-mcp"
local SERVER_TITLE    = "grandMA3 MCP Server"
local SERVER_VERSION  = "0.2.1"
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

local function encodeString(s)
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
			local onlyAt = funcWords["at"] and next(funcWords, nil) ~= nil
			for fw in pairs(funcWords) do if fw ~= "at" then onlyAt = false end end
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
--   Standard Admin), levelText (optional, fuer die Beschreibung), handler(args, rights)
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
		}),
		additionalProperties = false,
	}),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	minLevel = VIEW,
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
				.. "mit ma3_get_object Showdaten lesen, mit ma3_command Befehle ausfuehren. "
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
	[403] = "Forbidden", [404] = "Not Found", [405] = "Method Not Allowed", [413] = "Payload Too Large",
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
	return { method = method, path = path, target = target, headers = headers, body = body }
end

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
local function originAllowed(origin)
	if origin == nil or origin == "" then return true end
	local host = origin:match("^https?://(%[[^%]]+%])") or origin:match("^https?://([^/:]+)")
	return host == "localhost" or host == "127.0.0.1" or host == "[::1]"
end

-- ================================================================ Uebersichtsseite (GET /)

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
h3{font-size:13px;text-transform:uppercase;letter-spacing:.04em;color:var(--muted);margin:16px 0 4px}
</style></head><body><main>
<h1 id="title"></h1><div class="muted" id="sub"></div><div class="meta" id="meta"></div>
<div class="rights" id="rights"></div>
<div id="tools"></div>
<p class="muted">Diese Seite wird live aus der Tool-Tabelle des Plugins erzeugt. Maschinenlesbar: <a href="/tools.json">/tools.json</a>. Fuer Entwicklung: <code>npx @modelcontextprotocol/inspector</code>.</p>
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
      const r = await fetch('/mcp', { method: 'POST', headers: { 'Content-Type': 'application/json', 'Accept': 'application/json, text/event-stream' }, body: JSON.stringify(body) });
      const j = await r.json();
      out.textContent = '→ ' + JSON.stringify(body, null, 2) + '\n\n← HTTP ' + r.status + '\n' + JSON.stringify(j, null, 2);
    } catch (e) { out.textContent = 'Fehler: ' + e; }
  };
  const left = $('div', {}, $('h3', {}, 'Beschreibung'), $('div', {}, t.description || ''), $('h3', {}, 'Ausprobieren'), form);
  const right = $('div', {}, $('h3', {}, 'inputSchema'), $('pre', {}, JSON.stringify(t.inputSchema, null, 2)),
    $('h3', {}, 'annotations'), $('pre', {}, JSON.stringify(a, null, 2)), $('h3', {}, 'Ergebnis'), out);
  document.getElementById('tools').append($('details', { class: 'tool' }, sum, $('div', { class: 'body' }, $('div', { class: 'grid' }, left, right))));
}
</script></body></html>]==]

local function overviewHtml()
	local data = encode(obj({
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

-- ================================================================ Request-Routing

local stopRequested = false

local function handleHttp(client, req)
	if not originAllowed(req.headers["origin"]) then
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
		return send(client, 200, "text/html; charset=utf-8", overviewHtml())
	elseif req.path == "/tools.json" and req.method == "GET" then
		return sendJson(client, 200, toolsListResult())
	elseif req.path == "/stop" and req.method == "POST" then
		stopRequested = true
		return sendJson(client, 200, obj({ ok = true, stopping = true }))
	end
	return send(client, 404, "text/plain", "Not Found")
end

-- ================================================================ Server-Schleife

local server = nil

local function closeServer()
	if server then
		pcall(function() server:close() end)
		server = nil
		log("Server-Socket geschlossen")
	end
end

local function Main(displayHandle, argument)
	if MA3_MCP_RUNNING then
		MA3_MCP_RUNNING = false
		log("Stopp angefordert")
		return
	end

	local okSock, socket = pcall(require, "socket")
	if not okSock or type(socket) ~= "table" then
		log("LuaSocket nicht ladbar: %s", tostring(socket))
		return
	end
	if not json then log("Warnung: json.lua nicht ladbar, /mcp antwortet mit Fehler") end

	math.randomseed(math.floor(socket.gettime() * 1000) % 2147483647)

	local okBind, srv, bindErr = pcall(socket.bind, HOST, PORT)
	if not okBind or not srv then
		log("Port %s:%d nicht verfuegbar: %s (laeuft der Server schon?)", HOST, PORT, tostring(bindErr or srv))
		return
	end
	server = srv
	server:settimeout(0)
	MA3_MCP_RUNNING = true
	stopRequested = false
	local served = 0
	log("MCP-Server %s laeuft: http://%s:%d/mcp  (Uebersicht: http://%s:%d/)", SERVER_VERSION, HOST, PORT, HOST, PORT)

	local okLoop, loopErr = pcall(function()
		while MA3_MCP_RUNNING and not stopRequested do
			local client = server:accept()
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
			coroutine.yield(0.01)   -- Zeit an MA3 zurueckgeben (siehe Kopfkommentar)
		end
	end)

	if not okLoop then log("Server-Schleife abgebrochen: %s", tostring(loopErr)) end
	MA3_MCP_RUNNING = false
	closeServer()
	log("MCP-Server gestoppt (%d HTTP-Anfragen)", served)
end

local function Cleanup()
	MA3_MCP_RUNNING = false
	closeServer()
end

return Main, Cleanup
