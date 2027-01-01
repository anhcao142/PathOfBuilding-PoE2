-- Path of Building
--
-- Module: PoB MCP
-- Serves the headless program to an AI assistant as an MCP server on stdin and stdout
--

local ffi = require("ffi")

local defaultStats = {
	"Life", "EnergyShield", "Armour", "Evasion", "EvadeChance", "DeflectChance", "Spirit", "SpiritUnreserved",
	"FireResist", "ColdResist", "LightningResist", "ChaosResist",
	"PhysicalMaximumHitTaken", "FireMaximumHitTaken", "ColdMaximumHitTaken", "LightningMaximumHitTaken", "ChaosMaximumHitTaken",
	"TotalEHP", "CombinedDPS", "AverageDamage", "Speed", "MinionCombinedDPS",
}
local defaultStatWeights = { FullDPS = 1, TotalEHP = 0.5 }
local protocolVersions = { ["2024-11-05"] = true, ["2025-03-26"] = true, ["2025-06-18"] = true, ["2025-11-25"] = true }
local latestProtocolVersion = "2025-11-25"
local tradeRealm = "poe2"
local instantBuyoutIndex = 1
local maxTradeTime = 60
local connectTimeout = 10
local downloadTimeout = 60
local loginPollInterval = 0.01
local loginClockDivisor = 5

local isWindows = ffi.os == "Windows"

local function fail(fmt, ...)
	error(string.format(fmt, ...), 0)
end

-- Reading a line must not pull the next request into the C buffer, where hasInput cannot see it
io.stdin:setvbuf("no")

function print(...)
	local parts = { }
	for i = 1, select("#", ...) do
		parts[i] = tostring((select(i, ...)))
	end
	io.stderr:write(table.concat(parts, "\t"), "\n")
end

-- HeadlessWrapper.lua is not part of an installed PoB, so there it sits next to this file.
-- PoB's entry scripts start with a "#" line, which loadstring rejects
function loadfile(path)
	local file, errMsg = io.open(path, "rb")
	file = file or io.open("mcp/" .. path, "rb")
	if not file then
		return nil, errMsg
	end
	local source = file:read("*a")
	file:close()
	return loadstring((source:gsub("^#[^\n]*", "")), "@" .. path)
end

function dofile(path)
	return assert(loadfile(path))()
end

local repoWrapper = io.open("HeadlessWrapper.lua", "r")
if repoWrapper then
	repoWrapper:close()
	package.path = "../runtime/lua/?.lua;../runtime/lua/?/init.lua;" .. package.path
	package.preload["lua-utf8"] = function()
		return setmetatable({ next = function(_, index, offset) return index + offset end }, { __index = string })
	end
else
	package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path
	package.cpath = "./?.dll;" .. package.cpath
end

arg = { }
local luaRequire = require
dofile("HeadlessWrapper.lua")
require = luaRequire
if not build then
	error("Path of Building did not start")
end

local dkjson = require("dkjson")
local configOptions = require("Modules.ConfigOptions")

local hasInput
if isWindows then
	ffi.cdef[[
		void *GetStdHandle(uint32_t id);
		int PeekNamedPipe(void *pipe, void *buffer, uint32_t size, uint32_t *read, uint32_t *available, uint32_t *left);
		int CreateDirectoryA(const char *path, void *security);
	]]
	local STD_INPUT_HANDLE = 0xFFFFFFF6
	function hasInput()
		local available = ffi.new("uint32_t[1]")
		local isOpen = ffi.C.PeekNamedPipe(ffi.C.GetStdHandle(STD_INPUT_HANDLE), nil, 0, nil, available, nil) ~= 0
		return not isOpen or available[0] > 0
	end
else
	ffi.cdef[[
		struct pollfd { int fd; short events; short revents; };
		int poll(struct pollfd *files, unsigned int count, int timeout);
		unsigned short umask(unsigned short mask);
		int mkdir(const char *path, unsigned short mode);
	]]
	local POLLIN = 1
	function hasInput()
		return ffi.C.poll(ffi.new("struct pollfd[1]", { { fd = 0, events = POLLIN } }), 1, 0) ~= 0
	end
end

-- The login is kept apart from the desktop program's own Settings.xml, so the two never overwrite each other
local function openUserPath()
	local userPath
	if isWindows then
		userPath = assert(os.getenv("LOCALAPPDATA"), "LOCALAPPDATA is not set") .. "\\pob-mcp\\"
		ffi.C.CreateDirectoryA(userPath, nil)
	else
		userPath = assert(os.getenv("HOME"), "HOME is not set") .. "/Library/Application Support/pob-mcp/"
		ffi.C.umask(tonumber("077", 8))
		ffi.C.mkdir(userPath, tonumber("700", 8))
	end
	main:ChangeUserPath(userPath, true)
	main.disableDevAutoSave = true
	main.api = new("PoEAPI"):PoEAPI(main.lastToken, main.lastRefreshToken, main.tokenExpiry)
