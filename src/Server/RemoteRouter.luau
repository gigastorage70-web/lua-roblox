--!strict

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Shared = ReplicatedStorage:WaitForChild("ForgeCore"):WaitForChild("Shared")

local Config = require(Shared.Config)
local EventBusModule = require(Shared.EventBus)
local LoggerModule = require(Shared.Logger)
local RateLimiterModule = require(Shared.RateLimiter)
local Types = require(Shared.Types)
local Validator = require(Shared.Validator)

export type PlayerLike = {
    UserId: number,
    Name: string,
}

export type RouteDef = {
    schema: Types.SchemaRule?,
    minRank: number?,
    limiter: RateLimiterModule.RateLimiter?,
    handler: (player: PlayerLike, payload: any, traceId: string) -> (boolean, any),
}

export type RemoteRouterOptions = {
    logger: LoggerModule.Logger?,
    bus: EventBusModule.EventBus?,
    defaultLimiter: RateLimiterModule.RateLimiter?,
    resolveRole: ((player: PlayerLike) -> string)?,
}

export type RemoteRouter = {
    register: (self: RemoteRouter, action: string, def: RouteDef) -> (),
    dispatch: (self: RemoteRouter, player: PlayerLike, rawEnvelope: any) -> Types.RemoteResponse,
    getStats: (
        self: RemoteRouter
    ) -> {
        totalCalls: number,
        succeeded: number,
        rejected: number,
        throttled: number,
        errors: number,
        routes: { [string]: { calls: number, rejected: number, errors: number } },
    },
}

local ENVELOPE_SCHEMA: Types.SchemaRule = {
    type = "table",
    allowUnknown = false,
    maxKeys = 4,
    maxDepth = Config.LIMITS.maxRemoteDepth,
    fields = {
        action = {
            type = "string",
            minLen = 1,
            maxLen = 48,
            pattern = "^[%w_%-%.]+$",
        },
        payload = {
            type = "any",
            optional = true,
            maxDepth = Config.LIMITS.maxRemoteDepth,
        },
        traceId = {
            type = "string",
            optional = true,
            minLen = 1,
            maxLen = 48,
            pattern = "^[%w_%-]+$",
        },
    },
}

local RemoteRouter = {}
RemoteRouter.__index = RemoteRouter

function RemoteRouter.new(options: RemoteRouterOptions?): RemoteRouter
    local opts = options or {}
    local self = setmetatable({
        _logger = opts.logger,
        _bus = opts.bus,
        _defaultLimiter = opts.defaultLimiter or RateLimiterModule.new({
            capacity = Config.REMOTE.defaultRateCapacity,
            refillPerSec = Config.REMOTE.defaultRateRefillPerSec,
        }),
        _resolveRole = opts.resolveRole or function(_player: PlayerLike)
            return "player"
        end,
        _routes = {} :: { [string]: RouteDef },
        _traceSeq = 0,
        _stats = {
            totalCalls = 0,
            succeeded = 0,
            rejected = 0,
            throttled = 0,
            errors = 0,
            routes = {} :: { [string]: { calls: number, rejected: number, errors: number } },
        },
    }, RemoteRouter)
    return (self :: any) :: RemoteRouter
end

function RemoteRouter._nextTrace(self: any): string
    self._traceSeq += 1
    return string.format("rpc-%04d", self._traceSeq)
end

function RemoteRouter._routeStats(self: any, action: string)
    local existing = self._stats.routes[action]
    if existing then
        return existing
    end
    local created = { calls = 0, rejected = 0, errors = 0 }
    self._stats.routes[action] = created
    return created
end

function RemoteRouter.register(self: any, action: string, def: RouteDef)
    assert(Validator.isSafeKey(action, 48), "Invalid remote action key: " .. tostring(action))
    assert(type(def.handler) == "function", "Route handler must be a function")
    self._routes[action] = def
end

function RemoteRouter.dispatch(
    self: any,
    player: PlayerLike,
    rawEnvelope: any
): Types.RemoteResponse
    self._stats.totalCalls += 1
    local fallbackTrace = self:_nextTrace()

    local function reject(
        action: string,
        traceId: string,
        reason: string,
        retryAfter: number?
    ): Types.RemoteResponse
        self._stats.rejected += 1
        local rStats = self:_routeStats(action)
        rStats.rejected += 1

        if self._logger then
            self._logger:warn("RemoteRouter", "Rejected remote request", {
                userId = player.UserId,
                action = action,
                reason = reason,
                retryAfter = retryAfter,
            }, traceId)
        end
        if self._bus then
            self._bus:emit("remote.rejected", {
                userId = player.UserId,
                action = action,
                reason = reason,
                traceId = traceId,
            })
        end
        return {
            ok = false,
            action = action,
            traceId = traceId,
            data = nil,
            error = reason,
            retryAfter = retryAfter,
        }
    end

    local envOk, envErr = Validator.validate(rawEnvelope, ENVELOPE_SCHEMA, "envelope")
    if not envOk then
        return reject("invalid", fallbackTrace, envErr or "Invalid remote envelope", nil)
    end

    local env = rawEnvelope :: Types.RemoteEnvelope
    local traceId = env.traceId or fallbackTrace
    local action = env.action
    local route = self._routes[action]
    if route == nil then
        return reject(action, traceId, "Unknown action: " .. action, nil)
    end

    local rStats = self:_routeStats(action)
    rStats.calls += 1

    local limiter = route.limiter or self._defaultLimiter
    local limitKey = tostring(player.UserId) .. ":" .. action
    local allowed, retryAfter = limiter:check(limitKey, 1)
    if not allowed then
        self._stats.throttled += 1
        return reject(action, traceId, "Rate limit exceeded", retryAfter)
    end

    local minRank = route.minRank or 0
    if minRank > 0 then
        local role = self._resolveRole(player)
        local rank = Config.ROLES[role] or 0
        if rank < minRank then
            return reject(action, traceId, "Insufficient permissions", nil)
        end
    end

    if route.schema then
        local payloadOk, payloadErr = Validator.validate(env.payload, route.schema, "payload")
        if not payloadOk then
            return reject(action, traceId, payloadErr or "Invalid payload", nil)
        end
    end

    local callOk, handlerOk, resultOrErr = pcall(route.handler, player, env.payload, traceId)
    if not callOk then
        self._stats.errors += 1
        rStats.errors += 1
        if self._logger then
            self._logger:error("RemoteRouter", "Unhandled error in route handler", {
                userId = player.UserId,
                action = action,
                error = tostring(handlerOk),
            }, traceId)
        end
        return {
            ok = false,
            action = action,
            traceId = traceId,
            data = nil,
            error = "Internal server error",
            retryAfter = nil,
        }
    end

    if not handlerOk then
        return reject(action, traceId, tostring(resultOrErr), nil)
    end

    self._stats.succeeded += 1
    return {
        ok = true,
        action = action,
        traceId = traceId,
        data = resultOrErr,
        error = nil,
        retryAfter = nil,
    }
end

function RemoteRouter.getStats(self: any)
    local copiedRoutes: { [string]: { calls: number, rejected: number, errors: number } } = {}
    for action, stats in pairs(self._stats.routes) do
        copiedRoutes[action] = table.clone(stats)
    end
    return {
        totalCalls = self._stats.totalCalls,
        succeeded = self._stats.succeeded,
        rejected = self._stats.rejected,
        throttled = self._stats.throttled,
        errors = self._stats.errors,
        routes = copiedRoutes,
    }
end

return RemoteRouter
