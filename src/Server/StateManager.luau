--!strict

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Shared = ReplicatedStorage:WaitForChild("ForgeCore"):WaitForChild("Shared")

local Config = require(Shared.Config)
local EventBusModule = require(Shared.EventBus)
local LoggerModule = require(Shared.Logger)
local Result = require(Shared.Result)
local Types = require(Shared.Types)
local Validator = require(Shared.Validator)
local DataStoreAdapterModule = require(script.Parent.DataStoreAdapter)

local VALID_ROLES = { "player", "tester", "moderator", "admin", "owner" }

local PATCH_SCHEMA: Types.SchemaRule = {
    type = "table",
    allowUnknown = false,
    maxKeys = 8,
    maxDepth = 3,
    fields = {
        coins = {
            type = "number",
            optional = true,
            integer = true,
            min = 0,
            max = Config.LIMITS.maxCoins,
        },
        level = {
            type = "number",
            optional = true,
            integer = true,
            min = 1,
            max = Config.LIMITS.maxLevel,
        },
        xp = {
            type = "number",
            optional = true,
            integer = true,
            min = 0,
            max = Config.LIMITS.maxXp,
        },
        role = {
            type = "string",
            optional = true,
            enum = VALID_ROLES,
        },
        flags = {
            type = "table",
            optional = true,
            maxKeys = Config.LIMITS.maxFlags,
            maxDepth = 2,
            predicate = function(tbl: any): (boolean, string?)
                for k, v in pairs(tbl) do
                    if not Validator.isSafeKey(k, 48) then
                        return false, "flag key contains invalid characters: " .. tostring(k)
                    end
                    if type(v) ~= "boolean" then
                        return false, "flag value must be boolean for key: " .. k
                    end
                end
                return true, nil
            end,
        },
    },
}

local NUMERIC_FIELDS: { [string]: { min: number, max: number } } = {
    coins = { min = 0, max = Config.LIMITS.maxCoins },
    level = { min = 1, max = Config.LIMITS.maxLevel },
    xp = { min = 0, max = Config.LIMITS.maxXp },
}

export type StateManagerOptions = {
    adapter: DataStoreAdapterModule.DataStoreAdapter,
    bus: EventBusModule.EventBus?,
    logger: LoggerModule.Logger?,
    clock: (() -> number)?,
}

export type SaveAllSummary = {
    attempted: number,
    succeeded: number,
    failed: number,
}

export type StateManager = {
    loadPlayer: (self: StateManager, userId: number) -> Types.Result<Types.StateSnapshot, string>,
    unloadPlayer: (
        self: StateManager,
        userId: number,
        flush: boolean?
    ) -> Types.Result<boolean, string>,
    savePlayer: (
        self: StateManager,
        userId: number,
        releaseLock: boolean?
    ) -> Types.Result<boolean, string>,
    saveAll: (self: StateManager, releaseLock: boolean?) -> SaveAllSummary,
    hasPlayer: (self: StateManager, userId: number) -> boolean,
    getSnapshot: (self: StateManager, userId: number) -> Types.StateSnapshot?,
    applyPatch: (
        self: StateManager,
        userId: number,
        patch: Types.StatePatch,
        source: string?
    ) -> Types.Result<Types.StateSnapshot, string>,
    increment: (
        self: StateManager,
        userId: number,
        field: string,
        delta: number,
        source: string?
    ) -> Types.Result<Types.StateSnapshot, string>,
    resetPlayer: (
        self: StateManager,
        userId: number,
        source: string?
    ) -> Types.Result<Types.StateSnapshot, string>,
    getLoadedUserIds: (self: StateManager) -> { number },
    getStats: (
        self: StateManager
    ) -> {
        activePlayers: number,
        dirtyPlayers: number,
        patchesApplied: number,
        patchesRejected: number,
    },
}

local StateManager = {}
StateManager.__index = StateManager

local function clonePlayerData(data: Types.PlayerData): Types.PlayerData
    return {
        schemaVersion = data.schemaVersion,
        coins = data.coins,
        level = data.level,
        xp = data.xp,
        role = data.role,
        flags = table.clone(data.flags),
        updatedAt = data.updatedAt,
    }
end