end

local function takePobError()
	local prompt = launch.promptMsg
	launch.promptMsg = nil
	return prompt and StripEscapes(prompt):gsub("^Error:%s*", ""):gsub("\n[^\n]*\nPress Enter.*$", "")
end

local function raisePobError()
	local errMsg = takePobError()
	if errMsg then
		error(errMsg, 0)
	end
end

local login = { isPending = false }
local subScripts = { }

-- The login script waits for the browser in server:accept(). Yielding there instead lets the tools keep working
local function newCallbackServer()
	local server = require("socket").tcp4()
	local callbackServer = { }
	function callbackServer:settimeout() end
	function callbackServer:accept()
		server:settimeout(loginPollInterval)
		local client = server:accept()
		if not client then
			coroutine.yield()
		end
		return client
	end
	return setmetatable(callbackServer, { __index = function(_, method)
		return function(_, ...)
			return server[method](server, ...)
		end
	end })
end

local function requireForSubScript(name)
	if name == "socket" then
		return { tcp4 = newCallbackServer }
	elseif name == "lcurl.safe" then
		local curl = require(name)
		-- PoB sets no time limit, and here a download blocks every tool
		local function easy()
			local request = curl.easy()
			request:setopt(curl.OPT_CONNECTTIMEOUT, connectTimeout)
			request:setopt(curl.OPT_TIMEOUT, downloadTimeout)
			return request
		end
		return setmetatable({ easy = easy }, { __index = curl })
	end
	return require(name)
end

local subScriptEnv = {
	require = requireForSubScript,
	-- The login script gives up after 60 seconds on its clock. The user first has to carry the URL
	-- to a browser on the PC, so the clock runs slower
	os = { time = function() return math.floor(os.time() / loginClockDivisor) end },
}

-- The caller registers the returned id after this call, so the script cannot run here
function LaunchSubScript(scriptText, _, _, ...)
	local chunk = assert(loadstring(scriptText))
	setfenv(chunk, setmetatable({ }, { __index = function(_, name) return subScriptEnv[name] or _G[name] end }))
	local script = { thread = coroutine.create(chunk), args = { ... }, argCount = select("#", ...) }
	table.insert(subScripts, script)
	return script
end

-- A process started over SSH has no desktop to show a browser on
function OpenURL(url)
	login.url = url
end

local function finishStep(script, isOk, ...)
	if coroutine.status(script.thread) == "suspended" then
		table.insert(subScripts, script)
	elseif isOk then
		launch:OnSubFinished(script, ...)
	else
		launch:OnSubError(script, ...)
	end
end

local function runSubScripts()
	local queuedScripts = subScripts
	subScripts = { }
	for _, script in ipairs(queuedScripts) do
		finishStep(script, coroutine.resume(script.thread, unpack(script.args, 1, script.argCount)))
	end
	if login.isPending and #subScripts == 0 then
		login.isPending = false
		login.errorText = takePobError() or "the login ended without an answer"
	end
end

local function requireLogin()
	runSubScripts()
	local isLoggedIn = false
	main.api:ValidateAuth(function(isValid, isRefreshed)
		isLoggedIn = isValid
		if isRefreshed then
			main.api:UpdateMain()
		end
	end)
	runSubScripts()
	if not isLoggedIn then
		fail("not logged in to pathofexile.com, or the login could not be renewed. Call pob_login first")
	end
end

local isBuildLoaded = false

local function requireBuild()
	if not isBuildLoaded then
		fail("no build is loaded. Call pob_load first")
	end
end

local function recalculate()
	build.buildFlag = true
	runCallback("OnFrame")
	raisePobError()
end

local function statValue(output, name)
	local value = output[name]
	local minionStat = name:match("^Minion(.+)")
	if value == nil and minionStat and output.Minion then
		value = output.Minion[minionStat]
	end
	if type(value) ~= "table" then
		return value
	end
end

local function jsonValue(value)
	if value == math.huge then
		return "Infinity"
	elseif value == -math.huge then
		return "-Infinity"
	elseif type(value) == "number" then
		return round(value, 2)
	end
	return value
end

local function jsonObject(tbl)
	return setmetatable(tbl, { __jsontype = "object" })
end

