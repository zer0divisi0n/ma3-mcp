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
local SERVER_VERSION  = "0.1.1"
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

-- ================================================================ Tools
-- Ein Tool = ein Eintrag in dieser Tabelle. Felder:
--   name, title, description, inputSchema (JSON Schema), annotations (optional), handler(args)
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
		.. "sowie den Showfile-Status (inkl. ob ungespeicherte Aenderungen vorliegen).",
	inputSchema = obj({ type = "object", properties = obj(), additionalProperties = false }),
	annotations = obj({ readOnlyHint = true, destructiveHint = false, idempotentHint = true, openWorldHint = false }),
	handler = function(args)
		local user, profile = try(CurrentUser), try(CurrentProfile)
		return obj({
			version = try(Version),
			host_os = try(HostOS),
			host_type = try(HostType),
			host_subtype = try(HostSubType),
			user = user and hName(user) or nil,
			user_profile = profile and hName(profile) or nil,
			showfile_status = try(GetShowFileStatus),
			unsaved_changes = try(NeedShowSave),
			lua = _VERSION,
			mcp_server = SERVER_NAME .. " " .. SERVER_VERSION,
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
		.. "werden nur mit confirm=true ausgefuehrt. Beispiele: 'Fixture 1 At 75', 'Go+ Sequence 1', 'ClearAll'.",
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
	handler = function(args)
		local command = trim(args.command or "")
		if command == "" then return nil, "Leerer Befehl." end
		local hits = dangerousHits(command)
		if #hits > 0 and args.confirm ~= true then
			return nil, "Nicht ausgefuehrt: Der Befehl enthaelt potenziell gefaehrliche Schluesselwoerter ("
				.. table.concat(hits, ", ") .. "). Wenn das wirklich gewollt ist, erneut mit confirm=true aufrufen."
		end
		local ok, res = pcall(Cmd, command)
		if not ok then return nil, "Cmd() ist fehlgeschlagen: " .. tostring(res) end
		local result = tostring(res)
		log("Befehl: %s -> %s", command, result)
		local data = obj({ command = command, result = result, ok = (result == "OK"), guarded_keywords = arr(hits) })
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

local function toolsListResult()
	local list = arr()
	for _, t in ipairs(TOOLS) do
		list[#list + 1] = obj({
			name = t.name, title = t.title, description = t.description,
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

	local ok, data, errMsg, errData = pcall(tool.handler, args)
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
h3{font-size:13px;text-transform:uppercase;letter-spacing:.04em;color:var(--muted);margin:16px 0 4px}
</style></head><body><main>
<h1 id="title"></h1><div class="muted" id="sub"></div><div class="meta" id="meta"></div>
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