local function makeSnapshot(entry: any): Types.StateSnapshot
    return {
        userId = entry.userId,
        data = clonePlayerData(entry.data),
        dirty = entry.dirty,
        revision = entry.revision,
        loadedAt = entry.loadedAt,
        lastSavedAt = entry.lastSavedAt,
    }
end

function StateManager.new(options: StateManagerOptions): StateManager
    assert(options.adapter ~= nil, "StateManager requires a DataStoreAdapter")
    local self = setmetatable({
        _adapter = options.adapter,
        _bus = options.bus,
        _logger = options.logger,
        _clock = options.clock or os.time,
        _sessions = {} :: { [number]: any },
        _patchesApplied = 0,
        _patchesRejected = 0,
    }, StateManager)
    return (self :: any) :: StateManager
end

function StateManager.loadPlayer(
    self: any,
    userId: number
): Types.Result<Types.StateSnapshot, string>
    if not Validator.isFiniteNumber(userId) or math.floor(userId) ~= userId or userId <= 0 then
        return Result.err("Invalid userId")
    end

    local res = self._adapter:loadPlayer(userId)
    if not res.ok then
        return Result.err(res.error)
    end

    local now = self._clock()
    local entry = {
        userId = userId,
        data = clonePlayerData(res.value.data),
        dirty = res.value.migratedFrom ~= nil or res.value.isNew,
        revision = 1,
        loadedAt = now,
        lastSavedAt = if res.value.isNew then nil else now,
    }
    self._sessions[userId] = entry

    local snapshot = makeSnapshot(entry)
    if self._logger then
        self._logger:info("StateManager", "Loaded player state", {
            userId = userId,
            isNew = res.value.isNew,
            migratedFrom = res.value.migratedFrom,
            attempts = res.value.attempts,
        })
    end
    if self._bus then
        self._bus:emit("state.loaded", {
            userId = userId,
            isNew = res.value.isNew,
            snapshot = snapshot,
        })
    end
    return Result.ok(snapshot)
end

function StateManager.hasPlayer(self: any, userId: number): boolean
    return self._sessions[userId] ~= nil
end

function StateManager.getSnapshot(self: any, userId: number): Types.StateSnapshot?
    local entry = self._sessions[userId]
    if entry == nil then
        return nil
    end
    return makeSnapshot(entry)
end

function StateManager.applyPatch(
    self: any,
    userId: number,
    patch: Types.StatePatch,
    source: string?
): Types.Result<Types.StateSnapshot, string>
    local entry = self._sessions[userId]
    if entry == nil then
        return Result.err(string.format("Player %d is not loaded", userId))
    end

    local valid, err = Validator.validate(patch, PATCH_SCHEMA, "patch")
    if not valid then
        self._patchesRejected += 1
        local reason = err or "invalid patch"
        if self._logger then
            self._logger:warn("StateManager", "Rejected invalid state patch", {
                userId = userId,
                source = source or "unknown",
                error = reason,
            })
        end
        if self._bus then
            self._bus:emit("state.rejected", {
                userId = userId,
                source = source or "unknown",
                reason = reason,
            })
        end
        return Result.err(reason)
    end

    local changes: { [string]: { from: any, to: any } } = {}
    local changed = false
    local p: { [string]: any } = patch :: any
    local current: { [string]: any } = entry.data :: any

    for key, value in pairs(p) do
        if key == "flags" then
            local flagChanges: { [string]: boolean } = {}
            local anyFlagChanged = false
            for flagKey, flagVal in pairs(value) do
                if entry.data.flags[flagKey] ~= flagVal then
                    entry.data.flags[flagKey] = flagVal
                    flagChanges[flagKey] = flagVal
                    anyFlagChanged = true
                end
            end
            if anyFlagChanged then
                changes.flags = { from = nil, to = flagChanges }
                changed = true
            end
        elseif current[key] ~= value then
            changes[key] = { from = current[key], to = value }
            current[key] = value
            changed = true
        end
    end

    if changed then
        entry.dirty = true
        entry.revision += 1
        entry.data.updatedAt = self._clock()
        self._patchesApplied += 1

        local snapshot = makeSnapshot(entry)
        if self._bus then
            self._bus:emit("state.changed", {
                userId = userId,
                source = source or "unknown",
                revision = entry.revision,
                changes = changes,
                snapshot = snapshot,
            })
        end
        return Result.ok(snapshot)
    end

    return Result.ok(makeSnapshot(entry))