local function jsonArray(tbl)
	return setmetatable(tbl, { __jsontype = "array" })
end

local function readStats(output, names)
	local stats = jsonObject({ })
	for _, name in ipairs(names) do
		stats[name] = jsonValue(statValue(output, name))
	end
	return stats
end

local function statDifferences(baseOutput, output)
	local differences = jsonObject({ })
	for _, name in ipairs(defaultStats) do
		local baseValue = statValue(baseOutput, name) or 0
		local value = statValue(output, name) or 0
		local difference = jsonValue(value - baseValue)
		if value ~= baseValue and difference ~= 0 then
			differences[name] = difference
		end
	end
	return differences
end

local function checkInteger(value, name, min, max)
	if type(value) ~= "number" or value % 1 ~= 0 or value < min or value > max then
		fail("%s must be a whole number from %d to %d", name, min, max)
	end
	return value
end

local function checkString(value, name)
	if type(value) ~= "string" or value == "" then
		fail("%s must be a non-empty string", name)
	end
	return value
end

local function checkStringList(value, name)
	if type(value) ~= "table" or #value == 0 then
		fail("%s must be a non-empty list of strings", name)
	end
	return value
end

local function readFile(path)
	local file, errMsg = io.open(path, "rb")
	if not file then
		fail("cannot open the build file: %s", errMsg)
	end
	local text = file:read("*a")
	file:close()
	if not text then
		fail("cannot read the build file: %s is not a file", path)
	end
	return text
end

local function decodeBuildCode(code)
	local compressed = common.base64.decode(code:gsub("-", "+"):gsub("_", "/"))
	local hasZlibHeader = compressed:sub(1, 1) == "x"
	local xmlText = hasZlibHeader and Inflate(compressed)
	if not xmlText then
		fail("the text is not a valid PoB build code")
	end
	return xmlText
end

local function downloadNinjaBuild(ninja)
	if type(ninja) ~= "table" then
		fail("ninja must be an object with account, name and overview")
	end
	local link = string.format("pob2://poeninja/overview/code?account=%s&name=%s&overview=%s",
		(urlEncode(checkString(ninja.account, "ninja.account"))),
		(urlEncode(checkString(ninja.name, "ninja.name"))),
		(urlEncode(checkString(ninja.overview, "ninja.overview"))))
	local isDownloaded, response = false, "no answer"
	buildSites.DownloadBuild(link, nil, function(isSuccess, body)
		isDownloaded, response = isSuccess, body
	end)
	runSubScripts()
	raisePobError()
	if not isDownloaded then
		fail("poe.ninja download failed: %s", response)
	end
	return decodeBuildCode(response)
end

local buildSources = {
	path = function(path) return readFile(checkString(path, "path")) end,
	xml = function(xmlText) return checkString(xmlText, "xml") end,
	code = function(code) return decodeBuildCode(checkString(code, "code")) end,
	ninja = downloadNinjaBuild,
}

local function checkBuildXML(xmlText)
	local document, errMsg = common.xml.ParseXML(xmlText)
	local root = document and document[1]
	if type(root) ~= "table" then
		fail("the build is not valid XML: %s", errMsg or "no root element")
	elseif root.elem ~= "PathOfBuilding2" then
		fail("not a Path of Building (PoE2) build: the root element is %s", root.elem)
	end
	local buildNode
	for _, node in ipairs(root) do
		if node.elem == "Build" then
			buildNode = node
		end
	end
	if not buildNode then
		fail("the XML has no Build element, so it is not a saved build")
	elseif (buildNode.attrib.targetVersion or legacyTargetVersion) ~= liveTargetVersion then
		fail("the build was made for an older game version. Open and convert it in Path of Building first")
	end
end

local function loadBuild(arguments)
	local sourceName
	for name in pairs(buildSources) do
		if arguments[name] ~= nil then
			if sourceName then
				fail("give only one of path, xml, code and ninja")
			end
			sourceName = name
		end
	end
	if not sourceName then
		fail("give one of path, xml, code and ninja")
	end
	local xmlText = buildSources[sourceName](arguments[sourceName])
	checkBuildXML(xmlText)
	isBuildLoaded = false
	loadBuildFromXML(xmlText, "MCP build")
	local errMsg = takePobError()
	if errMsg then
		newBuild()
		launch.promptMsg = nil
		fail("PoB could not load the build: %s", errMsg)
	end
	isBuildLoaded = true
	return {
		level = build.characterLevel,
		class = build.spec.curClassName,
		ascendancy = build.spec.curAscendClassName,
		stats = readStats(build.calcsTab.mainOutput, defaultStats),
	}
