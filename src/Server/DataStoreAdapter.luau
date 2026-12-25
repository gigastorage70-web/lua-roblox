--!strict

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Shared = ReplicatedStorage:WaitForChild("ForgeCore"):WaitForChild("Shared")

local Config = require(Shared.Config)
local EventBusModule = require(Shared.EventBus)
local LoggerModule = require(Shared.Logger)
local Result = require(Shared.Result)
local Types = require(Shared.Types)

export type StoreLike = {
    UpdateAsync: (self: any, key: string, transform: (oldValue: any) -> any) -> any,
}

export type AdapterOptions = {
    store: StoreLike,
    logger: LoggerModule.Logger?,
    bus: EventBusModule.EventBus?,
    jobId: string?,
    keyPrefix: string?,
    schemaVersion: number?,
    maxRetries: number?,
    baseBackoffSec: number?,
    maxBackoffSec: number?,
    lockTimeoutSec: number?,
    clock: (() -> number)?,
    sleep: ((seconds: number) -> ())?,
    random: (() -> number)?,
}

export type LoadResponse = {
    data: Types.PlayerData,
    migratedFrom: number?,
    isNew: boolean,
    attempts: number,
}

export type SaveResponse = {
    savedAt: number,
    attempts: number,
}

export type DataStoreAdapter = {
    loadPlayer: (self: DataStoreAdapter, userId: number) -> Types.Result<LoadResponse, string>,
    savePlayer: (
        self: DataStoreAdapter,
        userId: number,
        data: Types.PlayerData,
        releaseLock: boolean?
    ) -> Types.Result<SaveResponse, string>,
    releaseLock: (self: DataStoreAdapter, userId: number) -> Types.Result<boolean, string>,
    getStats: (
        self: DataStoreAdapter
    ) -> {
        loads: number,
        saves: number,
        retries: number,
        migrations: number,
        lockConflicts: number,
        failures: number,
    },
}

local DataStoreAdapter = {}
DataStoreAdapter.__index = DataStoreAdapter

local function deepCloneFlags(flags: { [string]: boolean }?): { [string]: boolean }
    local out: { [string]: boolean } = {}
    if type(flags) == "table" then
        for k, v in pairs(flags) do
            if type(k) == "string" and type(v) == "boolean" then
                out[k] = v
            end
        end
    end
    return out
end

local function makeDefaultData(now: number): Types.PlayerData
    local defaults = Config.DEFAULT_PLAYER_DATA
    return {
        schemaVersion = Config.DATASTORE.schemaVersion,
        coins = defaults.coins,
        level = defaults.level,
        xp = defaults.xp,
        role = defaults.role,
        flags = deepCloneFlags(defaults.flags),
        updatedAt = now,
    }
end

local function migrateRecord(
    raw: any,
    targetVersion: number,
    now: number
): (Types.PlayerData, number?)
    if type(raw) ~= "table" then
        return makeDefaultData(now), nil
    end

    local sourceVersion = if type(raw.schemaVersion) == "number" then raw.schemaVersion else 1
    local migratedFrom: number? = if sourceVersion < targetVersion then sourceVersion else nil

    local record: { [string]: any } = table.clone(raw)
    -- v1 -> v2 migration: ensure role, flags map, xp, and bounded numeric values.
    if sourceVersion < 2 then
        if type(record.coins) ~= "number" and type(record.gold) == "number" then
            record.coins = record.gold
        end
        record.gold = nil
        if type(record.role) ~= "string" or Config.ROLES[record.role] == nil then
            record.role = "player"
        end
        if type(record.flags) ~= "table" then
            record.flags = { onboardingComplete = false }
        end
        if type(record.xp) ~= "number" then
            record.xp = 0
        end
        record.schemaVersion = 2
    end

    local defaults = Config.DEFAULT_PLAYER_DATA
    local coins = if type(record.coins) == "number" and record.coins == record.coins
        then math.clamp(math.floor(record.coins), 0, Config.LIMITS.maxCoins)
        else defaults.coins
    local level = if type(record.level) == "number" and record.level == record.level
        then math.clamp(math.floor(record.level), 1, Config.LIMITS.maxLevel)
        else defaults.level
    local xp = if type(record.xp) == "number" and record.xp == record.xp
        then math.clamp(math.floor(record.xp), 0, Config.LIMITS.maxXp)
        else defaults.xp
    local role = if type(record.role) == "string" and Config.ROLES[record.role] ~= nil
        then record.role
        else defaults.role

    local migrated: Types.PlayerData = {
        schemaVersion = targetVersion,
        coins = coins,
        level = level,
        xp = xp,
        role = role,
        flags = deepCloneFlags(record.flags),
        updatedAt = if type(record.updatedAt) == "number" then record.updatedAt else now,
    }

    return migrated, migratedFrom
