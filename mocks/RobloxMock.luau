--!strict
-- High-fidelity mock Roblox DataModel & runtime harness for running unmodified src/ modules in Lune.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local serde = require("@lune/serde")

local RobloxMock = {}

local function deepCopy(val: any, seen: { [any]: any }?): any
    if type(val) ~= "table" then
        return val
    end
    local cache = seen or {}
    if cache[val] then
        return cache[val]
    end
    local copy: { [any]: any } = {}
    cache[val] = copy
    for k, v in pairs(val) do
        copy[deepCopy(k, cache)] = deepCopy(v, cache)
    end
    return copy
end

local function createMiniSignal()
    local listeners: { { fn: (...any) -> (), active: boolean } } = {}
    local sig = {}
    function sig:Connect(fn: (...any) -> ())
        local entry = { fn = fn, active = true }
        table.insert(listeners, entry)
        local conn = { Connected = true }
        function conn:Disconnect()
            entry.active = false
            self.Connected = false
        end
        return conn
    end
    function sig:Fire(...)
        for _, entry in ipairs(table.clone(listeners)) do
            if entry.active then
                entry.fn(...)
            end
        end
    end
    return sig
end

local function newNode(className: string, name: string, parent: any?): any
    local children: { [string]: any } = {}
    local childList: { any } = {}
    local node: any = {}
    local rawFields: { [string]: any } = {
        ClassName = className,
        Name = name,
        Parent = nil,
        _isMockInstance = true,
        _children = children,
        _childList = childList,
        _filePath = nil,
    }

    local methods: { [string]: any } = {}
    function methods:FindFirstChild(childName: string)
        return children[childName]
    end
    function methods:WaitForChild(childName: string)
        local found = children[childName]
        if not found then
            error(
                string.format(
                    "Mock WaitForChild failed: %s.%s not found",
                    rawFields.Name,
                    childName
                )
            )
        end
        return found
    end
    function methods:GetChildren()
        return table.clone(childList)
    end
    function methods:Destroy()
        if rawFields.Parent then
            local p = rawFields.Parent
            if p._children[rawFields.Name] == node then
                p._children[rawFields.Name] = nil
            end
            for i, c in ipairs(p._childList) do
                if c == node then
                    table.remove(p._childList, i)
                    break
                end
            end
            rawFields.Parent = nil
        end
    end

    if className == "RemoteEvent" then
        rawFields.OnClientEvent = createMiniSignal()
        rawFields.OnServerEvent = createMiniSignal()
        function methods:FireClient(_player: any, packet: any)
            rawFields.OnClientEvent:Fire(packet)
        end
        function methods:FireAllClients(packet: any)
            rawFields.OnClientEvent:Fire(packet)
        end
        function methods:FireServer(packet: any)
            rawFields.OnServerEvent:Fire(packet)
        end
    elseif className == "RemoteFunction" then
        rawFields.OnServerInvoke = nil
        function methods:InvokeServer(playerOrPayload: any, maybePayload: any)
            local cb = rawFields.OnServerInvoke
            if not cb then
                error("RemoteFunction.OnServerInvoke is not bound")
            end
            if maybePayload ~= nil then
                return cb(playerOrPayload, maybePayload)
            end
            return cb({ UserId = 0, Name = "MockClient" }, playerOrPayload)
        end
    end

    local mt = {
        __index = function(_t: any, key: any)
            if rawFields[key] ~= nil then
                return rawFields[key]
            end
            if methods[key] ~= nil then
                return methods[key]
            end
            return children[key]
        end,
        __newindex = function(_t: any, key: any, value: any)
            if key == "Parent" then
                if rawFields.Parent then
                    local old = rawFields.Parent
                    if old._children[rawFields.Name] == node then
                        old._children[rawFields.Name] = nil
                    end
                    for i, c in ipairs(old._childList) do
                        if c == node then
                            table.remove(old._childList, i)
                            break
                        end
                    end
                end
                rawFields.Parent = value
                if value then
                    value._children[rawFields.Name] = node
                    table.insert(value._childList, node)
                end
            elseif key == "Name" then
                if rawFields.Parent and rawFields.Parent._children[rawFields.Name] == node then
                    rawFields.Parent._children[rawFields.Name] = nil
                end
                rawFields.Name = value
                if rawFields.Parent then
                    rawFields.Parent._children[value] = node
                end
            else
                rawFields[key] = value
            end
        end,
    }

    setmetatable(node, mt)
    if parent then
        node.Parent = parent
    end
    return node
