--!strict

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Shared = ReplicatedStorage:WaitForChild("ForgeCore"):WaitForChild("Shared")

local Config = require(Shared.Config)
local EventBusModule = require(Shared.EventBus)
local LoggerModule = require(Shared.Logger)
local Types = require(Shared.Types)
local Validator = require(Shared.Validator)

export type CommandRegistryOptions = {
    logger: LoggerModule.Logger?,
    bus: EventBusModule.EventBus?,
    clock: (() -> number)?,
    auditBufferSize: number?,
}

export type CommandRegistry = {
    register: (self: CommandRegistry, def: Types.CommandDef) -> (),
    execute: (
        self: CommandRegistry,
        rawInput: string,
        invoker: { userId: number, name: string, role: string },
        traceId: string?
    ) -> Types.CommandResult,
    listCommands: (
        self: CommandRegistry,
        maxRank: number?
    ) -> { { name: string, description: string, minRank: number, usage: string } },
    getAuditLog: (self: CommandRegistry, limit: number?) -> { Types.AuditEntry },
    registerBuiltins: (
        self: CommandRegistry,
        deps: {
            stateManager: any,
            bus: EventBusModule.EventBus,
            logger: LoggerModule.Logger,
            rateLimiter: any?,
            dataStoreAdapter: any?,
        }
    ) -> (),
}

local CommandRegistry = {}
CommandRegistry.__index = CommandRegistry

local function tokenize(input: string): (boolean, { string }, string?)
    local tokens: { string } = {}
    local i = 1
    local len = #input

    while i <= len do
        local ch = string.sub(input, i, i)
        if string.match(ch, "%s") then
            i += 1
        elseif ch == '"' then
            local startIdx = i + 1
            local buf: { string } = {}
            local j = startIdx
            local closed = false
            while j <= len do
                local c = string.sub(input, j, j)
                if c == "\\" and j < len then
                    table.insert(buf, string.sub(input, j + 1, j + 1))
                    j += 2
                elseif c == '"' then
                    closed = true
                    j += 1
                    break
                else
                    table.insert(buf, c)
                    j += 1
                end
            end
            if not closed then
                return false, {}, "Unclosed quote in command input"
            end
            table.insert(tokens, table.concat(buf))
            i = j
        else
            local j = i
            while j <= len and not string.match(string.sub(input, j, j), "%s") do
                j += 1
            end
            table.insert(tokens, string.sub(input, i, j - 1))
            i = j
        end
    end

    return true, tokens, nil
end

local function parseArgValue(raw: string, argType: string): (boolean, any, string?)
    if argType == "string" then
        return true, Validator.sanitizeText(raw, Config.LIMITS.maxStringLen), nil
    elseif argType == "number" then
        local num = tonumber(raw)
        if not Validator.isFiniteNumber(num) then
            return false, nil, "expected finite number"
        end
        return true, num, nil
    elseif argType == "integer" or argType == "userId" then
        local num = tonumber(raw)
        if not Validator.isFiniteNumber(num) or math.floor(num :: number) ~= num then
            return false, nil, "expected integer"
        end
        if argType == "userId" and (num :: number) <= 0 then
            return false, nil, "userId must be positive"
        end
        return true, num, nil
    elseif argType == "boolean" then
        local lower = string.lower(raw)
        if lower == "true" or lower == "1" or lower == "yes" then
            return true, true, nil
        elseif lower == "false" or lower == "0" or lower == "no" then
            return true, false, nil
        end
        return false, nil, "expected boolean (true/false)"
    end
    return false, nil, "unsupported argument type: " .. argType
end

local function formatUsage(def: Types.CommandDef): string
    local parts = { def.name }
    for _, arg in ipairs(def.args) do
        local label = arg.name .. ":" .. arg.type
        if arg.required == false then
            table.insert(parts, "[" .. label .. "]")
        else
            table.insert(parts, "<" .. label .. ">")
        end
    end
    return table.concat(parts, " ")
end

function CommandRegistry.new(options: CommandRegistryOptions?): CommandRegistry
    local opts = options or {}
    local self = setmetatable({
        _logger = opts.logger,
        _bus = opts.bus,
        _clock = opts.clock or os.clock,
        _auditMax = opts.auditBufferSize or Config.LIMITS.auditBufferSize,
        _commands = {} :: { [string]: Types.CommandDef },
        _cooldowns = {} :: { [string]: number },
        _audit = {} :: { Types.AuditEntry },
        _auditSeq = 0,
        _traceSeq = 0,
    }, CommandRegistry)
    return (self :: any) :: CommandRegistry
end

function CommandRegistry._nextTraceId(self: any): string
    self._traceSeq += 1
    return string.format("cmd-%04d", self._traceSeq)
end