end

function DataStoreAdapter.new(options: AdapterOptions): DataStoreAdapter
    assert(options.store ~= nil, "DataStoreAdapter requires a store instance")
    local dsCfg = Config.DATASTORE
    local self = setmetatable({
        _store = options.store,
        _logger = options.logger,
        _bus = options.bus,
        _jobId = options.jobId or (if game and game.JobId ~= "" then game.JobId else "local-dev"),
        _keyPrefix = options.keyPrefix or dsCfg.keyPrefix,
        _schemaVersion = options.schemaVersion or dsCfg.schemaVersion,
        _maxRetries = options.maxRetries or dsCfg.maxRetries,
        _baseBackoffSec = options.baseBackoffSec or dsCfg.baseBackoffSec,
        _maxBackoffSec = options.maxBackoffSec or dsCfg.maxBackoffSec,
        _lockTimeoutSec = options.lockTimeoutSec or dsCfg.lockTimeoutSec,
        _clock = options.clock or os.time,
        _sleep = options.sleep or function(sec: number)
            if task and task.wait then
                task.wait(sec)
            end
        end,
        _random = options.random or math.random,
        _stats = {
            loads = 0,
            saves = 0,
            retries = 0,
            migrations = 0,
            lockConflicts = 0,
            failures = 0,
        },
    }, DataStoreAdapter)
    return (self :: any) :: DataStoreAdapter
end

function DataStoreAdapter._keyFor(self: any, userId: number): string
    return self._keyPrefix .. tostring(userId)
end

function DataStoreAdapter._isLockedByOther(self: any, envelope: any, now: number): boolean
    if type(envelope) ~= "table" or type(envelope.sessionLock) ~= "table" then
        return false
    end
    local lock = envelope.sessionLock
    if lock.jobId == nil or lock.jobId == self._jobId then
        return false
    end
    local acquiredAt = if type(lock.timestamp) == "number" then lock.timestamp else 0
    return (now - acquiredAt) < self._lockTimeoutSec
end

function DataStoreAdapter._runWithRetry(
    self: any,
    opName: string,
    key: string,
    fn: () -> any
): (boolean, any, number)
    local attempt = 0
    local lastErr = "unknown error"

    while attempt < self._maxRetries do
        attempt += 1
        local ok, valueOrErr = pcall(fn)
        if ok then
            return true, valueOrErr, attempt
        end

        lastErr = tostring(valueOrErr)
        if attempt < self._maxRetries then
            self._stats.retries += 1
            local exp = math.min(self._maxBackoffSec, self._baseBackoffSec * (2 ^ (attempt - 1)))
            local jitter = exp * 0.25 * self._random()
            local delaySec = exp + jitter

            if self._logger then
                self._logger:warn("DataStoreAdapter", "Transient DataStore error; retrying", {
                    op = opName,
                    key = key,
                    attempt = attempt,
                    delaySec = delaySec,
                    error = lastErr,
                })
            end
            if self._bus then
                self._bus:emit("datastore.retry", {
                    op = opName,
                    key = key,
                    attempt = attempt,
                    delaySec = delaySec,
                    error = lastErr,
                })
            end
            self._sleep(delaySec)
        end
    end

    self._stats.failures += 1
    return false, lastErr, attempt
end