end

function RobloxMock.createDataStore()
    local data: { [string]: any } = {}
    local failureQueue: { [string]: { string } } = {}
    local callCount = 0

    local store: any = {}

    function store:UpdateAsync(key: string, transform: (oldValue: any) -> any)
        callCount += 1
        local queue = failureQueue[key]
        if queue and #queue > 0 then
            local errMsg = table.remove(queue, 1) :: string
            error(errMsg)
        end
        local current = deepCopy(data[key])
        local updated = transform(current)
        if updated ~= nil then
            data[key] = deepCopy(updated)
            return deepCopy(updated)
        end
        return deepCopy(data[key])
    end

    function store:GetAsync(key: string)
        callCount += 1
        return deepCopy(data[key])
    end

    -- Test helper API (not called by production src/ code)
    function store:seed(key: string, value: any)
        data[key] = deepCopy(value)
    end
    function store:getRaw(key: string)
        return deepCopy(data[key])
    end
    function store:injectFailures(key: string, count: number, message: string?)
        failureQueue[key] = failureQueue[key] or {}
        for _ = 1, count do
            table.insert(failureQueue[key], message or "502: Simulated DataStore outage")
        end
    end
    function store:getCallCount(): number
        return callCount
    end

    return store
end

function RobloxMock.createEnvironment(projectRoot: string?)
    local root = projectRoot or "."
    local simClock = 1000.0
    local simWallClock = 1735000000
    local slept: { number } = {}
    local bindToCloseCallbacks: { () -> () } = {}

    local defaultStore = RobloxMock.createDataStore()
    local stores: { [string]: any } = {}
    local activePlayers: { any } = {}
    local playerAdded = createMiniSignal()
    local playerRemoving = createMiniSignal()

    local replicatedStorage = newNode("ReplicatedStorage", "ReplicatedStorage")
    local forgeCoreFolder = newNode("Folder", "ForgeCore", replicatedStorage)
    local sharedFolder = newNode("Folder", "Shared", forgeCoreFolder)

    local serverScriptService = newNode("ServerScriptService", "ServerScriptService")
    local serverFolder = newNode("Folder", "ForgeCoreServer", serverScriptService)

    local starterPlayer = newNode("StarterPlayer", "StarterPlayer")
    local starterPlayerScripts =
        newNode("StarterPlayerScripts", "StarterPlayerScripts", starterPlayer)
    local clientFolder = newNode("Folder", "ForgeCoreClient", starterPlayerScripts)

    local function mountDirectory(dirPath: string, parentNode: any)
        for _, entry in ipairs(fs.readDir(dirPath)) do
            local fullPath = dirPath .. "/" .. entry
            if fs.isFile(fullPath) and string.sub(entry, -5) == ".luau" then
                if
                    string.match(entry, "%.server%.luau$") or string.match(entry, "%.client%.luau$")
                then
                    continue
                end
                local modName = string.sub(entry, 1, -6)
                local modNode = newNode("ModuleScript", modName, parentNode)
                modNode._filePath = fullPath
            end
        end
    end

    mountDirectory(root .. "/src/Shared", sharedFolder)
    mountDirectory(root .. "/src/Server", serverFolder)
    mountDirectory(root .. "/src/Client", clientFolder)

    local services: { [string]: any } = {
        ReplicatedStorage = replicatedStorage,
        ServerScriptService = serverScriptService,
        StarterPlayer = starterPlayer,
        DataStoreService = {
            GetDataStore = function(_self: any, name: string)
                if not stores[name] then
                    stores[name] = if name == "ForgeCore_PlayerState_v1"
                        then defaultStore
                        else RobloxMock.createDataStore()
                end
                return stores[name]
            end,
        },
        Players = {
            PlayerAdded = playerAdded,
            PlayerRemoving = playerRemoving,
            GetPlayers = function(_self: any)
                return table.clone(activePlayers)
            end,
            GetPlayerByUserId = function(_self: any, userId: number)
                for _, p in ipairs(activePlayers) do
                    if p.UserId == userId then
                        return p
                    end
                end
                return nil
            end,
        },
        HttpService = {
            JSONEncode = function(_self: any, value: any)
                return serde.encode("json", value)
            end,
            JSONDecode = function(_self: any, raw: string)
                return serde.decode("json", raw)
            end,
        },
    }

    local mockGame: any = {
        JobId = "mock-job-01",
        GetService = function(_self: any, serviceName: string)
            local svc = services[serviceName]
            if not svc then
                error("Mock service not available: " .. tostring(serviceName))
            end
            return svc
        end,
        BindToClose = function(_self: any, cb: () -> ())
            table.insert(bindToCloseCallbacks, cb)
        end,
    }

    local mockInstance = {
        new = function(className: string, parent: any?)
            return newNode(className, className, parent)
        end,
    }

    local mockTask = {
        wait = function(seconds: number?)
            local dt = seconds or 0
            table.insert(slept, dt)
            simClock += dt
            return dt
        end,
        spawn = function(fn: (...any) -> (), ...)
            -- Deterministic inline execution in mock mode
            return fn(...)
        end,
    }

    local moduleCache: { [any]: any } = {}
    local loadModule: (node: any) -> any

    local function makeEnv(scriptNode: any)
        local env: { [string]: any } = {
            game = mockGame,
            script = scriptNode,
            Instance = mockInstance,
            task = mockTask,
            warn = function(...)
                local parts = {}
                for i = 1, select("#", ...) do
                    table.insert(parts, tostring(select(i, ...)))
                end
                -- Keep tests quiet unless explicitly inspected via logger
                _ = parts
            end,
            print = print,
            assert = assert,
            error = error,
            ipairs = ipairs,
            pairs = pairs,
            next = next,
            pcall = pcall,
            xpcall = xpcall,
            select = select,
            setmetatable = setmetatable,
            getmetatable = getmetatable,
            tonumber = tonumber,
            tostring = tostring,
            type = type,
            typeof = function(v: any)
                if type(v) == "table" and v._isMockInstance then
                    return "Instance"
                end
                return type(v)
            end,
            math = math,
            string = string,
            table = table,
            os = {
                clock = function()
                    return simClock
                end,
                time = function()
                    return simWallClock
                end,
            },
            require = function(target: any)
                if type(target) == "table" and target._filePath then
                    return loadModule(target)
                end
                error("Mock require expected ModuleScript node, got: " .. tostring(target))
            end,
        }
        return env
    end

    loadModule = function(node: any)
        if moduleCache[node] ~= nil then
            return moduleCache[node]
        end
        local source = fs.readFile(node._filePath)
        local chunk = luau.load(source, {
            debugName = node._filePath,
            environment = makeEnv(node),
        })
        local result = chunk()
        moduleCache[node] = result
        return result
    end

    local function requireByPath(serviceName: string, ...: string)
        local node = services[serviceName]
        for i = 1, select("#", ...) do
            node = node:WaitForChild(select(i, ...))
        end
        return loadModule(node)
    end

    return {
        game = mockGame,
        store = defaultStore,
        services = services,
        slept = slept,
        clock = function()
            return simClock
        end,
        wallClock = function()
            return simWallClock
        end,
        advance = function(seconds: number)
            simClock += seconds
            simWallClock += math.floor(seconds)
        end,
        requireShared = function(name: string)
            return requireByPath("ReplicatedStorage", "ForgeCore", "Shared", name)
        end,
        requireServer = function(name: string)
            return requireByPath("ServerScriptService", "ForgeCoreServer", name)
        end,
        requireClient = function(name: string)
            return requireByPath("StarterPlayer", "StarterPlayerScripts", "ForgeCoreClient", name)
        end,
        simulateJoin = function(userId: number, name: string)
            local p = { UserId = userId, Name = name }
            table.insert(activePlayers, p)
            playerAdded:Fire(p)
            return p
        end,
        simulateLeave = function(userId: number)
            for i, p in ipairs(activePlayers) do
                if p.UserId == userId then
                    table.remove(activePlayers, i)
                    playerRemoving:Fire(p)
                    return p
                end
            end
            return nil
        end,
        triggerClose = function()
            for _, cb in ipairs(bindToCloseCallbacks) do
                cb()
            end
        end,
        jsonEncode = function(value: any): string
            return serde.encode("json", value)
        end,
    }
end

return RobloxMock