function CommandRegistry._recordAudit(
    self: any,
    traceId: string,
    invoker: { userId: number, name: string, role: string },
    command: string,
    rawInput: string,
    dryRun: boolean,
    ok: boolean,
    err: string?
)
    self._auditSeq += 1
    local entry: Types.AuditEntry = {
        seq = self._auditSeq,
        timestamp = self._clock(),
        traceId = traceId,
        invokerId = invoker.userId,
        invokerName = invoker.name,
        command = command,
        rawInput = rawInput,
        dryRun = dryRun,
        ok = ok,
        error = err,
    }
    table.insert(self._audit, entry)
    if #self._audit > self._auditMax then
        table.remove(self._audit, 1)
    end
end

function CommandRegistry.register(self: any, def: Types.CommandDef)
    assert(Validator.isSafeKey(def.name, 48), "Invalid command name: " .. tostring(def.name))
    assert(type(def.handler) == "function", "Command handler must be a function")
    self._commands[string.lower(def.name)] = def
end

function CommandRegistry.listCommands(self: any, maxRank: number?)
    local limit = if maxRank == nil then 99 else maxRank
    local out = {}
    for _, def in pairs(self._commands) do
        if def.minRank <= limit then
            table.insert(out, {
                name = def.name,
                description = def.description,
                minRank = def.minRank,
                usage = formatUsage(def),
            })
        end
    end
    table.sort(out, function(a, b)
        return a.name < b.name
    end)
    return out
end

function CommandRegistry.getAuditLog(self: any, limit: number?): { Types.AuditEntry }
    if limit == nil or limit <= 0 or limit >= #self._audit then
        return table.clone(self._audit)
    end
    local out: { Types.AuditEntry } = {}
    local startIdx = #self._audit - limit + 1
    for i = startIdx, #self._audit do
        table.insert(out, self._audit[i])
    end
    return out
end

function CommandRegistry.execute(
    self: any,
    rawInput: string,
    invoker: { userId: number, name: string, role: string },
    traceId: string?
): Types.CommandResult
    local startClock = self._clock()
    local activeTrace = traceId or self:_nextTraceId()

    local function fail(
        cmdName: string,
        dryRun: boolean,
        errMsg: string,
        topic: string
    ): Types.CommandResult
        local elapsedMs = math.max(0, (self._clock() - startClock) * 1000)
        self:_recordAudit(activeTrace, invoker, cmdName, rawInput, dryRun, false, errMsg)
        if self._logger then
            self._logger:warn("CommandRegistry", errMsg, {
                command = cmdName,
                invoker = invoker.name,
                userId = invoker.userId,
                dryRun = dryRun,
            }, activeTrace)
        end
        if self._bus then
            self._bus:emit(topic, {
                command = cmdName,
                invokerId = invoker.userId,
                dryRun = dryRun,
                error = errMsg,
                traceId = activeTrace,
            })
        end
        return {
            ok = false,
            command = cmdName,
            dryRun = dryRun,
            traceId = activeTrace,
            elapsedMs = elapsedMs,
            output = nil,
            error = errMsg,
        }
    end

    if type(rawInput) ~= "string" then
        return fail("unknown", false, "Command input must be a string", "command.failed")
    end

    local cleaned = Validator.sanitizeText(rawInput, Config.LIMITS.maxStringLen)
    if #cleaned == 0 then
        return fail("unknown", false, "Empty command input", "command.failed")
    end

    local tokOk, rawTokens, tokErr = tokenize(cleaned)
    if not tokOk then
        return fail("unknown", false, tokErr or "Tokenize failed", "command.failed")
    end

    local dryRun = false
    local tokens: { string } = {}
    for _, t in ipairs(rawTokens) do
        if t == "--dry-run" then
            dryRun = true
        else
            table.insert(tokens, t)
        end
    end

    if #tokens == 0 then
        return fail("unknown", dryRun, "Missing command name", "command.failed")
    end

    local cmdName = string.lower(tokens[1])
    local def = self._commands[cmdName]
    if def == nil then
        return fail(cmdName, dryRun, "Unknown command: " .. cmdName, "command.failed")
    end

    local rank = Config.ROLES[invoker.role] or 0
    if rank < def.minRank then
        return fail(
            def.name,
            dryRun,
            string.format("Permission denied (requires rank %d, got %d)", def.minRank, rank),
            "command.denied"
        )
    end

    if def.cooldownSec and def.cooldownSec > 0 then
        local cdKey = tostring(invoker.userId) .. ":" .. def.name
        local lastUsed = self._cooldowns[cdKey]
        if lastUsed ~= nil and (startClock - lastUsed) < def.cooldownSec then
            local waitLeft = def.cooldownSec - (startClock - lastUsed)
            return fail(
                def.name,
                dryRun,
                string.format("Command on cooldown (retry in %.2fs)", waitLeft),
                "command.denied"
            )
        end
        self._cooldowns[cdKey] = startClock
    end

    local parsedArgs: { [string]: any } = {}
    for idx, argDef in ipairs(def.args) do
        local rawVal = tokens[idx + 1]
        if rawVal == nil then
            if argDef.required == false then
                parsedArgs[argDef.name] = argDef.default
            else
                return fail(
                    def.name,
                    dryRun,
                    string.format(
                        "Missing required argument '%s' (%s)",
                        argDef.name,
                        formatUsage(def)
                    ),
                    "command.failed"
                )
            end
        else
            local okParse, value, parseErr = parseArgValue(rawVal, argDef.type)
            if not okParse then
                return fail(
                    def.name,
                    dryRun,
                    string.format("Invalid argument '%s': %s", argDef.name, parseErr or "bad value"),
                    "command.failed"
                )
            end
            parsedArgs[argDef.name] = value
        end
    end

    local ctx: Types.CommandContext = {
        invokerId = invoker.userId,
        invokerName = invoker.name,
        invokerRole = invoker.role,
        invokerRank = rank,
        dryRun = dryRun,
        traceId = activeTrace,
    }

    local callOk, handlerOk, output = pcall(def.handler, ctx, parsedArgs)
    if not callOk then
        return fail(def.name, dryRun, "Handler error: " .. tostring(handlerOk), "command.failed")
    end
    if not handlerOk then
        return fail(def.name, dryRun, tostring(output), "command.failed")
    end

    local elapsedMs = math.max(0, (self._clock() - startClock) * 1000)
    self:_recordAudit(activeTrace, invoker, def.name, cleaned, dryRun, true, nil)

    if self._logger then
        self._logger:info("CommandRegistry", "Executed command", {
            command = def.name,
            invoker = invoker.name,
            dryRun = dryRun,
            elapsedMs = elapsedMs,
        }, activeTrace)
    end
    if self._bus then
        self._bus:emit("command.executed", {
            command = def.name,
            invokerId = invoker.userId,
            dryRun = dryRun,
            traceId = activeTrace,
        })
    end

    return {
        ok = true,
        command = def.name,
        dryRun = dryRun,
        traceId = activeTrace,
        elapsedMs = elapsedMs,
        output = output,
        error = nil,
    }
