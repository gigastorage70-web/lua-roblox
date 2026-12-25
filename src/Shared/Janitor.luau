--!strict

export type CleanupItem = any

export type Janitor = {
    add: <T>(self: Janitor, item: T, label: string?) -> T,
    cleanup: (self: Janitor) -> number,
    destroy: (self: Janitor) -> number,
    count: (self: Janitor) -> number,
}

type TrackedEntry = {
    item: any,
    label: string?,
}

local Janitor = {}
Janitor.__index = Janitor

function Janitor.new(onError: ((label: string?, err: string) -> ())?): Janitor
    local self = setmetatable({
        _items = {} :: { TrackedEntry },
        _onError = onError,
    }, Janitor)
    return (self :: any) :: Janitor
end

local function dispose(item: any)
    local itemType = type(item)
    if itemType == "function" then
        item()
    elseif itemType == "table" or itemType == "userdata" then
        if type(item.Disconnect) == "function" then
            item:Disconnect()
        elseif type(item.Destroy) == "function" then
            item:Destroy()
        elseif type(item.destroy) == "function" then
            item:destroy()
        elseif type(item.cleanup) == "function" then
            item:cleanup()
        end
    end
end

function Janitor.add(self: any, item: any, label: string?): any
    if item == nil then
        return item
    end
    table.insert(self._items, {
        item = item,
        label = label,
    })
    return item
end

function Janitor.count(self: any): number
    return #self._items
end

function Janitor.cleanup(self: any): number
    local cleaned = 0
    -- Tear down in LIFO order so dependents release before foundations.
    while #self._items > 0 do
        local entry = table.remove(self._items) :: TrackedEntry
        local ok, err = pcall(dispose, entry.item)
        if ok then
            cleaned += 1
        elseif self._onError then
            self._onError(entry.label, tostring(err))
        else
            warn(
                string.format(
                    "[ForgeCore.Janitor] Cleanup failed (%s): %s",
                    entry.label or "unnamed",
                    tostring(err)
                )
            )
        end
    end
    return cleaned
end

function Janitor.destroy(self: any): number
    return self:cleanup()
end

return Janitor
