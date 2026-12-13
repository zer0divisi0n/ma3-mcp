-- mcp_socket_test.lua
-- Machbarkeitstest: kleiner HTTP-Server direkt in einem grandMA3-Lua-Plugin (getestet gegen 2.5.0.3).
--
-- Start:  Plugin "MCP Socket Test"         (nochmal aufrufen = stoppen)
-- Stopp:  GET http://127.0.0.1:8765/stop   oder automatisch nach 120 s
--
-- Vorbild fuer Aufbau und Yield: MAs eigene Bibliothek
--   gma3_2.5.0/shared/resource/lib_plugins/requirements/gma3_webserver.lua
-- coroutine.yield(<Sekunden>) ist im Handbuch dokumentiert:
--   lua_interface_progressbar ("Add a yield to allow other functions"), lua_objectfree_gettopmodal,
--   Release Notes 2.0 (key_rn_v2_0) und 2.1 (key_rn_v2_1).

local pluginName    = select(1, ...)
local componentName = select(2, ...)
local signalTable   = select(3, ...)
local myHandle      = select(4, ...)

local HOST         = "127.0.0.1"
local PORT         = 8765
local RUN_SECONDS  = 120
local CLIENT_TIMEOUT = 1.0   -- Sekunden je Client-Lesevorgang
local MAX_BODY     = 1024 * 1024

local server = nil

-- ---------------------------------------------------------------- Hilfen

local function log(fmt, ...)
	local ok, msg = pcall(string.format, "[MCP-Test] " .. fmt, ...)
	if not ok then msg = "[MCP-Test] " .. tostring(fmt) end
	pcall(Printf, msg)
end

-- MA3-API-Aufruf absichern; liefert Wert oder Fallback.
local function safe(fn, fallback)
	if type(fn) ~= "function" then return fallback end
	local ok, v = pcall(fn)
	if ok and v ~= nil then return tostring(v) end
	return fallback
end

local function jsonEscape(s)
	s = tostring(s)
	s = s:gsub('[%c"\\]', function(c)
		if c == '"' then return '\\"'
		elseif c == '\\' then return '\\\\'
		elseif c == '\n' then return '\\n'
		elseif c == '\r' then return '\\r'
		elseif c == '\t' then return '\\t'
		else return string.format("\\u%04x", c:byte()) end
	end)
	return '"' .. s .. '"'
end

