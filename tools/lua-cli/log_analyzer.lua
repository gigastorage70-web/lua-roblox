-- log_analyzer.lua
-- Zero-dependency portable Lua 5.1 / LuaJIT / Lua 5.4 CLI tool.
-- Parses ForgeCore structured JSONL logs, summarizes telemetry, and flags anomalies for CI.

local function parse_args(argv)
    local opts = {
        file = nil,
        format = "text",
        fail_on_error = false,
        max_warn = nil,
        help = false,
    }
    local i = 1
    while i <= #argv do
        local a = argv[i]
        if a == "--help" or a == "-h" then
            opts.help = true
        elseif a == "--fail-on-error" then
            opts.fail_on_error = true
        elseif a == "--format" and argv[i + 1] then
            opts.format = argv[i + 1]
            i = i + 1
        elseif a == "--max-warn" and argv[i + 1] then
            opts.max_warn = tonumber(argv[i + 1])
            i = i + 1
        elseif string.sub(a, 1, 1) ~= "-" and not opts.file then
            opts.file = a
        else
            return nil, "Unknown or incomplete option: " .. tostring(a)
        end
        i = i + 1
    end
    return opts, nil
end

-- Minimal JSON decoder (handles objects, arrays, strings, numbers, booleans, null).
local function json_decode(str)
    local pos = 1
    local len = #str

    local function skip_ws()
        while pos <= len do
            local b = string.byte(str, pos)
            if b == 32 or b == 9 or b == 10 or b == 13 then
                pos = pos + 1
            else
                break
            end
        end
    end

    local parse_value

    local function parse_string()
        pos = pos + 1 -- skip opening quote
        local buf = {}
        while pos <= len do
            local ch = string.sub(str, pos, pos)
            if ch == '"' then
                pos = pos + 1
                return table.concat(buf)
            elseif ch == "\\" then
                local esc = string.sub(str, pos + 1, pos + 1)
                if esc == '"' or esc == "\\" or esc == "/" then
                    buf[#buf + 1] = esc
                elseif esc == "n" then
                    buf[#buf + 1] = "\n"
                elseif esc == "r" then
                    buf[#buf + 1] = "\r"
                elseif esc == "t" then
                    buf[#buf + 1] = "\t"
                elseif esc == "b" then
                    buf[#buf + 1] = "\b"
                elseif esc == "f" then
                    buf[#buf + 1] = "\f"
                else
                    buf[#buf + 1] = esc
                end
                pos = pos + 2
            else
                buf[#buf + 1] = ch
                pos = pos + 1
            end
        end
        error("Unterminated JSON string")
    end

    local function parse_number()
        local start = pos
        while pos <= len do
            local ch = string.sub(str, pos, pos)
            if string.find("0123456789+-.eE", ch, 1, true) then
                pos = pos + 1
            else
                break
            end
        end
        local num = tonumber(string.sub(str, start, pos - 1))
        if not num then
            error("Invalid JSON number at position " .. tostring(start))
        end
        return num
    end

    local function parse_array()
        pos = pos + 1
        local arr = {}
        skip_ws()
        if string.sub(str, pos, pos) == "]" then
            pos = pos + 1
            return arr
        end
        while true do
            skip_ws()
            arr[#arr + 1] = parse_value()
            skip_ws()
            local ch = string.sub(str, pos, pos)
            if ch == "]" then
                pos = pos + 1
                return arr
            elseif ch == "," then
                pos = pos + 1
            else
                error("Expected ',' or ']' in JSON array at " .. tostring(pos))
            end
        end
    end

    local function parse_object()
        pos = pos + 1
        local obj = {}
        skip_ws()
        if string.sub(str, pos, pos) == "}" then
            pos = pos + 1
            return obj
        end
        while true do
            skip_ws()
            if string.sub(str, pos, pos) ~= '"' then
                error("Expected string key in JSON object at " .. tostring(pos))
            end
            local key = parse_string()
            skip_ws()
            if string.sub(str, pos, pos) ~= ":" then
                error("Expected ':' in JSON object at " .. tostring(pos))
            end
            pos = pos + 1
            skip_ws()
            obj[key] = parse_value()
            skip_ws()
            local ch = string.sub(str, pos, pos)
            if ch == "}" then
                pos = pos + 1
                return obj
            elseif ch == "," then
                pos = pos + 1
            else
                error("Expected ',' or '}' in JSON object at " .. tostring(pos))
            end
        end
    end

    parse_value = function()
        skip_ws()
        local ch = string.sub(str, pos, pos)
        if ch == '"' then
            return parse_string()
        elseif ch == "{" then
            return parse_object()
        elseif ch == "[" then
            return parse_array()
        elseif string.sub(str, pos, pos + 3) == "true" then
            pos = pos + 4
            return true
        elseif string.sub(str, pos, pos + 4) == "false" then
            pos = pos + 5
            return false
        elseif string.sub(str, pos, pos + 3) == "null" then
            pos = pos + 4
            return nil
        else
            return parse_number()
        end
    end

    skip_ws()
    return parse_value()
end

local function json_escape(s)
    local out = tostring(s)
    out = string.gsub(out, "\\", "\\\\")
    out = string.gsub(out, '"', '\\"')
    out = string.gsub(out, "\n", "\\n")
    out = string.gsub(out, "\r", "\\r")
    out = string.gsub(out, "\t", "\\t")
    return '"' .. out .. '"'
end

local function sorted_keys(tbl)
    local keys = {}
    for k in pairs(tbl) do
        keys[#keys + 1] = k
    end
    table.sort(keys)
    return keys
end

local function analyze_lines(lines)
    local summary = {
        total = 0,
        parseErrors = 0,
        levels = { DEBUG = 0, INFO = 0, WARN = 0, ERROR = 0 },
        components = {},
        uniqueTraces = 0,
        datastoreRetries = 0,
        remoteRejections = 0,
        issues = {},
    }
    local traces = {}

    for lineNo, line in ipairs(lines) do
        local trimmed = string.match(line, "^%s*(.-)%s*$")
        if trimmed and #trimmed > 0 then
            local ok, entry = pcall(json_decode, trimmed)
            if not ok or type(entry) ~= "table" then
                summary.parseErrors = summary.parseErrors + 1
                summary.issues[#summary.issues + 1] = {
                    line = lineNo,
                    level = "ERROR",
                    component = "Parser",
                    message = "Malformed JSON line",
                }
            else
                summary.total = summary.total + 1
                local lvl = tostring(entry.level or "INFO")
                summary.levels[lvl] = (summary.levels[lvl] or 0) + 1

                local comp = tostring(entry.component or "Unknown")
                summary.components[comp] = (summary.components[comp] or 0) + 1

                if entry.traceId and not traces[entry.traceId] then
                    traces[entry.traceId] = true
                    summary.uniqueTraces = summary.uniqueTraces + 1
                end

                local msg = tostring(entry.message or "")
                if comp == "DataStoreAdapter" and string.find(msg, "retrying", 1, true) then
                    summary.datastoreRetries = summary.datastoreRetries + 1
                end
                if comp == "RemoteRouter" and string.find(msg, "Rejected", 1, true) then
                    summary.remoteRejections = summary.remoteRejections + 1
                end
                if lvl == "WARN" or lvl == "ERROR" then
                    summary.issues[#summary.issues + 1] = {
                        line = lineNo,
                        level = lvl,
                        component = comp,
                        message = msg,
                        traceId = entry.traceId,
                    }
                end
            end
        end
    end

    return summary
end

local function format_json(summary)
    local compParts = {}
    for _, k in ipairs(sorted_keys(summary.components)) do
        compParts[#compParts + 1] = json_escape(k) .. ":" .. tostring(summary.components[k])
    end
    local parts = {
        '"total":' .. tostring(summary.total),
        '"parseErrors":' .. tostring(summary.parseErrors),
        '"uniqueTraces":' .. tostring(summary.uniqueTraces),
        '"datastoreRetries":' .. tostring(summary.datastoreRetries),
        '"remoteRejections":' .. tostring(summary.remoteRejections),
        '"levels":{'
            .. '"DEBUG":' .. tostring(summary.levels.DEBUG or 0)
            .. ',"INFO":' .. tostring(summary.levels.INFO or 0)
            .. ',"WARN":' .. tostring(summary.levels.WARN or 0)
            .. ',"ERROR":' .. tostring(summary.levels.ERROR or 0)
            .. '}',
        '"components":{' .. table.concat(compParts, ",") .. '}',
    }
    return "{" .. table.concat(parts, ",") .. "}"
end

local function format_text(summary, sourceLabel)
    local lines = {}
    lines[#lines + 1] = "=== ForgeCore Log Analyzer (LuaJIT/Lua CLI) ==="
    lines[#lines + 1] = "Source:            " .. sourceLabel
    lines[#lines + 1] = "Entries analyzed:  " .. tostring(summary.total)
    lines[#lines + 1] = "Unique traces:     " .. tostring(summary.uniqueTraces)
    lines[#lines + 1] = "Parse errors:      " .. tostring(summary.parseErrors)
    lines[#lines + 1] = string.format(
        "Levels:            DEBUG=%d INFO=%d WARN=%d ERROR=%d",
        summary.levels.DEBUG or 0,
        summary.levels.INFO or 0,
        summary.levels.WARN or 0,
        summary.levels.ERROR or 0
    )
    lines[#lines + 1] = "DataStore retries: " .. tostring(summary.datastoreRetries)
    lines[#lines + 1] = "Remote rejections: " .. tostring(summary.remoteRejections)
    lines[#lines + 1] = "\nComponents:"
    for _, k in ipairs(sorted_keys(summary.components)) do
        lines[#lines + 1] = string.format("  %-20s %d", k, summary.components[k])
    end
    if #summary.issues > 0 then
        lines[#lines + 1] = "\nWarnings / Errors:"
        for _, item in ipairs(summary.issues) do
            local tid = item.traceId and (" [" .. tostring(item.traceId) .. "]") or ""
            lines[#lines + 1] = string.format(
                "  L%-3d [%s][%s]%s %s",
                item.line,
                item.level,
                item.component,
                tid,
                item.message
            )
        end
    end
    return table.concat(lines, "\n")
end

local function main(argv)
    local opts, err = parse_args(argv)
    if err then
        io.stderr:write("Error: " .. err .. "\n")
        return 2
    end
    if opts.help then
        print("Usage: luajit tools/lua-cli/log_analyzer.lua <file.jsonl> [--format text|json] [--fail-on-error] [--max-warn N]")
        return 0
    end

    local fh
    local sourceLabel = opts.file or "stdin"
    if opts.file then
        fh, err = io.open(opts.file, "r")
        if not fh then
            io.stderr:write("Error opening file: " .. tostring(err) .. "\n")
            return 2
        end
    else
        fh = io.stdin
    end

    local lines = {}
    for line in fh:lines() do
        lines[#lines + 1] = line
    end
    if opts.file then
        fh:close()
    end

    local summary = analyze_lines(lines)
    if opts.format == "json" then
        print(format_json(summary))
    else
        print(format_text(summary, sourceLabel))
    end

    if summary.parseErrors > 0 then
        return 1
    end
    if opts.fail_on_error and (summary.levels.ERROR or 0) > 0 then
        return 1
    end
    if opts.max_warn and (summary.levels.WARN or 0) > opts.max_warn then
        return 1
    end
    return 0
end

local code = main(arg or {})
os.exit(code)
