--!strict

local Types = require(script.Parent.Types)

local Validator = {}

local function isFiniteNumber(value: any): boolean
    return type(value) == "number" and value == value and math.abs(value) ~= math.huge
end

local function isInEnum(value: any, list: { any }): boolean
    for _, candidate in ipairs(list) do
        if value == candidate then
            return true
        end
    end
    return false
end

local function checkDepth(
    value: any,
    depth: number,
    maxDepth: number,
    seen: { [any]: boolean }
): (boolean, string?)
    if type(value) ~= "table" then
        return true, nil
    end
    if depth > maxDepth then
        return false, string.format("exceeds max nesting depth (%d)", maxDepth)
    end
    if seen[value] then
        return false, "contains cyclic table reference"
    end
    seen[value] = true
    for k, v in pairs(value) do
        local okKey, errKey = checkDepth(k, depth + 1, maxDepth, seen)
        if not okKey then
            seen[value] = nil
            return false, errKey
        end
        local okVal, errVal = checkDepth(v, depth + 1, maxDepth, seen)
        if not okVal then
            seen[value] = nil
            return false, errVal
        end
    end
    seen[value] = nil
    return true, nil
end

local function validateInternal(
    value: any,
    rule: Types.SchemaRule,
    path: string,
    depth: number
): (boolean, string?)
    local maxDepth = rule.maxDepth or 6
    if depth > maxDepth then
        return false, string.format("%s exceeds max depth (%d)", path, maxDepth)
    end

    if value == nil then
        if rule.optional or rule.nullable then
            return true, nil
        end
        return false, string.format("%s is required", path)
    end

    if rule.enum and not isInEnum(value, rule.enum) then
        return false, string.format("%s must be one of the allowed values", path)
    end

    if rule.type == "any" then
        if type(value) == "number" and not isFiniteNumber(value) then
            return false, string.format("%s must be a finite number", path)
        end
        if type(value) == "table" then
            local okDepth, errDepth = checkDepth(value, depth, maxDepth, {})
            if not okDepth then
                return false, string.format("%s %s", path, errDepth :: string)
            end
        end
    elseif rule.type == "string" then
        if type(value) ~= "string" then
            return false, string.format("%s must be a string (got %s)", path, type(value))
        end
        local len = #value
        if rule.minLen and len < rule.minLen then
            return false, string.format("%s length must be >= %d", path, rule.minLen)
        end
        if rule.maxLen and len > rule.maxLen then
            return false, string.format("%s length must be <= %d", path, rule.maxLen)
        end
        if rule.pattern and string.match(value, rule.pattern) == nil then
            return false, string.format("%s does not match required pattern", path)
        end
    elseif rule.type == "number" then
        if not isFiniteNumber(value) then
            return false, string.format("%s must be a finite number", path)
        end
        if rule.integer and math.floor(value) ~= value then
            return false, string.format("%s must be an integer", path)
        end
        if rule.min and value < rule.min then
            return false, string.format("%s must be >= %s", path, tostring(rule.min))
        end
        if rule.max and value > rule.max then
            return false, string.format("%s must be <= %s", path, tostring(rule.max))
        end
    elseif rule.type == "boolean" then
        if type(value) ~= "boolean" then
            return false, string.format("%s must be a boolean (got %s)", path, type(value))
        end
    elseif rule.type == "array" then
        if type(value) ~= "table" then
            return false, string.format("%s must be an array table", path)
        end
        local count = 0
        local maxIdx = 0
        for k in pairs(value) do
            if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
                return false, string.format("%s must contain only positive integer keys", path)
            end
            count += 1
            if k > maxIdx then
                maxIdx = k
            end
        end
        if count ~= maxIdx then
            return false, string.format("%s must not be a sparse array", path)
        end
        if rule.maxItems and count > rule.maxItems then
            return false, string.format("%s exceeds maxItems (%d)", path, rule.maxItems)
        end
        if rule.items then
            for i = 1, count do
                local okItem, errItem = validateInternal(
                    value[i],
                    rule.items,
                    string.format("%s[%d]", path, i),
                    depth + 1
                )
                if not okItem then
                    return false, errItem
                end
            end
        end
    elseif rule.type == "table" then
        if type(value) ~= "table" then
            return false, string.format("%s must be a table (got %s)", path, type(value))
        end
        local okDepth, errDepth = checkDepth(value, depth, maxDepth, {})
        if not okDepth then
            return false, string.format("%s %s", path, errDepth :: string)
        end
        local keyCount = 0
        for k in pairs(value) do
            keyCount += 1
            if rule.maxKeys and keyCount > rule.maxKeys then
                return false, string.format("%s exceeds maxKeys (%d)", path, rule.maxKeys)
            end
            if rule.fields and rule.allowUnknown == false and rule.fields[k] == nil then
                return false, string.format("%s contains unexpected key '%s'", path, tostring(k))
            end
        end
        if rule.fields then
            for fieldName, fieldRule in pairs(rule.fields) do
                local okField, errField = validateInternal(
                    value[fieldName],
                    fieldRule,
                    path .. "." .. fieldName,
                    depth + 1
                )
                if not okField then
                    return false, errField
                end
            end
        end
    else
        return false, string.format("%s has unknown schema type '%s'", path, tostring(rule.type))
    end

    if rule.predicate then
        local okPred, errPred = rule.predicate(value)
        if not okPred then
            return false, errPred or string.format("%s failed custom validation", path)
        end
    end

    return true, nil
end

function Validator.validate(
    value: any,
    rule: Types.SchemaRule,
    rootName: string?
): (boolean, string?)
    return validateInternal(value, rule, rootName or "value", 0)
end

function Validator.isFiniteNumber(value: any): boolean
    return isFiniteNumber(value)
end

function Validator.isSafeKey(value: any, maxLen: number?): boolean
    if type(value) ~= "string" then
        return false
    end
    local limit = maxLen or 64
    if #value == 0 or #value > limit then
        return false
    end
    return string.match(value, "^[%w_%-%.]+$") ~= nil
end

function Validator.sanitizeText(value: string, maxLen: number?): string
    local cleaned = string.gsub(value, "[%c]", "")
    local trimmed = string.match(cleaned, "^%s*(.-)%s*$") or ""
    local limit = maxLen or 256
    if #trimmed > limit then
        return string.sub(trimmed, 1, limit)
    end
    return trimmed
end

return table.freeze(Validator)