end

function StateManager.increment(
    self: any,
    userId: number,
    field: string,
    delta: number,
    source: string?
): Types.Result<Types.StateSnapshot, string>
    local bounds = NUMERIC_FIELDS[field]
    if bounds == nil then
        return Result.err("Field is not incrementable: " .. tostring(field))
    end
    if not Validator.isFiniteNumber(delta) or math.floor(delta) ~= delta then
        return Result.err("Delta must be a finite integer")
    end

    local entry = self._sessions[userId]
    if entry == nil then
        return Result.err(string.format("Player %d is not loaded", userId))
    end

    local currentVal = (entry.data :: any)[field] :: number
    local nextVal = math.clamp(currentVal + delta, bounds.min, bounds.max)
    local patch: { [string]: any } = {}
    patch[field] = nextVal
    return self:applyPatch(userId, patch, source or "increment")
end

function StateManager.resetPlayer(
    self: any,
    userId: number,
    source: string?
): Types.Result<Types.StateSnapshot, string>
    local entry = self._sessions[userId]
    if entry == nil then
        return Result.err(string.format("Player %d is not loaded", userId))
    end

    local defaults = Config.DEFAULT_PLAYER_DATA
    -- Preserve role when resetting gameplay progress.
    local resetPatch: Types.StatePatch = {
        coins = defaults.coins,
        level = defaults.level,
        xp = defaults.xp,
        flags = table.clone(defaults.flags),
    }
    return self:applyPatch(userId, resetPatch, source or "reset")
end

function StateManager.savePlayer(
    self: any,
    userId: number,
    releaseLock: boolean?
): Types.Result<boolean, string>
    local entry = self._sessions[userId]
    if entry == nil then
        return Result.err(string.format("Player %d is not loaded", userId))
    end

    local res = self._adapter:savePlayer(userId, entry.data, releaseLock)
    if not res.ok then
        return Result.err(res.error)
    end

    entry.dirty = false
    entry.lastSavedAt = res.value.savedAt
    if self._bus then
        self._bus:emit("state.saved", {
            userId = userId,
            savedAt = res.value.savedAt,
            attempts = res.value.attempts,
            released = releaseLock == true,
        })
    end
    return Result.ok(true)
end

function StateManager.saveAll(self: any, releaseLock: boolean?): SaveAllSummary
    local summary: SaveAllSummary = {
        attempted = 0,
        succeeded = 0,
        failed = 0,
    }
    for userId, entry in pairs(self._sessions) do
        if entry.dirty or releaseLock then
            summary.attempted += 1
            local res = self:savePlayer(userId, releaseLock)
            if res.ok then
                summary.succeeded += 1
            else
                summary.failed += 1
            end
        end
    end
    if self._logger and summary.attempted > 0 then
        self._logger:info("StateManager", "Completed batch save", summary)
    end
    return summary
end

function StateManager.unloadPlayer(
    self: any,
    userId: number,
    flush: boolean?
): Types.Result<boolean, string>
    local entry = self._sessions[userId]
    if entry == nil then
        return Result.ok(true)
    end

    local shouldFlush = if flush == nil then true else flush
    local saveOk = true
    local saveErr: string? = nil

    if shouldFlush then
        local res = self:savePlayer(userId, true)
        if not res.ok then
            saveOk = false
            saveErr = res.error
        end
    end

    self._sessions[userId] = nil
    if self._bus then
        self._bus:emit("state.unloaded", {
            userId = userId,
            flushed = shouldFlush,
            saveOk = saveOk,
        })
    end

    if not saveOk then
        return Result.err(saveErr or "unload flush failed")
    end
    return Result.ok(true)
end

function StateManager.getLoadedUserIds(self: any): { number }
    local ids: { number } = {}
    for userId in pairs(self._sessions) do
        table.insert(ids, userId)
    end
    table.sort(ids)
    return ids
end

function StateManager.getStats(self: any)
    local active = 0
    local dirty = 0
    for _, entry in pairs(self._sessions) do
        active += 1
        if entry.dirty then
            dirty += 1
        end
    end
    return {
        activePlayers = active,
        dirtyPlayers = dirty,
        patchesApplied = self._patchesApplied,
        patchesRejected = self._patchesRejected,
    }
end

return StateManager