end

function CommandRegistry.registerBuiltins(
    self: any,
    deps: {
        stateManager: any,
        bus: EventBusModule.EventBus,
        logger: LoggerModule.Logger,
        rateLimiter: any?,
        dataStoreAdapter: any?,
    }
)
    self:register({
        name = "help",
        description = "List commands accessible to your role or inspect a single command",
        minRank = 0,
        args = {
            { name = "command", type = "string", required = false },
        },
        handler = function(ctx: Types.CommandContext, args: { [string]: any })
            if args.command then
                local def = self._commands[string.lower(args.command)]
                if not def then
                    return false, "Unknown command: " .. tostring(args.command)
                end
                return true,
                    {
                        name = def.name,
                        description = def.description,
                        minRank = def.minRank,
                        usage = formatUsage(def),
                    }
            end
            return true, self:listCommands(ctx.invokerRank)
        end,
    })

    self:register({
        name = "state.get",
        description = "Inspect a loaded player's authoritative state snapshot",
        minRank = Config.ROLES.moderator,
        args = {
            { name = "userId", type = "userId", required = true },
        },
        handler = function(_ctx: Types.CommandContext, args: { [string]: any })
            local snap = deps.stateManager:getSnapshot(args.userId)
            if not snap then
                return false, string.format("Player %d is not currently loaded", args.userId)
            end
            return true, snap
        end,
    })

    self:register({
        name = "state.set",
        description = "Set coins, level, xp, or role on a loaded player (supports --dry-run)",
        minRank = Config.ROLES.admin,
        cooldownSec = 0.5,
        args = {
            { name = "userId", type = "userId", required = true },
            { name = "field", type = "string", required = true },
            { name = "value", type = "string", required = true },
        },
        handler = function(ctx: Types.CommandContext, args: { [string]: any })
            local field = args.field
            local rawValue = args.value
            local patch: { [string]: any } = {}
            if field == "coins" or field == "level" or field == "xp" then
                local num = tonumber(rawValue)
                if not Validator.isFiniteNumber(num) then
                    return false, "Numeric field requires a finite number"
                end
                patch[field] = num
            elseif field == "role" then
                patch.role = rawValue
            else
                return false, "Unsupported field: " .. tostring(field)
            end

            if ctx.dryRun then
                local snap = deps.stateManager:getSnapshot(args.userId)
                if not snap then
                    return false, string.format("Player %d is not currently loaded", args.userId)
                end
                return true,
                    {
                        simulated = true,
                        userId = args.userId,
                        field = field,
                        before = (snap.data :: any)[field],
                        after = patch[field],
                    }
            end

            local res = deps.stateManager:applyPatch(args.userId, patch, "cmd:" .. ctx.traceId)
            if not res.ok then
                return false, res.error
            end
            return true, res.value
        end,
    })

    self:register({
        name = "state.add",
        description = "Atomically increment coins, level, or xp (supports --dry-run)",
        minRank = Config.ROLES.admin,
        args = {
            { name = "userId", type = "userId", required = true },
            { name = "field", type = "string", required = true },
            { name = "delta", type = "integer", required = true },
        },
        handler = function(ctx: Types.CommandContext, args: { [string]: any })
            if ctx.dryRun then
                local snap = deps.stateManager:getSnapshot(args.userId)
                if not snap then
                    return false, string.format("Player %d is not currently loaded", args.userId)
                end
                local before = (snap.data :: any)[args.field]
                if type(before) ~= "number" then
                    return false, "Field is not numeric: " .. tostring(args.field)
                end
                return true,
                    {
                        simulated = true,
                        userId = args.userId,
                        field = args.field,
                        before = before,
                        delta = args.delta,
                        after = before + args.delta,
                    }
            end

            local res = deps.stateManager:increment(
                args.userId,
                args.field,
                args.delta,
                "cmd:" .. ctx.traceId
            )
            if not res.ok then
                return false, res.error
            end
            return true, res.value
        end,
    })

    self:register({
        name = "state.reset",
        description = "Reset player gameplay stats back to defaults while keeping role",
        minRank = Config.ROLES.owner,
        args = {
            { name = "userId", type = "userId", required = true },
        },
        handler = function(ctx: Types.CommandContext, args: { [string]: any })
            if ctx.dryRun then
                local snap = deps.stateManager:getSnapshot(args.userId)
                if not snap then
                    return false, string.format("Player %d is not currently loaded", args.userId)
                end
                return true,
                    {
                        simulated = true,
                        userId = args.userId,
                        wouldResetTo = Config.DEFAULT_PLAYER_DATA,
                    }
            end
            local res = deps.stateManager:resetPlayer(args.userId, "cmd:" .. ctx.traceId)
            if not res.ok then
                return false, res.error
            end
            return true, res.value
        end,
    })

    self:register({
        name = "diag.health",
        description = "Return framework health snapshot across state, bus, logger, and DataStore",
        minRank = Config.ROLES.tester,
        args = {},
        handler = function()
            return true,
                {
                    framework = Config.FRAMEWORK_NAME,
                    version = Config.FRAMEWORK_VERSION,
                    state = deps.stateManager:getStats(),
                    bus = deps.bus:getStats().totals,
                    logger = deps.logger:getStats(),
                    datastore = if deps.dataStoreAdapter
                        then deps.dataStoreAdapter:getStats()
                        else nil,
                    rateLimiter = if deps.rateLimiter then deps.rateLimiter:getStats() else nil,
                }
        end,
    })

    self:register({
        name = "diag.logs",
        description = "Query recent structured logs filtered by minimum level and limit",
        minRank = Config.ROLES.moderator,
        args = {
            { name = "minLevel", type = "string", required = false, default = "INFO" },
            { name = "limit", type = "integer", required = false, default = 20 },
        },
        handler = function(_ctx: Types.CommandContext, args: { [string]: any })
            local levelUpper = string.upper(args.minLevel)
            if
                levelUpper ~= "DEBUG"
                and levelUpper ~= "INFO"
                and levelUpper ~= "WARN"
                and levelUpper ~= "ERROR"
            then
                return false, "minLevel must be DEBUG, INFO, WARN, or ERROR"
            end
            local limit = math.clamp(args.limit, 1, 100)
            return true,
                deps.logger:query({
                    minLevel = levelUpper :: Types.LogLevel,
                    limit = limit,
                })
        end,
    })

    self:register({
        name = "diag.audit",
        description = "Inspect recent admin/debug command audit log entries",
        minRank = Config.ROLES.moderator,
        args = {
            { name = "limit", type = "integer", required = false, default = 20 },
        },
        handler = function(_ctx: Types.CommandContext, args: { [string]: any })
            local limit = math.clamp(args.limit, 1, 100)
            return true, self:getAuditLog(limit)
        end,
    })

    self:register({
        name = "diag.ratelimit",
        description = "Inspect remote request rate-limiter counters",
        minRank = Config.ROLES.moderator,
        args = {},
        handler = function()
            if not deps.rateLimiter then
                return false, "RateLimiter not attached"
            end
            return true, deps.rateLimiter:getStats()
        end,
    })

    self:register({
        name = "bus.stats",
        description = "Inspect EventBus per-topic delivery and error metrics",
        minRank = Config.ROLES.moderator,
        args = {},
        handler = function()
            return true, deps.bus:getStats()
        end,
    })
end

return CommandRegistry
