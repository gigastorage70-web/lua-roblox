--!strict

local DataStoreService = game:GetService("DataStoreService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("ForgeCore"):WaitForChild("Shared")
local Config = require(Shared.Config)
local EventBus = require(Shared.EventBus)
local Janitor = require(Shared.Janitor)
local Logger = require(Shared.Logger)
local RateLimiter = require(Shared.RateLimiter)
local Types = require(Shared.Types)

local CommandRegistry = require(script.Parent.CommandRegistry)
local DataStoreAdapter = require(script.Parent.DataStoreAdapter)
local RemoteRouter = require(script.Parent.RemoteRouter)
local StateManager = require(script.Parent.StateManager)

export type BootstrapOptions = {
    store: DataStoreAdapter.StoreLike?,
    adminUserIds: { [number]: string }?,
    autosaveIntervalSec: number?,
    echoLogs: boolean?,
    clock: (() -> number)?,
    wallClock: (() -> number)?,
    sleep: ((seconds: number) -> ())?,
    random: (() -> number)?,
    jobId: string?,
    bindLifecycle: boolean?,
    enableAutosaveLoop: boolean?,
}

export type App = {
    logger: Logger.Logger,
    bus: EventBus.EventBus,
    adapter: DataStoreAdapter.DataStoreAdapter,
    state: StateManager.StateManager,
    commands: CommandRegistry.CommandRegistry,
    router: RemoteRouter.RemoteRouter,
    rateLimiter: RateLimiter.RateLimiter,
    janitor: Janitor.Janitor,
    start: (self: App) -> (),
    shutdown: (self: App) -> (),
    handlePlayerAdded: (self: App, player: any) -> Types.Result<Types.StateSnapshot, string>,
    handlePlayerRemoving: (self: App, player: any) -> Types.Result<boolean, string>,
    resolveRole: (self: App, player: any) -> string,
}

local Bootstrap = {}

local function ensureRemotes(): (Folder, RemoteFunction, RemoteEvent)
    local folder = ReplicatedStorage:FindFirstChild(Config.REMOTE.folderName)
    if folder == nil then
        folder = Instance.new("Folder")
        folder.Name = Config.REMOTE.folderName
        folder.Parent = ReplicatedStorage
    end

    local dispatchFn = folder:FindFirstChild(Config.REMOTE.dispatchFunctionName)
    if dispatchFn == nil then
        dispatchFn = Instance.new("RemoteFunction")
        dispatchFn.Name = Config.REMOTE.dispatchFunctionName
        dispatchFn.Parent = folder
    end

    local serverEvt = folder:FindFirstChild(Config.REMOTE.eventName)
    if serverEvt == nil then
        serverEvt = Instance.new("RemoteEvent")
        serverEvt.Name = Config.REMOTE.eventName
        serverEvt.Parent = folder
    end

    return folder :: Folder, dispatchFn :: RemoteFunction, serverEvt :: RemoteEvent
end

function Bootstrap.create(options: BootstrapOptions?): App
    local opts = options or {}
    local clock = opts.clock or os.clock
    local wallClock = opts.wallClock or os.time
    local adminMap = opts.adminUserIds or Config.ADMIN_USER_IDS
    local started = false
    local running = false

    local janitor = Janitor.new()
    local logger = Logger.new({
        maxEntries = Config.LIMITS.logBufferSize,
        clock = clock,
        echo = opts.echoLogs,
    })
    local bus = EventBus.new(logger)
    local rateLimiter = RateLimiter.new({
        capacity = Config.REMOTE.defaultRateCapacity,
        refillPerSec = Config.REMOTE.defaultRateRefillPerSec,
        clock = clock,
    })
    local commandLimiter = RateLimiter.new({
        capacity = Config.REMOTE.commandRateCapacity,
        refillPerSec = Config.REMOTE.commandRateRefillPerSec,
        clock = clock,
    })

    local store = opts.store or DataStoreService:GetDataStore(Config.DATASTORE.storeName)
    local adapter = DataStoreAdapter.new({
        store = store,
        logger = logger,
        bus = bus,
        jobId = opts.jobId,
        clock = wallClock,
        sleep = opts.sleep,
        random = opts.random,
    })

    local state = StateManager.new({
        adapter = adapter,
        bus = bus,
        logger = logger,
        clock = wallClock,
    })

    local commands = CommandRegistry.new({
        logger = logger,
        bus = bus,
        clock = clock,
    })
    commands:registerBuiltins({
        stateManager = state,
        bus = bus,
        logger = logger,
        rateLimiter = rateLimiter,
        dataStoreAdapter = adapter,
    })

    local function resolveRole(player: any): string
        local override = adminMap[player.UserId]
        if override ~= nil and Config.ROLES[override] ~= nil then
            return override
        end
        local snap = state:getSnapshot(player.UserId)
        if snap and Config.ROLES[snap.data.role] ~= nil then
            return snap.data.role
        end
        return "player"
    end

    local router = RemoteRouter.new({
        logger = logger,
        bus = bus,
        defaultLimiter = rateLimiter,
        resolveRole = resolveRole,
    })

    router:register("diag.ping", {
        schema = {
            type = "table",
            optional = true,
            allowUnknown = false,
            maxKeys = 1,
            fields = {
                nonce = { type = "string", optional = true, maxLen = 32 },
            },
        },
        handler = function(_player, payload)
            return true,
                {
                    framework = Config.FRAMEWORK_NAME,
                    version = Config.FRAMEWORK_VERSION,
                    serverTime = wallClock(),
                    nonce = if type(payload) == "table" then payload.nonce else nil,
                }
        end,
    })

    router:register("state.read", {
        handler = function(player)
            local snap = state:getSnapshot(player.UserId)
            if not snap then
                return false, "Player state not loaded"
            end
            return true, snap
        end,
    })

    router:register("state.claim_bonus", {
        schema = {
            type = "table",
            allowUnknown = false,
            maxKeys = 1,
            fields = {
                bonusKey = {
                    type = "string",
                    minLen = 1,
                    maxLen = 32,
                    enum = { "daily_checkin", "onboarding" },
                },
            },
        },
        handler = function(player, payload, traceId)
            local snap = state:getSnapshot(player.UserId)
            if not snap then
                return false, "Player state not loaded"
            end
            local flagKey = "bonus_" .. payload.bonusKey
            if snap.data.flags[flagKey] then
                return false, "Bonus already claimed"
            end
            local reward = if payload.bonusKey == "daily_checkin" then 50 else 100
            local res = state:applyPatch(player.UserId, {
                coins = snap.data.coins + reward,
                flags = { [flagKey] = true },
            }, "remote:" .. traceId)
            if not res.ok then
                return false, res.error
            end
            return true,
                {
                    bonusKey = payload.bonusKey,
                    reward = reward,
                    coins = res.value.data.coins,
                }
        end,
    })

    router:register("admin.command", {
        limiter = commandLimiter,
        schema = {
            type = "table",
            allowUnknown = false,
            maxKeys = 1,
            fields = {
                input = {
                    type = "string",
                    minLen = 1,
                    maxLen = Config.LIMITS.maxStringLen,
                },
            },
        },
        handler = function(player, payload, traceId)
            local role = resolveRole(player)
            local cmdResult = commands:execute(payload.input, {
                userId = player.UserId,
                name = player.Name,
                role = role,
            }, traceId)
            if not cmdResult.ok then
                return false, cmdResult.error or "Command failed"
            end
            return true, cmdResult
        end,
    })

    local app: App = {
        logger = logger,
        bus = bus,
        adapter = adapter,
        state = state,
        commands = commands,
        router = router,
        rateLimiter = rateLimiter,
        janitor = janitor,
        resolveRole = function(_self: App, player: any)
            return resolveRole(player)
        end,
        handlePlayerAdded = function(_self: App, player: any)
            local res = state:loadPlayer(player.UserId)
            if not res.ok then
                logger:error("Bootstrap", "Player state failed to load", {
                    userId = player.UserId,
                    name = player.Name,
                    error = res.error,
                })
            end
            return res
        end,
        handlePlayerRemoving = function(_self: App, player: any)
            rateLimiter:reset(tostring(player.UserId))
            return state:unloadPlayer(player.UserId, true)
        end,
        start = function(self: App)
            if started then
                return
            end
            started = true
            running = true

            local bindLifecycle = if opts.bindLifecycle == nil then true else opts.bindLifecycle
            local enableAutosave = if opts.enableAutosaveLoop == nil
                then bindLifecycle
                else opts.enableAutosaveLoop

            if bindLifecycle then
                local _, dispatchFn, serverEvt = ensureRemotes()
                dispatchFn.OnServerInvoke = function(player: any, envelope: any)
                    return router:dispatch(player, envelope)
                end
                janitor:add(function()
                    dispatchFn.OnServerInvoke = nil
                end, "dispatch_unbind")

                janitor:add(
                    bus:subscribe("state.changed", function(evt)
                        if evt and evt.userId then
                            local target = Players:GetPlayerByUserId(evt.userId)
                            if target then
                                serverEvt:FireClient(target, {
                                    topic = "state.changed",
                                    revision = evt.revision,
                                    changes = evt.changes,
                                })
                            end
                        end
                    end),
                    "state_push_sub"
                )

                janitor:add(
                    Players.PlayerAdded:Connect(function(player)
                        self:handlePlayerAdded(player)
                    end),
                    "player_added"
                )
                janitor:add(
                    Players.PlayerRemoving:Connect(function(player)
                        self:handlePlayerRemoving(player)
                    end),
                    "player_removing"
                )

                for _, existingPlayer in ipairs(Players:GetPlayers()) do
                    self:handlePlayerAdded(existingPlayer)
                end

                if game and game.BindToClose then
                    game:BindToClose(function()
                        self:shutdown()
                    end)
                end
            end

            if enableAutosave and task and task.spawn and task.wait then
                local interval = opts.autosaveIntervalSec or Config.DATASTORE.autosaveIntervalSec
                janitor:add(function()
                    running = false
                end, "autosave_stop")

                task.spawn(function()
                    while running do
                        task.wait(interval)
                        if running then
                            state:saveAll(false)
                            rateLimiter:prune(300)
                        end
                    end
                end)
            end

            logger:info("Bootstrap", "ForgeCore server started", {
                version = Config.FRAMEWORK_VERSION,
            })
            bus:emit("framework.started", {
                version = Config.FRAMEWORK_VERSION,
            })
        end,
        shutdown = function(_self: App)
            if not running and not started then
                return
            end
            running = false
            started = false
            local summary = state:saveAll(true)
            janitor:cleanup()
            logger:info("Bootstrap", "ForgeCore server stopped", summary)
            bus:emit("framework.stopped", summary)
        end,
    }

    return app
end

return Bootstrap