-- einfache JSON-Ausgabe fuer flache Tabellen (Reihenfolge fest vorgegeben)
local function jsonObject(keys, t)
	local parts = {}
	for _, k in ipairs(keys) do
		local v = t[k]
		local enc
		if v == nil then enc = "null"
		elseif type(v) == "boolean" or type(v) == "number" then enc = tostring(v)
		else enc = jsonEscape(v) end
		parts[#parts + 1] = jsonEscape(k) .. ":" .. enc
	end
	return "{" .. table.concat(parts, ",") .. "}"
end

local function closeServer()
	if server then
		pcall(function() server:close() end)
		server = nil
		log("Server-Socket geschlossen")
	end
end

-- ---------------------------------------------------------------- HTTP

-- liest Request-Zeile, Header und (bei Content-Length) den Body
local function readRequest(client)
	client:settimeout(CLIENT_TIMEOUT)
	local requestLine, err = client:receive("*l")
	if not requestLine then return nil, "keine Request-Zeile (" .. tostring(err) .. ")" end

	local method, path = requestLine:match("^(%u+)%s+(%S+)")
	if not method then return nil, "ungueltige Request-Zeile: " .. requestLine end

	local headers = {}
	while true do
		local line, herr = client:receive("*l")
		if not line then return nil, "Header abgebrochen (" .. tostring(herr) .. ")" end
		if line == "" then break end
		local k, v = line:match("^([^:]+):%s*(.*)$")
		if k then headers[k:lower()] = v end
	end

	local body = nil
	local len = tonumber(headers["content-length"] or "")
	if len and len > 0 then
		if len > MAX_BODY then return nil, "Body zu gross: " .. len end
		local data, berr, partial = client:receive(len)
		body = data or partial
		if not data then log("Body unvollstaendig (%s)", tostring(berr)) end
	end

	return { method = method, path = path, headers = headers, body = body }
end

local function sendResponse(client, status, statusText, body)
	local head = table.concat({
		"HTTP/1.1 " .. status .. " " .. statusText,
		"Content-Type: application/json",
		"Content-Length: " .. #body,
		"Connection: close",
		"", ""
	}, "\r\n")
	client:settimeout(CLIENT_TIMEOUT)
	local ok, err = client:send(head .. body)
	if not ok then log("Senden fehlgeschlagen: %s", tostring(err)) end
end

-- ---------------------------------------------------------------- Hauptprogramm

local function Main(displayHandle, argument)
	-- Zweiter Aufruf waehrend der Server laeuft: stoppen.
	if MCP_SOCKET_TEST_RUNNING then
		MCP_SOCKET_TEST_RUNNING = false
		log("Stopp angefordert (Plugin erneut aufgerufen)")
		return
	end

	local okSock, socket = pcall(require, "socket")
	if not okSock or type(socket) ~= "table" then
		log("LuaSocket nicht ladbar: %s", tostring(socket))
		return
	end

	-- Ist MAs mitgelieferte json.lua (rxi) ladbar? Nur als Info fuer spaeter.
	local okJson = pcall(require, "json")

	local info = {
		version  = safe(Version, "?"),
		hostos   = safe(HostOS, "?"),
		hosttype = safe(HostType, "?"),
		luasocket = tostring(socket._VERSION),
		lua = _VERSION,
		json_lib = okJson,
	}

	local okBind, srvOrErr, bindErr = pcall(socket.bind, HOST, PORT)
	if not okBind or not srvOrErr then
		log("bind %s:%d fehlgeschlagen: %s", HOST, PORT, tostring(bindErr or srvOrErr))
		return
	end
	server = srvOrErr
	server:settimeout(0)

	MCP_SOCKET_TEST_RUNNING = true
	local served = 0
	local startTime = socket.gettime()
	local lastBeat = startTime
	local loops = 0
	log("lauscht auf http://%s:%d/  (%s, %s, %s, %s) - stoppt nach %d s oder per /stop",
		HOST, PORT, info.version, info.hosttype, info.luasocket, info.lua, RUN_SECONDS)

	local okLoop, loopErr = pcall(function()
		while MCP_SOCKET_TEST_RUNNING do
			loops = loops + 1
			local now = socket.gettime()
			if now - startTime >= RUN_SECONDS then
				log("Zeitlimit %d s erreicht", RUN_SECONDS)
				break
			end
			if now - lastBeat >= 10 then
				lastBeat = now
				log("laeuft noch, %d s, %d Anfragen, %d Schleifen", math.floor(now - startTime), served, loops)
			end

			local client = server:accept()
			if client then
				local t0 = socket.gettime()
				local okReq, req, rerr = pcall(readRequest, client)
				if okReq and req then
					served = served + 1
					local stop = (req.path == "/stop")
					local body = jsonObject(
						{ "ok", "method", "path", "version", "hostos", "hosttype", "luasocket", "lua",
						  "json_lib", "served", "uptime_s", "echo", "stopping" },
						{
							ok = true, method = req.method, path = req.path,
							version = info.version, hostos = info.hostos, hosttype = info.hosttype,
							luasocket = info.luasocket, lua = info.lua, json_lib = info.json_lib,
							served = served, uptime_s = math.floor(now - startTime),
							echo = req.body, stopping = stop,
						})
					pcall(sendResponse, client, 200, "OK", body)
					log("#%d %s %s (%d Byte Body, %.0f ms)", served, req.method, req.path,
						req.body and #req.body or 0, (socket.gettime() - t0) * 1000)
					if stop then MCP_SOCKET_TEST_RUNNING = false end
				else
					local msg = okReq and rerr or req
					log("Fehlerhafte Anfrage: %s", tostring(msg))
					pcall(sendResponse, client, 400, "Bad Request",
						jsonObject({ "ok", "error" }, { ok = false, error = tostring(msg) }))
				end
				pcall(function() client:close() end)
			end

			-- an MA3 zurueckgeben, damit die Oberflaeche fluessig bleibt
			coroutine.yield(0.01)
		end
	end)

	if not okLoop then log("Fehler in der Schleife: %s", tostring(loopErr)) end
	MCP_SOCKET_TEST_RUNNING = false
	closeServer()
	log("gestoppt, %d Anfragen beantwortet", served)
end

-- Wird von MA3 beim Beenden/Neuladen des Plugins aufgerufen.
local function Cleanup()
	MCP_SOCKET_TEST_RUNNING = false
	closeServer()
end

return Main, Cleanup