end

local function listSkillGroups()
	local calculate = build.calcsTab:GetMiscCalculator()
	local skillGroups = jsonArray({ })
	for index, socketGroup in ipairs(build.skillsTab.socketGroupList) do
		local output = calculate({ mainSocketGroup = index }, false)
		skillGroups[index] = {
			index = index,
			label = StripEscapes(socketGroup.displayLabel or socketGroup.label or ""),
			CombinedDPS = jsonValue(output.CombinedDPS),
			MinionCombinedDPS = jsonValue(statValue(output, "MinionCombinedDPS")),
		}
	end
	return skillGroups
end

local function getStats(arguments)
	requireBuild()
	local names = defaultStats
	if arguments.stats ~= nil then
		names = checkStringList(arguments.stats, "stats")
		for _, name in ipairs(names) do
			checkString(name, "each entry of stats")
		end
	end
	if arguments.skill ~= nil then
		local groupCount = #build.skillsTab.socketGroupList
		if groupCount == 0 then
			fail("the build has no skill groups")
		end
		build.mainSocketGroup = checkInteger(arguments.skill, "skill", 1, groupCount)
		recalculate()
	end
	return {
		skill = build.mainSocketGroup,
		stats = readStats(build.calcsTab.mainOutput, names),
		skills = arguments.skills == true and listSkillGroups() or nil,
	}
end

local function findConfigOption(name)
	local similarNames = { }
	for _, option in ipairs(configOptions) do
		if option.var == name then
			return option
		elseif option.var then
			local text = (option.var .. " " .. StripEscapes(option.label or "")):lower()
			if text:find(tostring(name):lower(), 1, true) then
				table.insert(similarNames, option.var)
			end
		end
	end
	fail("unknown config option %s. Similar options: %s", name, similarNames[1] and table.concat(similarNames, ", ") or "none")
end

local function checkConfigValue(option, value)
	if option.type == "list" then
		local allowedValues = { }
		for _, entry in ipairs(option.list) do
			if entry.val == value then
				return
			end
			table.insert(allowedValues, tostring(entry.val))
		end
		fail("%s must be one of: %s", option.var, table.concat(allowedValues, ", "))
	end
	local valueType = "number"
	if option.type == "check" then
		valueType = "boolean"
	elseif option.type == "text" then
		valueType = "string"
	end
	if type(value) ~= valueType then
		fail("%s must be a %s", option.var, valueType)
	end
end

local function applyConfig(input, values, changedNames)
	for _, name in ipairs(changedNames) do
		input[name] = values[name]
	end
	build.configTab:UpdateControls()
	build.configTab:BuildModList()
	recalculate()
end

local function setConfig(arguments)
	requireBuild()
	local configTab = build.configTab
	local input = configTab.configSets[configTab.activeConfigSetId].input
	if arguments.set ~= nil then
		if type(arguments.set) ~= "table" then
			fail("set must be an object of option names and values")
		end
		local changedNames = { }
		for name, value in pairs(arguments.set) do
			checkConfigValue(findConfigOption(name), value)
			table.insert(changedNames, name)
		end
		local previousInput = copyTable(input)
		local isApplied, errMsg = pcall(applyConfig, input, arguments.set, changedNames)
		if not isApplied then
			applyConfig(input, previousInput, changedNames)
			error(errMsg, 0)
		end
	end
	local config = jsonObject({ })
	for _, option in ipairs(configOptions) do
		if option.var and input[option.var] then
			config[option.var] = input[option.var]
		end
	end
	return { config = config, stats = readStats(build.calcsTab.mainOutput, defaultStats) }
end

local function isSlotUsed(slot)
	if slot.weaponSet then
		return slot.weaponSet == build.calcsTab.mainEnv.weaponSet and not slot.inactive
	end
	return slot.shown()
end

local function getItemSlot(slotName)
	build.itemsTab:UpdateSockets()
	local slotNames = { }
	for _, slot in ipairs(build.itemsTab.orderedSlots) do
		if isSlotUsed(slot) then
			if slot.slotName == slotName then
				return slot
			end
			table.insert(slotNames, slot.slotName)
		end
	end
	fail("%s is not a slot that the build uses now. Slots: %s", slotName, table.concat(slotNames, ", "))
end

local function hasGrantedSkill(item)
	return item and item.grantedSkills and #item.grantedSkills > 0
end

local function grantedSkillNote(slotName, isGrantedByNewItem)
	local equippedItem = build.itemsTab.items[build.itemsTab.slots[slotName].selItemId]
	if isGrantedByNewItem or hasGrantedSkill(equippedItem) then
		return "The new or the equipped item grants a skill. The differences do not add or remove that skill"
	end
