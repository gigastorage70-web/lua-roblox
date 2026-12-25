--!strict

local Types = require(script.Parent.Types)

local LEVEL_RANK: { [Types.LogLevel]: number } = {
    DEBUG = 10,
    INFO = 20,
    WARN = 30,
    ERROR = 40,
}

export type LoggerOptions = {
    maxEntries: number?,
    minLevel: Types.LogLevel?,
    clock: (() -> number)?,
    echo: boolean?,
    sink: ((entry: Types.LogEntry) -> ())?,
}

export type Logger = {
    log: (
        self: Logger,
        level: Types.LogLevel,
        component: string,
        message: string,
        fields: { [string]: any }?,
        traceId: string?
    ) -> Types.LogEntry?,
    debug: (
        self: Logger,
        component: string,
        message: string,
        fields: { [string]: any }?,
        traceId: string?
    ) -> Types.LogEntry?,
    info: (
        self: Logger,
        component: string,
        message: string,
        fields: { [string]: any }?,
        traceId: string?
    ) -> Types.LogEntry?,
    warn: (
        self: Logger,
        component: string,
        message: string,
        fields: { [string]: any }?,
        traceId: string?
    ) -> Types.LogEntry?,
    error: (
        self: Logger,
        component: string,
        message: string,
        fields: { [string]: any }?,
        traceId: string?
    ) -> Types.LogEntry?,
    addSink: (self: Logger, sink: (entry: Types.LogEntry) -> ()) -> () -> (),
    query: (self: Logger, filter: Types.LogQuery?) -> { Types.LogEntry },
    getStats: (self: Logger) -> { [string]: number },
    exportJSONL: (
        self: Logger,
        encoder: (value: any) -> string,
        filter: Types.LogQuery?
    ) -> string,
    clear: (self: Logger) -> (),
}

local Logger = {}
Logger.__index = Logger

function Logger.new(options: LoggerOptions?): Logger
    local opts = options or {}
    local sinks: { (entry: Types.LogEntry) -> () } = {}
    if opts.sink then
        table.insert(sinks, opts.sink)
    end

    local self = setmetatable({
        _maxEntries = math.max(10, opts.maxEntries or 250),
        _minLevel = opts.minLevel or "DEBUG",
        _clock = opts.clock or os.clock,
        _echo = if opts.echo == nil then false else opts.echo,
        _entries = {} :: { Types.LogEntry },
        _sinks = sinks,
        _seq = 0,
        _counts = {
            DEBUG = 0,
            INFO = 0,
            WARN = 0,
            ERROR = 0,
            TOTAL = 0,
        } :: { [string]: number },
    }, Logger)
    return (self :: any) :: Logger
end

local function cloneFields(fields: { [string]: any }?): { [string]: any }?
    if fields == nil then
        return nil
    end
    local copy: { [string]: any } = {}
    for k, v in pairs(fields) do
        local vt = type(v)
        if vt == "number" and (v ~= v or math.abs(v) == math.huge) then
            copy[k] = tostring(v)
        elseif vt == "table" then
            copy[k] = table.clone(v)
        else
            copy[k] = v
        end
    end
    return copy
end

function Logger.log(
    self: any,
    level: Types.LogLevel,
    component: string,
    message: string,
    fields: { [string]: any }?,
    traceId: string?
): Types.LogEntry?
    local rank = LEVEL_RANK[level] or 20
    local minRank = LEVEL_RANK[self._minLevel] or 10
    if rank < minRank then
        return nil
    end

    self._seq += 1
    local entry: Types.LogEntry = {
        seq = self._seq,
        timestamp = self._clock(),
        level = level,
        component = component,
        message = message,
        traceId = traceId,
        fields = cloneFields(fields),
    }

    self._counts[level] = (self._counts[level] or 0) + 1
    self._counts.TOTAL = (self._counts.TOTAL or 0) + 1

    table.insert(self._entries, entry)
    if #self._entries > self._maxEntries then
        table.remove(self._entries, 1)
    end

    if self._echo then
        local prefix = string.format(
            "[%s][%s][%s]%s %s",
            level,
            component,
            string.format("%.3f", entry.timestamp),
            if traceId then "[" .. traceId .. "]" else "",
            message
        )
        if level == "WARN" or level == "ERROR" then
            warn(prefix)
        else
            print(prefix)
        end
    end

    for _, sink in ipairs(table.clone(self._sinks)) do
        pcall(sink, entry)
    end

    return entry
end

function Logger.debug(
    self: any,
    component: string,
    message: string,
    fields: { [string]: any }?,
    traceId: string?
): Types.LogEntry?
    return self:log("DEBUG", component, message, fields, traceId)
end

function Logger.info(
    self: any,
    component: string,
    message: string,
    fields: { [string]: any }?,
    traceId: string?
): Types.LogEntry?
    return self:log("INFO", component, message, fields, traceId)
end

function Logger.warn(
    self: any,
    component: string,
    message: string,
    fields: { [string]: any }?,
    traceId: string?
): Types.LogEntry?
    return self:log("WARN", component, message, fields, traceId)
end

function Logger.error(
    self: any,
    component: string,
    message: string,
    fields: { [string]: any }?,
    traceId: string?
): Types.LogEntry?
    return self:log("ERROR", component, message, fields, traceId)
end

function Logger.addSink(self: any, sink: (entry: Types.LogEntry) -> ()): () -> ()
    table.insert(self._sinks, sink)
    local active = true
    return function()
        if not active then
            return
        end
        active = false
        for idx, item in ipairs(self._sinks) do
            if item == sink then
                table.remove(self._sinks, idx)
                break
            end
        end
    end
end

function Logger.query(self: any, filter: Types.LogQuery?): { Types.LogEntry }
    local f = filter or {}
    local minRank = if f.minLevel then (LEVEL_RANK[f.minLevel] or 10) else 10
    local results: { Types.LogEntry } = {}

    for _, entry in ipairs(self._entries) do
        local entryRank = LEVEL_RANK[entry.level] or 20
        if entryRank < minRank then
            continue
        end
        if f.component and entry.component ~= f.component then
            continue
        end
        if f.traceId and entry.traceId ~= f.traceId then
            continue
        end
        table.insert(results, entry)
    end

    if f.limit and f.limit > 0 and #results > f.limit then
        local trimmed: { Types.LogEntry } = {}
        local startIdx = #results - f.limit + 1
        for i = startIdx, #results do
            table.insert(trimmed, results[i])
        end
        return trimmed
    end

    return results
end

function Logger.getStats(self: any): { [string]: number }
    local stats = table.clone(self._counts)
    stats.BUFFERED = #self._entries
    stats.CAPACITY = self._maxEntries
    return stats
end

function Logger.exportJSONL(
    self: any,
    encoder: (value: any) -> string,
    filter: Types.LogQuery?
): string
    local entries = self:query(filter)
    local lines: { string } = {}
    for _, entry in ipairs(entries) do
        local ok, encoded = pcall(encoder, entry)
        if ok and type(encoded) == "string" then
            table.insert(lines, encoded)
        end
    end
    return table.concat(lines, "\n")
end

function Logger.clear(self: any)
    table.clear(self._entries)
end

return Logger
