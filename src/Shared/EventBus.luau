--!strict

local LoggerModule = require(script.Parent.Logger)

export type EventMiddleware = (topic: string, payload: any) -> (boolean, any)

type Subscription = {
    id: number,
    pattern: string,
    priority: number,
    once: boolean,
    active: boolean,
    handler: (payload: any, topic: string) -> (),
}

export type EmitResult = {
    topic: string,
    cancelled: boolean,
    delivered: number,
    errors: number,
}

export type TopicStats = {
    emitted: number,
    delivered: number,
    errors: number,
    cancelled: number,
}

export type EventBus = {
    subscribe: (
        self: EventBus,
        pattern: string,
        handler: (payload: any, topic: string) -> (),
        priority: number?
    ) -> () -> (),
    once: (
        self: EventBus,
        pattern: string,
        handler: (payload: any, topic: string) -> (),
        priority: number?
    ) -> () -> (),
    use: (self: EventBus, middleware: EventMiddleware) -> () -> (),
    emit: (self: EventBus, topic: string, payload: any?) -> EmitResult,
    getStats: (
        self: EventBus
    ) -> {
        subscriptions: number,
        middlewares: number,
        topics: { [string]: TopicStats },
        totals: TopicStats,
    },
    clear: (self: EventBus) -> (),
}

local EventBus = {}
EventBus.__index = EventBus

local function matchesPattern(pattern: string, topic: string): boolean
    if pattern == "*" or pattern == topic then
        return true
    end
    if string.sub(pattern, -2) == ".*" then
        local prefix = string.sub(pattern, 1, -2)
        return string.sub(topic, 1, #prefix) == prefix
    end
    return false
end

function EventBus.new(logger: LoggerModule.Logger?): EventBus
    local self = setmetatable({
        _logger = logger,
        _nextId = 0,
        _subs = {} :: { Subscription },
        _middlewares = {} :: { EventMiddleware },
        _topicStats = {} :: { [string]: TopicStats },
        _totals = {
            emitted = 0,
            delivered = 0,
            errors = 0,
            cancelled = 0,
        } :: TopicStats,
    }, EventBus)
    return (self :: any) :: EventBus
end

function EventBus._ensureStats(self: any, topic: string): TopicStats
    local existing = self._topicStats[topic]
    if existing then
        return existing
    end
    local created: TopicStats = {
        emitted = 0,
        delivered = 0,
        errors = 0,
        cancelled = 0,
    }
    self._topicStats[topic] = created
    return created
end

function EventBus._addSubscription(
    self: any,
    pattern: string,
    handler: (payload: any, topic: string) -> (),
    priority: number?,
    once: boolean
): () -> ()
    assert(
        type(pattern) == "string" and #pattern > 0,
        "EventBus pattern must be a non-empty string"
    )
    assert(type(handler) == "function", "EventBus handler must be a function")

    self._nextId += 1
    local sub: Subscription = {
        id = self._nextId,
        pattern = pattern,
        priority = priority or 0,
        once = once,
        active = true,
        handler = handler,
    }

    table.insert(self._subs, sub)
    table.sort(self._subs, function(a: Subscription, b: Subscription)
        if a.priority == b.priority then
            return a.id < b.id
        end
        return a.priority > b.priority
    end)

    return function()
        if not sub.active then
            return
        end
        sub.active = false
        for idx, item in ipairs(self._subs) do
            if item.id == sub.id then
                table.remove(self._subs, idx)
                break
            end
        end
    end
end

function EventBus.subscribe(
    self: any,
    pattern: string,
    handler: (payload: any, topic: string) -> (),
    priority: number?
): () -> ()
    return self:_addSubscription(pattern, handler, priority, false)
end

function EventBus.once(
    self: any,
    pattern: string,
    handler: (payload: any, topic: string) -> (),
    priority: number?
): () -> ()
    return self:_addSubscription(pattern, handler, priority, true)
end

function EventBus.use(self: any, middleware: EventMiddleware): () -> ()
    assert(type(middleware) == "function", "EventBus middleware must be a function")
    table.insert(self._middlewares, middleware)
    local active = true
    return function()
        if not active then
            return
        end
        active = false
        for idx, item in ipairs(self._middlewares) do
            if item == middleware then
                table.remove(self._middlewares, idx)
                break
            end
        end
    end
end

function EventBus.emit(self: any, topic: string, payload: any?): EmitResult
    assert(type(topic) == "string" and #topic > 0, "EventBus topic must be a non-empty string")
    local stats = self:_ensureStats(topic)
    stats.emitted += 1
    self._totals.emitted += 1

    local currentPayload = payload
    for _, mw in ipairs(table.clone(self._middlewares)) do
        local okMw, allowOrErr, nextPayload = pcall(mw, topic, currentPayload)
        if not okMw then
            stats.errors += 1
            self._totals.errors += 1
            if self._logger then
                self._logger:error("EventBus", "Middleware threw error", {
                    topic = topic,
                    error = tostring(allowOrErr),
                })
            end
        elseif allowOrErr == false then
            stats.cancelled += 1
            self._totals.cancelled += 1
            if self._logger then
                self._logger:debug("EventBus", "Event cancelled by middleware", { topic = topic })
            end
            return {
                topic = topic,
                cancelled = true,
                delivered = 0,
                errors = stats.errors,
            }
        elseif nextPayload ~= nil then
            currentPayload = nextPayload
        end
    end

    local delivered = 0
    local errors = 0
    local snapshot = table.clone(self._subs)

    for _, sub in ipairs(snapshot) do
        if not sub.active or not matchesPattern(sub.pattern, topic) then
            continue
        end
        if sub.once then
            sub.active = false
            for idx, item in ipairs(self._subs) do
                if item.id == sub.id then
                    table.remove(self._subs, idx)
                    break
                end
            end
        end

        local ok, err = pcall(sub.handler, currentPayload, topic)
        if ok then
            delivered += 1
        else
            errors += 1
            if self._logger then
                self._logger:error("EventBus", "Subscriber threw error", {
                    topic = topic,
                    pattern = sub.pattern,
                    error = tostring(err),
                })
            end
        end
    end

    stats.delivered += delivered
    stats.errors += errors
    self._totals.delivered += delivered
    self._totals.errors += errors

    return {
        topic = topic,
        cancelled = false,
        delivered = delivered,
        errors = errors,
    }
end

function EventBus.getStats(self: any)
    local copiedTopics: { [string]: TopicStats } = {}
    for topic, stats in pairs(self._topicStats) do
        copiedTopics[topic] = table.clone(stats)
    end
    return {
        subscriptions = #self._subs,
        middlewares = #self._middlewares,
        topics = copiedTopics,
        totals = table.clone(self._totals),
    }
end

function EventBus.clear(self: any)
    for _, sub in ipairs(self._subs) do
        sub.active = false
    end
    table.clear(self._subs)
    table.clear(self._middlewares)
    table.clear(self._topicStats)
    self._totals.emitted = 0
    self._totals.delivered = 0
    self._totals.errors = 0
    self._totals.cancelled = 0
end

return EventBus