end

local function compareItem(itemText, slotName, calculate, baseOutput)
	local item = new("Item"):Item(checkString(itemText, "item"))
	if not item.base then
		fail("the item text has no base type that PoB knows")
	elseif not build.itemsTab:IsItemValidForSlot(item, slotName) then
		fail("%s does not fit in %s", item.name, slotName)
	end
	local output = calculate({ repSlotName = slotName, repItem = item }, false)
	return {
		name = item.name,
		differences = statDifferences(baseOutput, output),
		note = grantedSkillNote(slotName, hasGrantedSkill(item)),
	}
end

local function compareItems(arguments)
	requireBuild()
	local slotName = getItemSlot(checkString(arguments.slot, "slot")).slotName
	local calculate, baseOutput = build.calcsTab:GetMiscCalculator()
	local results = jsonArray({ })
	for index, itemText in ipairs(checkStringList(arguments.items, "items")) do
		local isCompared, result = pcall(compareItem, itemText, slotName, calculate, baseOutput)
		results[index] = isCompared and result or { error = tostring(result) }
	end
	return { slot = slotName, results = results }
end

local function startLogin()
	if not login.isPending then
		login = { isPending = true }
		-- PoB clears the tokens of the object whose login fails, so a login that still works is kept apart
		local loginApi = new("PoEAPI"):PoEAPI()
		loginApi:FetchAuthToken(function(_, errMsg)
			login.isPending = false
			login.errorText = errMsg
			if not errMsg then
				main.api = loginApi
			end
			main.api:UpdateMain()
		end)
		runSubScripts()
	end
	if not login.isPending then
		fail("the login could not start: %s. It needs one of the local ports 49082 to 49084", login.errorText)
	end
	return {
		authorization_url = login.url,
		next_step = "Open the URL in a browser on the PC that runs this server, within 5 minutes, then call pob_login_status",
	}
end

local function getLoginStatus()
	runSubScripts()
	local isLoggedIn = main.api.authToken ~= nil
	return {
		logged_in = isLoggedIn,
		token_expires_at = isLoggedIn and os.date("!%Y-%m-%dT%H:%M:%SZ", main.api.tokenExpiry) or nil,
		login_pending = login.isPending,
		authorization_url = login.isPending and login.url or nil,
		last_login_error = login.errorText,
	}
end

local tradeRequests = new("TradeQueryRequests"):TradeQueryRequests()
local fetchedItems = { }
local listedTimes = { }
local skillGrantingIds = { }

