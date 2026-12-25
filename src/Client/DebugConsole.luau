--!strict

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Shared = ReplicatedStorage:WaitForChild("ForgeCore"):WaitForChild("Shared")

local Config = require(Shared.Config)
local Types = require(Shared.Types)

export type DebugConsole = {
    run: (self: DebugConsole, input: string) -> Types.RemoteResponse,
    getHistory: (self: DebugConsole) -> { string },
    historyPrev: (self: DebugConsole) -> string?,
    historyNext: (self: DebugConsole) -> string?,
    autocomplete: (self: DebugConsole, prefix: string) -> { string },
    formatResponse: (self: DebugConsole, response: Types.RemoteResponse) -> string,
}

local BUILTIN_NAMES = {
    "help",
    "state.get",
    "state.set",
    "state.add",
    "state.reset",
    "diag.health",
    "diag.logs",
    "diag.audit",
    "diag.ratelimit",
    "bus.stats",
}

local DebugConsole = {}
DebugConsole.__index = DebugConsole

function DebugConsole.new(
    dispatch: (envelope: Types.RemoteEnvelope) -> Types.RemoteResponse
): DebugConsole
    local self = setmetatable({
        _dispatch = dispatch,
        _history = {} :: { string },
        _cursor = 0,
        _maxHistory = 50,
        _seq = 0,
    }, DebugConsole)
    return (self :: any) :: DebugConsole
end

function DebugConsole.run(self: any, input: string): Types.RemoteResponse
    local trimmed = string.match(input or "", "^%s*(.-)%s*$") or ""
    if #trimmed == 0 then
        return {
            ok = false,
            action = "admin.command",
            traceId = "client-empty",
            data = nil,
            error = "Enter a command (try: help)",
            retryAfter = nil,
        }
    end

    if self._history[#self._history] ~= trimmed then
        table.insert(self._history, trimmed)
        if #self._history > self._maxHistory then
            table.remove(self._history, 1)
        end
    end
    self._cursor = #self._history + 1

    self._seq += 1
    local envelope: Types.RemoteEnvelope = {
        action = "admin.command",
        traceId = string.format("cli-%04d", self._seq),
        payload = {
            input = string.sub(trimmed, 1, Config.LIMITS.maxStringLen),
        },
    }

    local ok, response = pcall(self._dispatch, envelope)
    if not ok then
        return {
            ok = false,
            action = "admin.command",
            traceId = envelope.traceId :: string,
            data = nil,
            error = "Transport error: " .. tostring(response),
            retryAfter = nil,
        }
    end
    return response
end

function DebugConsole.getHistory(self: any): { string }
    return table.clone(self._history)
end

function DebugConsole.historyPrev(self: any): string?
    if #self._history == 0 then
        return nil
    end
    self._cursor = math.max(1, self._cursor - 1)
    return self._history[self._cursor]
end

function DebugConsole.historyNext(self: any): string?
    if #self._history == 0 then
        return nil
    end
    self._cursor = math.min(#self._history + 1, self._cursor + 1)
    return self._history[self._cursor]
end

function DebugConsole.autocomplete(_self: any, prefix: string): { string }
    local needle = string.lower(prefix or "")
    local matches: { string } = {}
    for _, name in ipairs(BUILTIN_NAMES) do
        if string.sub(string.lower(name), 1, #needle) == needle then
            table.insert(matches, name)
        end
    end
    return matches
end

local function formatValue(value: any, indent: number): string
    local pad = string.rep("  ", indent)
    if type(value) ~= "table" then
        return tostring(value)
    end
    local keys: { string } = {}
    for k in pairs(value) do
        table.insert(keys, tostring(k))
    end
    table.sort(keys)
    local lines: { string } = {}
    for _, k in ipairs(keys) do
        local rawVal = (value :: any)[k]
        local v = if rawVal ~= nil then rawVal else (value :: any)[tonumber(k) :: any]
        if type(v) == "table" then
            table.insert(lines, pad .. k .. ":")
            table.insert(lines, formatValue(v, indent + 1))
        else
            table.insert(lines, pad .. k .. " = " .. tostring(v))
        end
    end
    return table.concat(lines, "\n")
end

function DebugConsole.formatResponse(_self: any, response: Types.RemoteResponse): string
    if not response.ok then
        return string.format("[%s] ERROR: %s", response.traceId, tostring(response.error))
    end
    local cmdData = response.data
    if type(cmdData) == "table" and cmdData.command ~= nil then
        local mode = if cmdData.dryRun then " [DRY-RUN]" else ""
        return string.format(
            "[%s] OK %s%s (%.2fms)\n%s",
            response.traceId,
            tostring(cmdData.command),
            mode,
            cmdData.elapsedMs or 0,
            formatValue(cmdData.output, 1)
        )
    end
    return string.format("[%s] OK\n%s", response.traceId, formatValue(cmdData, 1))
end

return DebugConsole
