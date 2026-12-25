--!strict

local Types = require(script.Parent.Types)

local Result = {}

function Result.ok<T, E>(value: T): Types.Result<T, E>
    return {
        ok = true,
        value = value,
    }
end

function Result.err<T, E>(err: E): Types.Result<T, E>
    return {
        ok = false,
        error = err,
    }
end

function Result.isOk<T, E>(res: Types.Result<T, E>): boolean
    return res.ok
end

function Result.unwrapOr<T, E>(res: Types.Result<T, E>, fallback: T): T
    if res.ok then
        return res.value
    end
    return fallback
end

return table.freeze(Result)