-- PoB leaves the listing time and granted skills out of its results and stops at a listing without a price.
-- It also never reports back when a listing is gone between the search and the fetch, so the fetched items
-- are kept here too
local fetchResultBlock = tradeRequests.FetchResultBlock
function tradeRequests:FetchResultBlock(url, callback)
	fetchResultBlock(self, url, function(items, errMsg)
		for _, item in ipairs(items or { }) do
			table.insert(fetchedItems, item)
		end
		callback(items, errMsg)
	end)
	local request = self.requestQueue.fetch[#self.requestQueue.fetch]
	local onResponse = request.callback
	function request.callback(body, errMsg)
		local response = not errMsg and dkjson.decode(body)
		if response and response.result then
			for _, entry in pairs(response.result) do
				listedTimes[entry.id] = entry.listing.indexed
				skillGrantingIds[entry.id] = hasGrantedSkill(entry.item)
				entry.listing.price = entry.listing.price or { }
			end
			body = dkjson.encode(response)
		end
		onResponse(body, errMsg)
	end
end

local function hoursSince(timestamp)
	local year, month, day, hour, min, sec = (timestamp or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
	if not year then
		return nil
	end
	local listed = { year = year, month = month, day = day, hour = hour, min = min, sec = sec, isdst = false }
	return round((os.time(os.date("!*t")) - os.time(listed)) / 3600, 1)
end

local function runTradeRequests(isDone)
	local queue = tradeRequests.requestQueue
	local deadline = os.time() + maxTradeTime
	local retryTime = 0
	while not isDone() and (queue.search[1] or queue.fetch[1]) do
		if retryTime > deadline then
			fail("the trade site limits requests. Try again in %d seconds", math.max(retryTime - os.time(), 1))
		elseif os.time() > deadline then
			fail("the trade search took too long and was stopped after %d seconds", maxTradeTime)
		end
		tradeRequests:ProcessQueue(function(seconds)
			retryTime = os.time() + seconds
		end)
		if #subScripts == 0 then
			require("socket").sleep(1)
		end
		runSubScripts()
		if not isDone() then
			raisePobError()
		end
	end
end

local function searchTrade(limit, startSearch)
	fetchedItems = { }
	listedTimes = { }
	skillGrantingIds = { }
	tradeRequests.requestQueue.search = { }
	tradeRequests.requestQueue.fetch = { }
	tradeRequests.maxFetchPerSearch = limit
	local isDone = false
	local items, searchError
	startSearch(function(foundItems, errMsg)
		isDone, items, searchError = true, foundItems, errMsg
	end)
	local hasRun, runError = pcall(runTradeRequests, function() return isDone end)
	launch.promptMsg = nil
	if not hasRun then
		error(runError, 0)
	elseif searchError == "No Matching Results Found" then
		return { }
	elseif searchError then
		fail("trade search failed: %s", searchError)
	end
	return items or fetchedItems
end

local function getLeague(arguments)
	local league = arguments.league
	if league == nil and isBuildLoaded then
		league = build.importTab.lastLeague
	end
	if league == nil then
		fail("there is no loaded build that names a league, so give league")
	end
	return checkString(league, "league")
end

local function describeListing(listing)
	return {
		price = listing.amount and { amount = listing.amount, currency = listing.currency } or nil,
		seller = listing.trader,
		listed_hours_ago = hoursSince(listedTimes[listing.id]),
		item = listing.item_string,
	}
end

local function searchItems(arguments)
	if type(arguments.query) ~= "table" or type(arguments.query.query) ~= "table" then
		fail('query must be a trade2 search body: {"query": {...}, "sort": {...}}')
	end
	local limit = checkInteger(arguments.limit or 10, "limit", 1, 100)
	requireLogin()
	local league = getLeague(arguments)
	local listings = searchTrade(limit, function(callback)
		tradeRequests:SearchWithQuery(tradeRealm, league, dkjson.encode(arguments.query), callback)
	end)
	local results = jsonArray({ })
	for index, listing in ipairs(listings) do
		results[index] = describeListing(listing)
	end
	return { league = league, results = results }
end

local function findPowerStat(name)
	for _, powerStat in ipairs(data.powerStatList) do
		if powerStat.stat == name then
			return powerStat
		end
	end
	fail("unknown stat %s in weights", name)
end

local function readStatWeights(weights)
	if type(weights) ~= "table" or not next(weights) then
		fail("weights must be an object of stat names and numbers")
	end
	local statWeights = { }
	for name, weight in pairs(weights) do
		local powerStat = findPowerStat(name)
		if type(weight) ~= "number" or weight <= 0 then
			fail("the weight of %s must be a number above 0", name)
		end
		table.insert(statWeights, { label = powerStat.label, stat = name, transform = powerStat.transform, weightMult = weight })
	end
	return statWeights
end

local tradeGenerator

local function generateUpgradeQuery(slot, options)
	local query, queryError
	tradeGenerator = tradeGenerator or new("TradeQueryGenerator"):TradeQueryGenerator(build.itemsTab.tradeQuery)
	tradeGenerator.itemsTab = build.itemsTab
	tradeGenerator.tradeTypeIndex = instantBuyoutIndex
	tradeGenerator.calcContext = { }
	tradeGenerator.requesterCallback = function(_, queryTable, errMsg)
		query, queryError = queryTable, errMsg
	end
	tradeGenerator:StartQuery(slot, options)
	local weightThread = tradeGenerator.calcContext.co
	if not weightThread then
		fail("PoB cannot generate a weighted search for %s", slot.slotName)
	end
	-- TradeQueryGenerator:OnFrame does the same, but an installed PoB hides the error there
	while coroutine.status(weightThread) ~= "dead" do
		local isOk, errMsg = coroutine.resume(weightThread, tradeGenerator)
		if not isOk then
			fail("PoB could not work out the search weights: %s", errMsg)
		end
	end
	tradeGenerator:FinishQuery()
	if queryError then
		error(queryError, 0)
	end
	return query
end

local function weightedGain(baseOutput, output, statWeights)
	local totalWeight = 0
	for _, statWeight in ipairs(statWeights) do
		totalWeight = totalWeight + statWeight.weightMult
	end
	local baseValue = tradeGenerator.WeightedRatioOutputs(baseOutput, baseOutput, statWeights)
	local value = tradeGenerator.WeightedRatioOutputs(baseOutput, output, statWeights)
	return round((value - baseValue) / totalWeight * 100, 2)
end

-- Same preparation as in PoB's own trader: full quality, and the runes and anoint of the equipped item
local function testUpgrade(listing, slotName, statWeights)
	local calculate, baseOutput = build.calcsTab:GetMiscCalculator()
	local item = new("Item"):Item(listing.item_string)
	item:NormaliseQuality()
	item:BuildAndParseRaw()
	build.itemsTab:CopyAnointsAndAugments(item, true, true, slotName)
	local output = calculate({ repSlotName = slotName, repItem = item })
	return {
		gain_percent = weightedGain(baseOutput, output, statWeights),
		differences = statDifferences(baseOutput, output),
		note = grantedSkillNote(slotName, hasGrantedSkill(item) or skillGrantingIds[listing.id]),
	}
end

local function searchUpgrades(arguments)
	local slotName = checkString(arguments.slot, "slot")
	local limit = checkInteger(arguments.limit or 20, "limit", 1, 100)
	local maxPrice = arguments.max_price
	if maxPrice ~= nil and (type(maxPrice) ~= "number" or maxPrice <= 0) then
		fail("max_price must be a number above 0")
	end
	local currency = arguments.currency and checkString(arguments.currency, "currency")
	local statWeights = readStatWeights(arguments.weights or defaultStatWeights)
	requireLogin()
	requireBuild()
	local slot = getItemSlot(slotName)
	local league = getLeague(arguments)
	local query = generateUpgradeQuery(slot, {
		statWeights = statWeights,
		includeCorrupted = true,
		includeMirrored = true,
		jewelType = "Base",
		maxPrice = maxPrice,
		maxPriceType = currency,
	})
	local queryText = dkjson.encode({ query = query, sort = { ["statgroup.0"] = "desc" } })
	local listings = searchTrade(limit, function(callback)
		tradeRequests:SearchWithQueryWeightAdjusted(tradeRealm, league, queryText, callback)
	end)
	local results = jsonArray({ })
	for index, listing in ipairs(build.itemsTab.tradeQuery:FilterToSafeItems(listings, slotName)) do
		local result = describeListing(listing)
		local isTested, test = pcall(testUpgrade, listing, slotName, statWeights)
		if isTested then
			result.gain_percent = test.gain_percent
			result.differences = test.differences
			result.note = test.note
		else
			result.error = tostring(test)
		end
		results[index] = result
	end
	table.sort(results, function(a, b)
		return (a.gain_percent or -math.huge) > (b.gain_percent or -math.huge)
	end)
	return { league = league, slot = slotName, results = results }
end

local function inputSchema(properties, requiredNames)
	return { type = "object", properties = jsonObject(properties), required = requiredNames }
end

local tools = {
	{
		name = "pob_load",
		description = "Load a Path of Building (PoE2) build and return its level, class, ascendancy and main stats. Give exactly one source.",
		inputSchema = inputSchema({
			path = { type = "string", description = "Full path of a build XML file on the PC that runs this server" },
			xml = { type = "string", description = "The build XML itself" },
			code = { type = "string", description = "A PoB build code (the long text from Import/Export)" },
			ninja = {
				type = "object",
				description = "A character on the poe.ninja builds page",
				properties = {
					account = { type = "string", description = "Account with its number, such as name-1234" },
					name = { type = "string", description = "Character name" },
					overview = { type = "string", description = "League part of the poe.ninja URL, such as conquerors-of-wraeclast" },
				},
				required = { "account", "name", "overview" },
			},
		}),
		run = loadBuild,
	},
	{
		name = "pob_stats",
		description = "Stats of the loaded build for its selected skill group. Stats that do not apply to the build are left out.",
		inputSchema = inputSchema({
			stats = { type = "array", items = { type = "string" }, description = "PoB output names, such as Life or TotalEHP. Default: the main stats" },
			skill = { type = "integer", minimum = 1, description = "Select this skill group first. It stays selected for later calls" },
			skills = { type = "boolean", description = "Also list the skill groups with index, label and CombinedDPS" },
		}),
		run = getStats,
	},
	{
		name = "pob_config",
		description = "Read or change the Configuration options of the loaded build (boss, enemy frozen, charges and so on). Returns the options that are set and the stats with them. An unknown name returns similar option names.",
		inputSchema = inputSchema({
			set = { type = "object", description = 'Option names and values, such as {"enemyIsBoss": "Pinnacle", "conditionEnemyFrozen": true}' },
		}),
		run = setConfig,
	},
	{
		name = "pob_compare_items",
		description = "For each item, the change in the main stats if it replaced the item now in the slot. Only stats that change are listed. The build is not changed.",
		inputSchema = inputSchema({
			slot = { type = "string", description = "Slot name, such as Body Armour, Ring 1 or Weapon 1" },
			items = { type = "array", items = { type = "string" }, description = "Item texts as copied from the game or the trade site" },
		}, { "slot", "items" }),
		run = compareItems,
	},
	{
		name = "pob_login",
		description = "Start a login to pathofexile.com for the trade tools. Returns a URL that the user must open in a browser on the PC that runs this server. Show it to the user.",
		inputSchema = inputSchema({ }),
		run = startLogin,
	},
	{
		name = "pob_login_status",
		description = "Whether the trade tools are logged in, when the token expires, and how the last login ended.",
		inputSchema = inputSchema({ }),
		run = getLoginStatus,
	},
	{
		name = "trade_search",
		description = "Run one search on the PoE2 trade site and return price, seller, age of the listing and item text. Needs a login. Follows the site's rate limits, so it can take up to a minute.",
		inputSchema = inputSchema({
			query = { type = "object", description = 'Trade2 search body: {"query": {...}, "sort": {"price": "asc"}}' },
			league = { type = "string", description = "League name as on the trade site. Default: the league of the loaded build" },
			limit = { type = "integer", minimum = 1, maximum = 100, description = "Number of items to fetch. Default: 10" },
		}, { "query" }),
		run = searchItems,
	},
	{
		name = "trade_upgrades",
		description = "Search the trade site for items that improve the loaded build in one slot, test each one in the build, and sort them by gain. Items are tested with full quality and with the runes and anoint of the equipped item. Needs a login.",
		inputSchema = inputSchema({
			slot = { type = "string", description = "Slot name, such as Body Armour, Ring 1 or Weapon 1" },
			max_price = { type = "number", description = "Highest price" },
			currency = { type = "string", description = "Currency id of max_price, such as exalted, chaos or divine. Default: any currency, compared by its value in Exalted Orbs" },
			weights = { type = "object", description = 'Weight of each stat in the gain. Default: {"FullDPS": 1, "TotalEHP": 0.5}' },
			league = { type = "string", description = "League name as on the trade site. Default: the league of the loaded build" },
			limit = { type = "integer", minimum = 1, maximum = 100, description = "Number of items to fetch and test. Default: 20" },
		}, { "slot" }),
		run = searchUpgrades,
	},
}

local toolsByName = { }
local toolList = jsonArray({ })
for index, tool in ipairs(tools) do
	toolsByName[tool.name] = tool
	toolList[index] = { name = tool.name, description = tool.description, inputSchema = tool.inputSchema }
end

local function callTool(tool, arguments)
	launch.promptMsg = nil
	wipeTable(main.popups)
	local isOk, result = pcall(tool.run, arguments)
	local text = isOk and dkjson.encode(result) or tostring(result)
	if not isOk then
		print(tool.name .. ": " .. text)
	end
	return { content = { { type = "text", text = text } }, isError = not isOk }
end

local methods = {
	["initialize"] = function(params)
		local requestedVersion = params.protocolVersion
		return {
			protocolVersion = protocolVersions[requestedVersion] and requestedVersion or latestProtocolVersion,
			capabilities = { tools = jsonObject({ }) },
			serverInfo = { name = "pob-mcp", version = launch.versionNumber },
		}
	end,
	["ping"] = function()
		return jsonObject({ })
	end,
	["tools/list"] = function()
		return { tools = toolList }
	end,
	["tools/call"] = function(params)
		local tool = toolsByName[params.name]
		if not tool then
			return nil, { code = -32602, message = "Unknown tool: " .. tostring(params.name) }
		end
		return callTool(tool, type(params.arguments) == "table" and params.arguments or { })
	end,
}

local function reply(id, result, err)
	io.stdout:write(dkjson.encode({ jsonrpc = "2.0", id = id or dkjson.null, result = result, error = err }), "\n")
	io.stdout:flush()
end

local function handleLine(line)
	local request = dkjson.decode(line)
	if request == nil then
		reply(nil, nil, { code = -32700, message = "Parse error" })
	elseif type(request) ~= "table" or type(request.method) ~= "string" then
		reply(nil, nil, { code = -32600, message = "Invalid request" })
	elseif request.id ~= nil then
		local method = methods[request.method]
		if method then
			reply(request.id, method(type(request.params) == "table" and request.params or { }))
		else
			reply(request.id, nil, { code = -32601, message = "Method not found: " .. request.method })
		end
	end
end

openUserPath()
for line in io.stdin:lines() do
	if line:find("%S") then
		handleLine(line)
	end
	runSubScripts()
	while login.isPending and not hasInput() do
		runSubScripts()
	end
end
