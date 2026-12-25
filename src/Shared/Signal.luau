--!strict

export type Connection = {
    Connected: boolean,
    Disconnect: (self: Connection) -> (),
}

type ListenerEntry = {
    id: number,
    fn: (...any) -> (),
    once: boolean,
    connected: boolean,
}

export type Signal = {
    Connect: (self: Signal, fn: (...any) -> ()) -> Connection,
    Once: (self: Signal, fn: (...any) -> ()) -> Connection,
    Fire: (self: Signal, ...any) -> (),
    DisconnectAll: (self: Signal) -> (),
    GetListenerCount: (self: Signal) -> number,
    Destroy: (self: Signal) -> (),
}

export type SignalOptions = {
    onError: ((err: string) -> ())?,
    useSpawn: boolean?,
}

local Signal = {}
Signal.__index = Signal

function Signal.new(options: SignalOptions?): Signal
    local opts = options or {}
    local self = setmetatable({
        _nextId = 0,
        _listeners = {} :: { ListenerEntry },
        _onError = opts.onError,
        _useSpawn = if opts.useSpawn == nil then false else opts.useSpawn,
    }, Signal)
    return (self :: any) :: Signal
end

function Signal._addListener(self: any, fn: (...any) -> (), once: boolean): Connection
    assert(type(fn) == "function", "Signal listener must be a function")
    self._nextId += 1
    local entry: ListenerEntry = {
        id = self._nextId,
        fn = fn,
        once = once,
        connected = true,
    }
    table.insert(self._listeners, entry)

    local connection: Connection = {
        Connected = true,
        Disconnect = function(conn: Connection)
            if not entry.connected then
                return
            end
            entry.connected = false
            conn.Connected = false
            for idx, item in ipairs(self._listeners) do
                if item.id == entry.id then
                    table.remove(self._listeners, idx)
                    break
                end
            end
        end,
    }

    return connection
end

function Signal.Connect(self: any, fn: (...any) -> ()): Connection
    return self:_addListener(fn, false)
end

function Signal.Once(self: any, fn: (...any) -> ()): Connection
    return self:_addListener(fn, true)
end

function Signal.Fire(self: any, ...: any)
    -- Snapshot listener list so connects/disconnects inside handlers stay safe.
    local snapshot = table.clone(self._listeners)
    local args = table.pack(...)

    for _, entry in ipairs(snapshot) do
        if not entry.connected then
            continue
        end
        if entry.once then
            entry.connected = false
            for idx, item in ipairs(self._listeners) do
                if item.id == entry.id then
                    table.remove(self._listeners, idx)
                    break
                end
            end
        end

        local invoke = function()
            local ok, err = pcall(entry.fn, table.unpack(args, 1, args.n))
            if not ok then
                local message = tostring(err)
                if self._onError then
                    self._onError(message)
                else
                    warn("[ForgeCore.Signal] Listener error: " .. message)
                end
            end
        end

        if self._useSpawn and task and task.spawn then
            task.spawn(invoke)
        else
            invoke()
        end
    end
end

function Signal.DisconnectAll(self: any)
    for _, entry in ipairs(self._listeners) do
        entry.connected = false
    end
    table.clear(self._listeners)
end

function Signal.GetListenerCount(self: any): number
    return #self._listeners
end

function Signal.Destroy(self: any)
    self:DisconnectAll()
end

return Signal