function DataStoreAdapter.loadPlayer(self: any, userId: number): Types.Result<LoadResponse, string>
    local key = self:_keyFor(userId)
    local lockConflict = false
    local isNew = false
    local migratedFrom: number? = nil
    local loadedData: Types.PlayerData? = nil

    local ok, _, attempts = self:_runWithRetry("load", key, function()
        lockConflict = false
        isNew = false
        migratedFrom = nil
        loadedData = nil

        local now = self._clock()
        self._store:UpdateAsync(key, function(existing: any)
            if self:_isLockedByOther(existing, now) then
                lockConflict = true
                return nil
            end

            local rawPayload: any = nil
            if type(existing) == "table" and type(existing.data) == "table" then
                rawPayload = existing.data
            elseif type(existing) == "table" then
                -- Legacy flat record without envelope
                rawPayload = existing
            else
                isNew = true
            end

            local normalized, migrated = migrateRecord(rawPayload, self._schemaVersion, now)
            migratedFrom = migrated
            loadedData = normalized

            return {
                data = normalized,
                sessionLock = {
                    jobId = self._jobId,
                    timestamp = now,
                },
            }
        end)

        if lockConflict then
            error("session_lock_conflict")
        end
        return loadedData
    end)

    if lockConflict then
        self._stats.lockConflicts += 1
        local msg = string.format("Session lock active on another server for user %d", userId)
        if self._logger then
            self._logger:warn("DataStoreAdapter", msg, { userId = userId, key = key })
        end
        return Result.err(msg)
    end

    if not ok or loadedData == nil then
        local errMsg = string.format("Failed to load %s after %d attempts", key, attempts)
        if self._logger then
            self._logger:error("DataStoreAdapter", errMsg, { userId = userId, key = key })
        end
        if self._bus then
            self._bus:emit(
                "datastore.load_failed",
                { userId = userId, key = key, attempts = attempts }
            )
        end
        return Result.err(errMsg)
    end

    self._stats.loads += 1
    if migratedFrom ~= nil then
        self._stats.migrations += 1
        if self._logger then
            self._logger:info("DataStoreAdapter", "Migrated player record schema", {
                userId = userId,
                fromVersion = migratedFrom,
                toVersion = self._schemaVersion,
            })
        end
        if self._bus then
            self._bus:emit("datastore.migrated", {
                userId = userId,
                fromVersion = migratedFrom,
                toVersion = self._schemaVersion,
            })
        end
    end

    return Result.ok({
        data = loadedData :: Types.PlayerData,
        migratedFrom = migratedFrom,
        isNew = isNew,
        attempts = attempts,
    })
end

function DataStoreAdapter.savePlayer(
    self: any,
    userId: number,
    data: Types.PlayerData,
    releaseLock: boolean?
): Types.Result<SaveResponse, string>
    local key = self:_keyFor(userId)
    local shouldRelease = if releaseLock == nil then false else releaseLock
    local savedAt = self._clock()
    local lockConflict = false

    local payloadToWrite: Types.PlayerData = {
        schemaVersion = self._schemaVersion,
        coins = data.coins,
        level = data.level,
        xp = data.xp,
        role = data.role,
        flags = deepCloneFlags(data.flags),
        updatedAt = savedAt,
    }

    local ok, _, attempts = self:_runWithRetry("save", key, function()
        lockConflict = false
        local now = self._clock()
        savedAt = now
        payloadToWrite.updatedAt = now

        self._store:UpdateAsync(key, function(existing: any)
            if self:_isLockedByOther(existing, now) then
                lockConflict = true
                return nil
            end
            return {
                data = payloadToWrite,
                sessionLock = if shouldRelease
                    then nil
                    else {
                        jobId = self._jobId,
                        timestamp = now,
                    },
            }
        end)

        if lockConflict then
            error("session_lock_conflict")
        end
        return true
    end)

    if lockConflict then
        self._stats.lockConflicts += 1
        local msg = string.format("Save aborted due to foreign session lock for user %d", userId)
        if self._logger then
            self._logger:error("DataStoreAdapter", msg, { userId = userId, key = key })
        end
        return Result.err(msg)
    end

    if not ok then
        local errMsg = string.format("Failed to save %s after %d attempts", key, attempts)
        if self._logger then
            self._logger:error("DataStoreAdapter", errMsg, { userId = userId, key = key })
        end
        if self._bus then
            self._bus:emit(
                "datastore.save_failed",
                { userId = userId, key = key, attempts = attempts }
            )
        end
        return Result.err(errMsg)
    end

    self._stats.saves += 1
    return Result.ok({
        savedAt = savedAt,
        attempts = attempts,
    })
end

function DataStoreAdapter.releaseLock(self: any, userId: number): Types.Result<boolean, string>
    local key = self:_keyFor(userId)
    local ok, _, _ = self:_runWithRetry("release_lock", key, function()
        self._store:UpdateAsync(key, function(existing: any)
            if type(existing) ~= "table" then
                return nil
            end
            if
                type(existing.sessionLock) == "table"
                and existing.sessionLock.jobId == self._jobId
            then
                local updated = table.clone(existing)
                updated.sessionLock = nil
                return updated
            end
            return nil
        end)
        return true
    end)

    if not ok then
        return Result.err("Failed to release session lock for " .. key)
    end
    return Result.ok(true)
end

function DataStoreAdapter.getStats(self: any)
    return table.clone(self._stats)
end

return DataStoreAdapter
